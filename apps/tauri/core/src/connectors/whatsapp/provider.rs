//! De twee lokale koppelingen (GOWA en OpenWA) waar Nook mee praat. Elk verzoek gaat naar het adres uit de instellingen
//! (standaard 127.0.0.1) en nergens anders heen: niets van WhatsApps eigen servers. A photo or document is only
//! fetched when the card shows it or the user opens it, and then from the gateway.

use std::time::Duration;

use base64::Engine;
use chrono::{DateTime, Utc};
use serde_json::{json, Value};

use super::{epoch, files, jid, rfc3339, text_mentions, GatewayKind, Media, Message, Receipt};

#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WaError {
    /// Op dat adres antwoordt niets.
    Unreachable,
    /// Verkeerde gebruiker:wachtwoord (GOWA) of API-sleutel (OpenWA).
    Unauthorized,
    /// De koppeling gaf een fout (haar eigen melding, nooit de inhoud van een bericht).
    Refused(String),
    /// WhatsApp is nog niet gekoppeld.
    NotLoggedIn,
}

pub type WaResult<T> = Result<T, WaError>;

/// What kind of file goes ([`Provider::send_file`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum FileKind {
    Photo,
    Video,
    /// A GIF: GOWA sends it to `/send/video` with `gif_playback=true`; OpenWA sends it to `/messages/send-video`.
    Gif,
    /// A sticker: GOWA sends it to `/send/sticker` (no caption, no reply); OpenWA sends it to `/messages/send-sticker`.
    Sticker,
    Audio,
    /// A recorded voice note: WhatsApp plays it as one.
    Voice,
    File,
}

impl FileKind {
    /// By its MIME type; `voice` for a recorded note.
    pub fn of(mime: &str, voice: bool) -> Self {
        if voice {
            return Self::Voice;
        }
        let base = mime.split(';').next().unwrap_or_default().trim();
        if base.eq_ignore_ascii_case("image/gif") {
            return Self::Gif;
        }
        match base.split('/').next().unwrap_or_default().to_ascii_lowercase().as_str() {
            "image" if !base.eq_ignore_ascii_case("image/svg+xml") => Self::Photo,
            "video" => Self::Video,
            "audio" => Self::Audio,
            _ => Self::File,
        }
    }

    /// Resolves an explicit [`crate::chats::OutgoingKind`] when given, falling back to [`Self::of`].
    pub fn resolve(mime: &str, kind: Option<crate::chats::OutgoingKind>, voice: bool) -> Self {
        use crate::chats::OutgoingKind;
        if voice {
            return Self::Voice;
        }
        match kind {
            Some(OutgoingKind::Photo) => Self::Photo,
            Some(OutgoingKind::Video) => Self::Video,
            Some(OutgoingKind::Gif) => Self::Gif,
            Some(OutgoingKind::Sticker) => Self::Sticker,
            Some(OutgoingKind::Audio) => Self::Audio,
            Some(OutgoingKind::Voice) => Self::Voice,
            Some(OutgoingKind::File) => Self::File,
            None => Self::of(mime, false),
        }
    }
}

/// A file to send, with its caption.
pub struct OutgoingFile<'a> {
    pub kind: FileKind,
    pub name: &'a str,
    pub mime: &'a str,
    pub bytes: &'a [u8],
    pub caption: &'a str,
}

/// A multipart/form-data body: the fields, then the file under `field`.
fn form(boundary: &str, fields: &[(&str, String)], field: &str, name: &str, mime: &str, bytes: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(bytes.len() + 512);
    for (k, v) in fields {
        out.extend_from_slice(format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{k}\"\r\n\r\n{v}\r\n").as_bytes());
    }
    let safe: String = name.chars().filter(|c| !matches!(c, '"' | '\r' | '\n' | '\\')).collect();
    out.extend_from_slice(
        format!("--{boundary}\r\nContent-Disposition: form-data; name=\"{field}\"; filename=\"{safe}\"\r\nContent-Type: {mime}\r\n\r\n")
            .as_bytes(),
    );
    out.extend_from_slice(bytes);
    out.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    out
}

/// A step on one message ([`Provider::message_step`]).
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum MessageStep<'a> {
    Edit(&'a str),
    Revoke,
    DeleteForMe,
    React(&'a str),
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum LinkState {
    Connected,
    NeedsQr,
    Connecting,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Status {
    pub link: LinkState,
    /// De JID of het nummer van dit account, zodra gekoppeld.
    pub me: Option<String>,
}

/// A message's file as the gateway hands it over.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct WaFile {
    pub data: Vec<u8>,
    /// The name the gateway gives it, if any.
    pub name: Option<String>,
    /// Its MIME type, if the gateway says.
    pub mime: Option<String>,
}

#[derive(Debug, Clone, PartialEq)]
pub struct ChatInfo {
    pub jid: String,
    pub name: String,
    pub last: DateTime<Utc>,
}

/// HTTP naar de lokale koppeling: geen cookies, geen proxy, geen redirect.
struct WaHttp {
    base: url::Url,
    headers: Vec<(String, String)>,
    client: reqwest::Client,
}

impl WaHttp {
    fn new(base: url::Url, headers: Vec<(String, String)>) -> Self {
        let client = reqwest::Client::builder()
            .no_proxy()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .build()
            .unwrap_or_default();
        Self { base, headers, client }
    }

    async fn call(
        &self,
        method: &str,
        path: &str,
        query: &[(&str, String)],
        body: Option<Value>,
        timeout: u64,
    ) -> WaResult<(Vec<u8>, u16)> {
        let response = self.send(method, path, query, body, timeout, "application/json").await?;
        let code = response.status().as_u16();
        let bytes = response.bytes().await.map_err(|_| WaError::Unreachable)?;
        Ok((bytes.to_vec(), code))
    }

    /// A body Nook built itself (a multipart form) with its content type.
    async fn call_raw(
        &self,
        path: &str,
        query: &[(&str, String)],
        content_type: &str,
        body: Vec<u8>,
        timeout: u64,
    ) -> WaResult<(Vec<u8>, u16)> {
        let mut url = self.base.clone();
        let prefix = url.path().trim_matches('/').to_string();
        url.set_path(&if prefix.is_empty() { path.to_string() } else { format!("/{prefix}{path}") });
        if !query.is_empty() {
            let mut pairs = url.query_pairs_mut();
            for (k, v) in query {
                pairs.append_pair(k, v);
            }
        }
        let mut request = self
            .client
            .post(url)
            .header("Accept", "application/json")
            .header("Content-Type", content_type)
            .timeout(Duration::from_secs(timeout))
            .body(body);
        for (k, v) in &self.headers {
            request = request.header(k, v);
        }
        let response = request.send().await.map_err(|_| WaError::Unreachable)?;
        let code = response.status().as_u16();
        let bytes = response.bytes().await.map_err(|_| WaError::Unreachable)?;
        Ok((bytes.to_vec(), code))
    }

    /// A file from the gateway: its bytes, status code and MIME type. Refused past [`files::MAX_BYTES`].
    async fn download(&self, path: &str) -> WaResult<(Vec<u8>, u16, Option<String>)> {
        self.download_query(path, &[]).await
    }

    async fn download_query(&self, path: &str, query: &[(&str, String)]) -> WaResult<(Vec<u8>, u16, Option<String>)> {
        let mut response = self.send("GET", path, query, None, 60, "*/*").await?;
        let code = response.status().as_u16();
        let mime = response.headers().get("content-type").and_then(|v| v.to_str().ok()).map(str::to_string);
        if response.content_length().is_some_and(|n| n as usize > files::MAX_BYTES) {
            return Err(WaError::Refused("too large".into()));
        }
        let mut data = vec![];
        while let Some(chunk) = response.chunk().await.map_err(|_| WaError::Unreachable)? {
            data.extend_from_slice(&chunk);
            if data.len() > files::MAX_BYTES {
                return Err(WaError::Refused("too large".into()));
            }
        }
        Ok((data, code, mime))
    }

    async fn send(
        &self,
        method: &str,
        path: &str,
        query: &[(&str, String)],
        body: Option<Value>,
        timeout: u64,
        accept: &str,
    ) -> WaResult<reqwest::Response> {
        let mut url = self.base.clone();
        let prefix = url.path().trim_matches('/').to_string();
        url.set_path(&if prefix.is_empty() { path.to_string() } else { format!("/{prefix}{path}") });
        if !query.is_empty() {
            let mut pairs = url.query_pairs_mut();
            for (k, v) in query {
                pairs.append_pair(k, v);
            }
        }
        let method = reqwest::Method::from_bytes(method.as_bytes()).unwrap_or(reqwest::Method::GET);
        let mut request = self.client.request(method, url).header("Accept", accept).timeout(Duration::from_secs(timeout));
        for (k, v) in &self.headers {
            request = request.header(k, v);
        }
        if let Some(body) = body {
            request = request.json(&body);
        }
        request.send().await.map_err(|_| WaError::Unreachable)
    }
}

fn path_component(s: &str) -> String {
    s.bytes()
        .map(|b| if b.is_ascii_alphanumeric() || b"-._~@".contains(&b) { (b as char).to_string() } else { format!("%{b:02X}") })
        .collect()
}

fn non_empty(v: &Value) -> Option<String> {
    v.as_str().filter(|s| !s.is_empty()).map(str::to_string)
}

fn parse(data: &[u8]) -> Value {
    serde_json::from_slice(data).unwrap_or(Value::Null)
}

/// A group's people from a gateway's list (`WAMembers.list`): whatsmeow's `JID`/`PhoneNumber`/`LID` with `DisplayName`,
/// OpenWA's `id` (or `{_serialized}`) with `name`/`pushname`; yourself (`isSelf`) left out.
pub fn members(list: &Value) -> Vec<(String, String)> {
    let items = list.as_array().cloned().or_else(|| list["items"].as_array().cloned()).unwrap_or_default();
    items
        .iter()
        .filter_map(|p| {
            if let Some(id) = p.as_str().filter(|s| !s.is_empty()) {
                return Some((id.to_string(), String::new()));
            }
            if p["isSelf"].as_bool() == Some(true) {
                return None;
            }
            let field = |names: &[&str]| names.iter().find_map(|k| non_empty(&p[*k]));
            let id =
                field(&["PhoneNumber", "phoneNumber", "JID", "jid", "LID", "Id", "id"]).or_else(|| non_empty(&p["id"]["_serialized"]))?;
            let name = field(&["DisplayName", "displayName", "FullName", "Name", "name", "PushName", "pushname"]).unwrap_or_default();
            Some((id, name.trim().to_string()))
        })
        .collect()
}

/// What a WhatsApp gateway says of a group besides its messages (`WAGroupProfile`).
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct GroupProfile {
    pub about: Option<String>,
    pub about_by: Option<String>,
    pub about_since: Option<String>,
    pub created: Option<String>,
    pub created_by: Option<String>,
    /// Admins as `(jid, display_name)`.
    pub admins: Vec<(String, String)>,
    pub admins_only: Option<bool>,
    pub locked: Option<bool>,
}

impl GroupProfile {
    pub fn is_empty(&self) -> bool {
        *self == Self::default()
    }
}

/// Admins from a gateway's participant list (`IsAdmin` / `IsSuperAdmin` / `isAdmin` / `isSuperAdmin`).
pub fn participant_admins(list: &Value) -> Vec<(String, String)> {
    let items = list.as_array().cloned().or_else(|| list["items"].as_array().cloned()).unwrap_or_default();
    items
        .iter()
        .filter_map(|p| {
            let admin = ["IsAdmin", "isAdmin", "IsSuperAdmin", "isSuperAdmin"].iter().any(|k| p[*k].as_bool() == Some(true));
            if !admin {
                return None;
            }
            let field = |names: &[&str]| names.iter().find_map(|k| non_empty(&p[*k]));
            let id =
                field(&["PhoneNumber", "phoneNumber", "JID", "jid", "LID", "Id", "id"]).or_else(|| non_empty(&p["id"]["_serialized"]))?;
            let name = field(&["DisplayName", "displayName", "FullName", "Name", "name", "PushName", "pushname"]).unwrap_or_default();
            Some((id, name.trim().to_string()))
        })
        .collect()
}

/// Parses an RFC 3339 date or epoch seconds from a gateway JSON value; ignores Go's zero time (`0001-01-01...`).
fn iso_timestamp(v: &Value) -> Option<String> {
    if let Some(s) = v.as_str() {
        let s = s.trim();
        if s.is_empty() || s.starts_with("0001-01-01") {
            return None;
        }
        return chrono::DateTime::parse_from_rfc3339(s)
            .ok()
            .filter(|dt| dt.timestamp() > 0)
            .map(|dt| dt.with_timezone(&chrono::Utc).to_rfc3339());
    }
    let raw = v.as_i64().or_else(|| v.as_f64().map(|f| f as i64))?;
    if raw <= 0 {
        return None;
    }
    let secs = if raw > 1_000_000_000_000 { raw / 1000 } else { raw };
    chrono::DateTime::from_timestamp(secs, 0).map(|dt| dt.to_rfc3339())
}

/// A chat's picture (a person's profile photo, a group's) as the gateways name it: an address on WhatsApp's own
/// picture server. Nook fetches it from there only, never with the gateway's credentials.
pub mod avatar {
    use super::*;

    /// The picture's address in a gateway's answer: GOWA's `{"results": {"url"}}`, OpenWA's `{"url"}`. None when the
    /// chat has no picture (or hides it), and for any address that is not WhatsApp's own picture server.
    pub fn url(data: &[u8]) -> Option<url::Url> {
        let v = parse(data);
        let raw = v["results"]["url"].as_str().or_else(|| v["url"].as_str())?;
        let url = url::Url::parse(raw).ok()?;
        is_whatsapp(&url).then_some(url)
    }

    /// `https://pps.whatsapp.net/...` (and WhatsApp's other picture hosts), nothing else.
    pub fn is_whatsapp(url: &url::Url) -> bool {
        url.scheme() == "https" && url.host_str().is_some_and(|h| h == "whatsapp.net" || h.to_lowercase().ends_with(".whatsapp.net"))
    }

    /// The picture's bytes from WhatsApp's picture server: no cookies, no redirects, none of the gateway's headers.
    pub async fn fetch(url: &url::Url) -> Option<Vec<u8>> {
        if !is_whatsapp(url) {
            return None;
        }
        let client = reqwest::Client::builder()
            .redirect(reqwest::redirect::Policy::none())
            .connect_timeout(Duration::from_secs(5))
            .timeout(Duration::from_secs(15))
            .build()
            .ok()?;
        let response = client.get(url.clone()).send().await.ok()?;
        if response.status().as_u16() != 200 || response.content_length().is_some_and(|n| n > MAX_AVATAR) {
            return None;
        }
        let bytes = response.bytes().await.ok()?;
        (bytes.len() as u64 <= MAX_AVATAR).then(|| bytes.to_vec())
    }

    pub const MAX_AVATAR: u64 = 2_000_000;
}

// GOWA

pub mod gowa {
    use super::*;

    /// De envelop van GOWA: `{code, message, results}`.
    pub fn results(data: &[u8]) -> Value {
        parse(data)["results"].clone()
    }

    /// `GET /devices`: het apparaat waar Nook mee werkt, een ingelogd apparaat eerst.
    pub fn device(data: &[u8]) -> Option<(String, Status)> {
        device_of(data, None, &std::collections::HashSet::new())
    }

    /// The device of one account (`WAGOWA.device` on the Mac): another account's own device by its id, the first
    /// account's among the devices no other account owns, a logged-in one first.
    pub fn device_of(data: &[u8], wanted: Option<&str>, excluding: &std::collections::HashSet<String>) -> Option<(String, Status)> {
        let r = results(data);
        let all = r.as_array()?;
        let list: Vec<&Value> = match wanted {
            Some(id) => all.iter().filter(|d| d["id"].as_str() == Some(id)).collect(),
            None => all.iter().filter(|d| !excluding.contains(d["id"].as_str().unwrap_or(""))).collect(),
        };
        let first = *list.first()?;
        let pick = list.iter().copied().find(|d| d["state"] == "logged_in").unwrap_or(first);
        let id = non_empty(&pick["id"])?;
        let me = non_empty(&pick["jid"]);
        let link = match pick["state"].as_str() {
            Some("logged_in") => LinkState::Connected,
            _ if me.is_none() => LinkState::NeedsQr,
            _ => LinkState::Connecting,
        };
        Some((id, Status { link, me }))
    }

    /// The longest QR lifetime taken from the gateway.
    pub const MAX_QR_SECONDS: u64 = 600;

    /// `GET /devices/{id}/login`: het pad van de QR-afbeelding, op te halen bij de koppeling zelf.
    pub fn qr_path(data: &[u8]) -> Option<(String, u64)> {
        let r = results(data);
        let link = r["qr_link"].as_str()?;
        let url = url::Url::parse(link).ok()?;
        // The gateway's number, capped: a code lives for seconds, and a huge value would overflow the expiry time.
        (!url.path().is_empty()).then(|| (url.path().to_string(), r["qr_duration"].as_u64().unwrap_or(30).min(MAX_QR_SECONDS)))
    }

    /// De foutcode van een geweigerde aanroep (`ALREADY_LOGGED_IN`, …).
    pub fn error_code(data: &[u8]) -> Option<String> {
        non_empty(&parse(data)["code"])
    }

    /// How many chats GOWA hands out per call: it refuses a `limit` above 100.
    pub const CHAT_PAGE: usize = 100;

    /// Where the page after one of `GET /chats` starts (its `offset`), or `None` when that page was the last: a short
    /// page, or the `pagination.total` reached.
    pub fn next_chat_offset(data: &[u8], offset: usize) -> Option<usize> {
        let r = results(data);
        let count = crate::connectors::list(&r["data"]).len();
        let next = offset + count;
        if count < CHAT_PAGE || r["pagination"]["total"].as_u64().is_some_and(|total| next as u64 >= total) {
            return None;
        }
        Some(next)
    }

    pub fn chats(data: &[u8]) -> Vec<ChatInfo> {
        crate::connectors::list(&results(data)["data"])
            .iter()
            .filter_map(|c| {
                Some(ChatInfo {
                    jid: non_empty(&c["jid"])?,
                    name: c["name"].as_str().unwrap_or("").to_string(),
                    last: rfc3339(&c["last_message_time"]).unwrap_or(DateTime::<Utc>::MIN_UTC),
                })
            })
            .collect()
    }

    pub fn messages(data: &[u8], me: Option<&str>) -> Vec<Message> {
        let r = results(data);
        let chat_name = non_empty(&r["chat_info"]["name"]);
        crate::connectors::list(&r["data"])
            .iter()
            .filter_map(|m| {
                let id = m["id"].as_str()?;
                let chat = m["chat_jid"].as_str()?;
                let text = m["content"].as_str().unwrap_or("");
                let mut msg = Message::new(
                    id,
                    chat,
                    m["sender_jid"].as_str().unwrap_or(chat),
                    &non_empty(&m["sender_display_name"]).unwrap_or_default(),
                    text,
                    rfc3339(&m["timestamp"]).unwrap_or(DateTime::<Utc>::MIN_UTC),
                    m["is_from_me"].as_bool().unwrap_or(false),
                );
                msg.media = stored_media(m["media_type"].as_str(), non_empty(&m["filename"]));
                msg.chat_name = if jid::is_group(chat) { chat_name.clone() } else { None };
                msg.mentions_me = jid::is_group(chat) && text_mentions(text, me);
                Some(msg)
            })
            .collect()
    }

    /// `GET /message/{id}/download` → `results: {filename, file_path, file_url}`: the saved file's path on the gateway
    /// (from `file_url`, else `file_path` under statics/), to fetch from the gateway itself whatever host the link
    /// names, and its name.
    pub fn download(data: &[u8]) -> Option<(String, Option<String>)> {
        let r = results(data);
        let name = non_empty(&r["filename"]);
        if let Some(link) = r["file_url"].as_str().and_then(|l| url::Url::parse(l).ok()) {
            if link.path().len() > 1 && !link.path().contains("..") {
                return Some((link.path().to_string(), name));
            }
        }
        let file = r["file_path"].as_str()?;
        if !file.starts_with("statics/") || file.contains("..") {
            return None;
        }
        let encoded: Vec<String> = file.split('/').map(path_component).collect();
        Some((format!("/{}", encoded.join("/")), name))
    }

    pub fn stored_media(kind: Option<&str>, filename: Option<String>) -> Media {
        match kind.unwrap_or("") {
            "" => Media::None,
            "image" => Media::Image,
            "video" | "video_note" => Media::Video,
            "audio" => Media::Voice,
            "document" => Media::Document { name: filename },
            "sticker" => Media::Sticker,
            _ => Media::Other,
        }
    }

    /// The webhook events Nook asks GOWA for: messages, their ticks and emoji, who is typing, edits, deletions, and
    /// group changes. `WEBHOOK_EVENTS_BEFORE` is the fallback for an older GOWA that refuses one of the newer names.
    pub const WEBHOOK_EVENTS: &str =
        "message,message.ack,message.reaction,chat_presence,message.edited,message.revoked,message.deleted,group.participants";
    pub const WEBHOOK_EVENTS_BEFORE: &str = "message,message.ack,message.reaction,chat_presence";

    /// `whatsapp rest` for "Start GOWA automatically": on this computer only, on the URL's port, and media not
    /// downloaded automatically by GOWA itself — Nook asks for the files it shows (a new photo, sticker or voice
    /// message at once via `WhatsAppLink::fetches_on_arrival`; a video or document when its bubble is viewed or opened).
    pub fn launch_arguments(url: &url::Url) -> Vec<String> {
        vec![
            "rest".into(),
            "--host=127.0.0.1".into(),
            format!("--port={}", url.port().unwrap_or(3000)),
            "--auto-download-media=false".into(),
        ]
    }

    /// `GET /group/info` → whatsmeow's GroupInfo (`Topic`, `TopicSetBy`, `TopicSetAt`, `GroupCreated`, `OwnerJID`,
    /// `IsAnnounce`, `IsLocked`, `Participants`), under `results` or `results.data`.
    pub fn group_profile(data: &[u8]) -> GroupProfile {
        let r = results(data);
        let info = if r["data"].is_object() { &r["data"] } else { &r };
        if !info.is_object() {
            return GroupProfile::default();
        }
        let field = |key: &str| {
            let v = &info[key];
            if !v.is_null() {
                v
            } else {
                &info[key.to_lowercase()]
            }
        };
        let topic_deleted = field("TopicDeleted").as_bool() == Some(true);
        let participants = if info["Participants"].is_null() { &info["participants"] } else { &info["Participants"] };
        GroupProfile {
            about: if topic_deleted { None } else { crate::chats::profile::clean_text(field("Topic").as_str()) },
            about_by: non_empty(field("TopicSetBy")),
            about_since: iso_timestamp(field("TopicSetAt")),
            created: iso_timestamp(field("GroupCreated")),
            created_by: non_empty(field("OwnerJID")),
            admins: participant_admins(participants),
            admins_only: field("IsAnnounce").as_bool(),
            locked: field("IsLocked").as_bool(),
        }
    }

    /// `GET /user/info?phone=` → `results: {verified_name, status, picture_id, devices}` (or under `results.data[0]`).
    pub fn person_profile(data: &[u8]) -> crate::chats::ChatProfile {
        let r = results(data);
        let info = r["data"].as_array().and_then(|a| a.first()).unwrap_or(&r);
        let mut profile = crate::chats::ChatProfile::default();
        profile.about = crate::chats::profile::clean_text(info["status"].as_str());
        profile.business = crate::chats::profile::clean_text(info["verified_name"].as_str());
        if profile.business.is_some() {
            profile.verified = Some(true);
        }
        profile
    }

    /// `GET /user/business-profile?phone=` → `results: {email, address, categories: [{name}], websites}`.
    pub fn business_profile(data: &[u8], mut over: crate::chats::ChatProfile) -> crate::chats::ChatProfile {
        let r = results(data);
        let info = if r["data"].is_object() { &r["data"] } else { &r };
        if !info.is_object() {
            return over;
        }
        if let Some(email) = crate::chats::profile::clean_text(info["email"].as_str()) {
            over.email = Some(email);
        }
        if let Some(address) = crate::chats::profile::clean_text(info["address"].as_str()) {
            over.address = Some(address);
        }
        if let Some(cats) = info["categories"].as_array() {
            let names: Vec<String> = cats.iter().filter_map(|c| crate::chats::profile::clean_text(c["name"].as_str())).collect();
            if !names.is_empty() {
                over.category = Some(names.join(", "));
            }
        }
        if let Some(sites) = info["websites"].as_array() {
            if let Some(site) = sites.iter().find_map(|s| crate::chats::profile::clean_text(s.as_str())) {
                over.website = Some(site);
            }
        }
        over
    }
}

// OpenWA

pub mod openwa {
    use super::*;

    /// The webhook events Nook asks OpenWA for, including `presence.update` for typing. `WEBHOOK_EVENTS_BEFORE` is the
    /// fallback when an older OpenWA refuses one of the newer names.
    pub const WEBHOOK_EVENTS: &[&str] = &[
        "message.received",
        "message.sent",
        "message.ack",
        "message.receipt",
        "message.failed",
        "message.edited",
        "message.revoked",
        "message.reaction",
        "presence.update",
        "group.join",
        "group.leave",
        "group.update",
    ];
    pub const WEBHOOK_EVENTS_BEFORE: &[&str] = &[
        "message.received",
        "message.sent",
        "message.ack",
        "message.receipt",
        "message.reaction",
        "presence.update",
        "group.join",
        "group.leave",
        "group.update",
    ];

    pub fn session(v: &Value) -> Option<(String, String, Option<String>)> {
        Some((non_empty(&v["id"])?, v["status"].as_str().unwrap_or("").to_string(), non_empty(&v["phone"])))
    }

    pub fn status(s: &(String, String, Option<String>)) -> Status {
        match s.1.as_str() {
            "ready" => Status { link: LinkState::Connected, me: s.2.clone() },
            "qr_ready" => Status { link: LinkState::NeedsQr, me: None },
            _ => Status { link: LinkState::Connecting, me: s.2.clone() },
        }
    }

    /// Sessies die gestart moeten worden voor er een QR kan komen.
    pub fn needs_start(status: &str) -> bool {
        matches!(status, "created" | "disconnected" | "failed")
    }

    /// `{qrCode: "data:image/png;base64,…"}`: de PNG-bytes.
    pub fn qr_png(data: &[u8]) -> Option<Vec<u8>> {
        let url = parse(data)["qrCode"].as_str()?.to_string();
        if !url.starts_with("data:image/png;base64") {
            return None;
        }
        let comma = url.find(',')?;
        base64::engine::general_purpose::STANDARD.decode(&url[comma + 1..]).ok()
    }

    pub fn chats(data: &[u8]) -> Vec<ChatInfo> {
        crate::connectors::list(&parse(data))
            .iter()
            .filter_map(|c| {
                Some(ChatInfo {
                    jid: non_empty(&c["id"])?,
                    name: c["name"].as_str().unwrap_or("").to_string(),
                    last: epoch(&c["timestamp"]).unwrap_or(DateTime::<Utc>::MIN_UTC),
                })
            })
            .collect()
    }

    pub fn messages(data: &[u8], me: Option<&str>) -> Vec<Message> {
        crate::connectors::list(&parse(data)["messages"])
            .iter()
            .filter_map(|m| {
                let id = non_empty(&m["waMessageId"]).or_else(|| non_empty(&m["id"]))?;
                let chat = non_empty(&m["chatId"])?;
                let kind = m["type"].as_str().unwrap_or("text");
                if kind == "revoked" {
                    return None;
                }
                let mut msg = Message::new(
                    &id,
                    &chat,
                    &non_empty(&m["author"]).or_else(|| non_empty(&m["from"])).unwrap_or_else(|| chat.clone()),
                    "",
                    m["body"].as_str().unwrap_or(""),
                    epoch(&m["timestamp"]).unwrap_or(DateTime::<Utc>::MIN_UTC),
                    m["direction"] == "outgoing",
                );
                msg.media = super::super::openwa_media(kind, non_empty(&m["metadata"]["media"]["filename"]));
                msg.chat_name = non_empty(&m["chatName"]);
                if msg.from_me {
                    msg.receipt = m["status"].as_str().and_then(Receipt::from_status);
                }
                if jid::is_group(&chat) {
                    msg.mentions_me = text_mentions(&msg.text, me);
                }
                Some(msg)
            })
            .collect()
    }

    /// NestJS-fout: `{statusCode, message (tekst of lijst), error}`.
    pub fn error_message(data: &[u8]) -> Option<String> {
        let v = parse(data);
        if let Some(s) = v["message"].as_str() {
            return Some(s.into());
        }
        v["message"].as_array().map(|a| a.iter().filter_map(Value::as_str).collect::<Vec<_>>().join(", "))
    }

    /// OpenWA noemt mensen `<nummer>@c.us`; Nook houdt intern de vorm @s.whatsapp.net.
    pub fn id(jid: &str) -> String {
        jid.strip_suffix("@s.whatsapp.net").map(|u| format!("{u}@c.us")).unwrap_or_else(|| jid.to_string())
    }

    /// `GET /groups/{id}` → `{description, owner, createdAt (epoch s), isAnnounce, isReadOnly, participants}`.
    pub fn group_profile(data: &[u8]) -> GroupProfile {
        let obj = parse(data);
        if !obj.is_object() {
            return GroupProfile::default();
        }
        GroupProfile {
            about: crate::chats::profile::clean_text(obj["description"].as_str()),
            about_by: None,
            about_since: None,
            created: iso_timestamp(&obj["createdAt"]),
            created_by: non_empty(&obj["owner"]),
            admins: participant_admins(&obj["participants"]),
            admins_only: obj["isAnnounce"].as_bool(),
            locked: obj["isReadOnly"].as_bool(),
        }
    }

    /// `GET /contacts/{id}` → `{name, pushName, number, isMyContact, isBlocked}`.
    pub fn person_profile(data: &[u8]) -> crate::chats::ChatProfile {
        let obj = parse(data);
        let mut profile = crate::chats::ChatProfile::default();
        profile.own_name = crate::chats::profile::clean_text(obj["pushName"].as_str());
        profile.blocked = obj["isBlocked"].as_bool();
        profile
    }
}

/// Eén van de twee koppelingen.
pub struct Provider {
    pub kind: GatewayKind,
    http: WaHttp,
    /// GOWA: het apparaat; OpenWA: de sessie.
    scope: tokio::sync::Mutex<Option<String>>,
    /// The device (GOWA) or session name (OpenWA) of an account added after the first (`WAAccount`); `None` for the
    /// first account.
    account: Option<String>,
    /// The other accounts' devices or sessions, which the first account leaves alone.
    others: std::collections::HashSet<String>,
}

impl Provider {
    /// GOWA: HTTP basic `user:pass` als de koppeling met `--basic-auth` draait. OpenWA: `X-API-Key`.
    pub fn new(kind: GatewayKind, base: &str, credential: Option<&str>) -> Option<Self> {
        let url = url::Url::parse(base).ok().filter(|u| u.scheme().starts_with("http") && u.host_str().is_some())?;
        let mut headers = vec![];
        match (kind, credential.filter(|c| !c.is_empty())) {
            (GatewayKind::Gowa, Some(auth)) if auth.contains(':') => {
                headers.push(("Authorization".into(), format!("Basic {}", base64::engine::general_purpose::STANDARD.encode(auth))));
            }
            (GatewayKind::Openwa, Some(key)) => headers.push(("X-API-Key".into(), key.to_string())),
            _ => {}
        }
        Some(Self { kind, http: WaHttp::new(url, headers), scope: Default::default(), account: None, others: Default::default() })
    }

    /// The same gateway as one account sees it: `account` is an added account's id (its own device or session), `None`
    /// the first account, which never takes one of `others`.
    pub fn for_account(mut self, account: Option<&str>, others: impl IntoIterator<Item = String>) -> Self {
        self.account = account.filter(|a| !a.is_empty()).map(str::to_string);
        self.others = others.into_iter().collect();
        self
    }

    /// An added account you removed: its device or session goes from the gateway, which unlinks it from the phone. The
    /// first account is never removed this way.
    pub async fn remove_account(&self) {
        let Some(account) = self.account.clone() else { return };
        match self.kind {
            GatewayKind::Gowa => {
                let _ = self.call("DELETE", &format!("/devices/{}", path_component(&account)), &[], None).await;
            }
            GatewayKind::Openwa => {
                if let Ok((id, _, _)) = self.openwa_session().await {
                    let _ = self.call("DELETE", &format!("/api/sessions/{id}"), &[], None).await;
                }
            }
        }
    }

    fn check(&self, data: &[u8], code: u16) -> WaResult<()> {
        match self.kind {
            GatewayKind::Gowa => {
                if code == 401 && gowa::error_code(data).as_deref() != Some("AUTHENTICATION_ERROR") {
                    return Err(WaError::Unauthorized);
                }
                if code == 401 {
                    return Err(WaError::NotLoggedIn);
                }
                if !(200..300).contains(&code) {
                    return Err(WaError::Refused(gowa::error_code(data).unwrap_or(format!("HTTP {code}"))));
                }
            }
            GatewayKind::Openwa => {
                if code == 401 || code == 403 {
                    return Err(WaError::Unauthorized);
                }
                if !(200..300).contains(&code) {
                    return Err(WaError::Refused(openwa::error_message(data).unwrap_or(format!("HTTP {code}"))));
                }
            }
        }
        Ok(())
    }

    async fn call(&self, method: &str, path: &str, query: &[(&str, String)], body: Option<Value>) -> WaResult<Vec<u8>> {
        let (data, code) = self.http.call(method, path, query, body, 10).await?;
        self.check(&data, code)?;
        Ok(data)
    }

    // GOWA: één apparaat (het ingelogde, anders een nieuw met de naam "nook"), genoemd in `device_id`.

    async fn gowa_device(&self) -> WaResult<(String, Status)> {
        let data = self.call("GET", "/devices", &[], None).await?;
        if let Some(found) = gowa::device_of(&data, self.account.as_deref(), &self.others) {
            *self.scope.lock().await = Some(found.0.clone());
            return Ok(found);
        }
        let id = self.account.clone().unwrap_or_else(|| "nook".into());
        self.call("POST", "/devices", &[], Some(json!({"device_id": id}))).await?;
        *self.scope.lock().await = Some(id.clone());
        Ok((id, Status { link: LinkState::NeedsQr, me: None }))
    }

    async fn scope_id(&self) -> WaResult<String> {
        if let Some(id) = self.scope.lock().await.clone() {
            return Ok(id);
        }
        Ok(match self.kind {
            GatewayKind::Gowa => self.gowa_device().await?.0,
            GatewayKind::Openwa => self.openwa_session().await?.0,
        })
    }

    async fn gowa_scoped(&self, method: &str, path: &str, query: &[(&str, String)], body: Option<Value>) -> WaResult<Vec<u8>> {
        let id = self.scope_id().await?;
        let mut q = query.to_vec();
        q.push(("device_id", id));
        self.call(method, path, &q, body).await
    }

    // OpenWA: één sessie (de klare, anders "nook", aangemaakt en gestart als hij ontbreekt).

    async fn openwa_session(&self) -> WaResult<(String, String, Option<String>)> {
        let data = self.call("GET", "/api/sessions", &[], None).await?;
        let list = parse(&data);
        let name = self.account.clone().unwrap_or_else(|| "nook".into());
        let sessions = crate::connectors::list(&list);
        let pick = if self.account.is_some() {
            // An added account works on the session named after it, and on no other.
            sessions.iter().find(|s| s["name"].as_str() == Some(name.as_str())).and_then(openwa::session)
        } else {
            // Another account's session is never the first account's.
            let mine: Vec<&Value> = sessions.iter().filter(|s| !self.others.contains(s["name"].as_str().unwrap_or(""))).collect();
            let all: Vec<_> = mine.iter().filter_map(|s| openwa::session(s)).collect();
            let current = self.scope.lock().await.clone();
            let named = mine.iter().find(|s| s["name"] == "nook").and_then(|s| openwa::session(s));
            all.iter()
                .find(|s| s.1 == "ready")
                .cloned()
                .or_else(|| all.iter().find(|s| Some(&s.0) == current.as_ref()).cloned())
                .or(named)
                .or_else(|| all.first().cloned())
        };
        let session = match pick {
            Some(s) => s,
            None => {
                let made = self.call("POST", "/api/sessions", &[], Some(json!({"name": name}))).await?;
                openwa::session(&parse(&made)).ok_or_else(|| WaError::Refused("session".into()))?
            }
        };
        *self.scope.lock().await = Some(session.0.clone());
        if openwa::needs_start(&session.1) {
            let started = self.call("POST", &format!("/api/sessions/{}/start", session.0), &[], None).await?;
            return Ok(openwa::session(&parse(&started)).unwrap_or(session));
        }
        Ok(session)
    }

    async fn openwa_scoped(&self, method: &str, path: &str, query: &[(&str, String)], body: Option<Value>) -> WaResult<Vec<u8>> {
        let id = self.scope_id().await?;
        self.call(method, &format!("/api/sessions/{id}{path}"), query, body).await
    }

    /// De koppeling met WhatsApp (zet het apparaat of de sessie de eerste keer klaar).
    pub async fn status(&self) -> WaResult<Status> {
        match self.kind {
            GatewayKind::Gowa => Ok(self.gowa_device().await?.1),
            GatewayKind::Openwa => Ok(openwa::status(&self.openwa_session().await?)),
        }
    }

    /// De QR om te scannen (PNG) en hoe lang hij geldig is; `None` als er niets te tonen is.
    pub async fn qr_code(&self) -> WaResult<Option<(Vec<u8>, u64)>> {
        let id = self.scope_id().await?;
        match self.kind {
            GatewayKind::Gowa => {
                // GOWA antwoordt zodra WhatsApp de eerste code gaf: een paar seconden.
                let (data, code) = self.http.call("GET", &format!("/devices/{}/login", path_component(&id)), &[], None, 45).await?;
                if gowa::error_code(&data).as_deref() == Some("ALREADY_LOGGED_IN") {
                    return Ok(None);
                }
                self.check(&data, code)?;
                let Some((path, seconds)) = gowa::qr_path(&data) else { return Ok(None) };
                // De PNG komt van de koppeling zelf, welke host de link ook noemt.
                let (png, png_code) = self.http.call("GET", &path, &[], None, 10).await?;
                if png_code != 200 || !png.starts_with(&[0x89, 0x50, 0x4E, 0x47]) {
                    return Ok(None);
                }
                // qr_duration is de halve levensduur van de code; eerder opnieuw vragen herstart het koppelen.
                Ok(Some((png, (seconds * 2).saturating_sub(5).max(20))))
            }
            GatewayKind::Openwa => {
                let (data, code) = self.http.call("GET", &format!("/api/sessions/{id}/qr"), &[], None, 10).await?;
                if code == 400 {
                    return Ok(None);
                }
                self.check(&data, code)?;
                Ok(openwa::qr_png(&data).map(|p| (p, 15)))
            }
        }
    }

    /// Laat de koppeling nieuwe berichten naar Nooks webhook sturen, ondertekend met `secret`.
    pub async fn register_webhook(&self, url: &str, secret: &str) -> WaResult<()> {
        let id = self.scope_id().await?;
        match self.kind {
            GatewayKind::Gowa => {
                let path = format!("/devices/{}/webhook", path_component(&id));
                for events in [gowa::WEBHOOK_EVENTS, gowa::WEBHOOK_EVENTS_BEFORE] {
                    let body = json!({"webhook_url": url, "webhook_secret": secret, "webhook_events": events});
                    let (data, code) = self.http.call("PATCH", &path, &[], Some(body), 10).await?;
                    if matches!(code, 400 | 422) && events != gowa::WEBHOOK_EVENTS_BEFORE {
                        continue;
                    }
                    self.check(&data, code)?;
                    return Ok(());
                }
            }
            GatewayKind::Openwa => {
                let list = self.call("GET", &format!("/api/sessions/{id}/webhooks"), &[], None).await?;
                let hooks = parse(&list);
                let hook = crate::connectors::list(&hooks).iter().find(|h| h["url"] == url).and_then(|h| non_empty(&h["id"]));
                let (method, path) = match hook {
                    Some(hook) => ("PUT", format!("/api/sessions/{id}/webhooks/{hook}")),
                    None => ("POST", format!("/api/sessions/{id}/webhooks")),
                };
                for events in [openwa::WEBHOOK_EVENTS, openwa::WEBHOOK_EVENTS_BEFORE] {
                    let body = json!({"url": url, "events": events, "secret": secret});
                    let (data, code) = self.http.call(method, &path, &[], Some(body), 10).await?;
                    if matches!(code, 400 | 422) && events != openwa::WEBHOOK_EVENTS_BEFORE {
                        continue;
                    }
                    self.check(&data, code)?;
                    return Ok(());
                }
            }
        }
        Ok(())
    }

    /// Berichten uit alle chats sinds `date` (als er geen webhook komt), oudste eerst.
    pub async fn recent_messages(&self, since: DateTime<Utc>, me: Option<&str>) -> WaResult<Vec<Message>> {
        let mut out = vec![];
        match self.kind {
            GatewayKind::Gowa => {
                let chats = gowa::chats(&self.gowa_scoped("GET", "/chats", &[("limit", "20".into())], None).await?);
                for chat in chats.iter().take(8).filter(|c| c.last > since) {
                    let data = self
                        .gowa_scoped(
                            "GET",
                            &format!("/chat/{}/messages", path_component(&chat.jid)),
                            &[("limit", "10".into()), ("start_time", since.to_rfc3339())],
                            None,
                        )
                        .await?;
                    out.extend(gowa::messages(&data, me).into_iter().map(|mut m| {
                        if m.chat_name.is_none() && !chat.name.is_empty() && jid::is_group(&chat.jid) {
                            m.chat_name = Some(chat.name.clone());
                        }
                        m
                    }));
                }
            }
            GatewayKind::Openwa => {
                let data = self
                    .openwa_scoped(
                        "GET",
                        "/messages",
                        &[("since", since.timestamp_millis().to_string()), ("limit", "50".into()), ("inlineMedia", "false".into())],
                        None,
                    )
                    .await?;
                out = openwa::messages(&data, me);
            }
        }
        out.sort_by_key(|m| m.date);
        Ok(out)
    }

    /// De nieuwste `limit` berichten van één chat, oudste eerst.
    pub async fn messages(&self, chat: &str, limit: usize, me: Option<&str>) -> WaResult<Vec<Message>> {
        let mut out = match self.kind {
            GatewayKind::Gowa => gowa::messages(
                &self
                    .gowa_scoped("GET", &format!("/chat/{}/messages", path_component(chat)), &[("limit", limit.to_string())], None)
                    .await?,
                me,
            ),
            GatewayKind::Openwa => openwa::messages(
                &self
                    .openwa_scoped(
                        "GET",
                        "/messages",
                        &[("chatId", openwa::id(chat)), ("limit", limit.to_string()), ("inlineMedia", "false".into())],
                        None,
                    )
                    .await?,
                me,
            ),
        };
        out.sort_by_key(|m| m.date);
        Ok(out)
    }

    /// Stuurt tekst naar een bestaande chat; geeft het id van het nieuwe bericht als de koppeling het noemt.
    pub async fn send(&self, text: &str, chat: &str) -> WaResult<Option<String>> {
        self.send_reply(text, chat, None).await
    }

    /// Sends text to an existing chat as an answer to one of its messages (`reply_to`, the message's id), which then
    /// shows quoted above it, as WhatsApp's own Reply does. GOWA takes `reply_message_id`, OpenWA `quotedMessageId`.
    pub async fn send_reply(&self, text: &str, chat: &str, reply_to: Option<&str>) -> WaResult<Option<String>> {
        self.send_message(text, chat, reply_to, &[]).await
    }

    /// Sends text that may tag group members (`mentions`, their JIDs; the text names each as "@<number>").
    pub async fn send_message(&self, text: &str, chat: &str, reply_to: Option<&str>, mentions: &[String]) -> WaResult<Option<String>> {
        Ok(match self.kind {
            GatewayKind::Gowa => {
                let mut body = json!({"phone": chat, "message": text});
                if let Some(id) = reply_to {
                    body["reply_message_id"] = json!(id);
                }
                if !mentions.is_empty() {
                    body["mentions"] = json!(mentions);
                }
                let data = self.gowa_scoped("POST", "/send/message", &[], Some(body)).await?;
                non_empty(&gowa::results(&data)["message_id"])
            }
            GatewayKind::Openwa => {
                let mut body = json!({"chatId": openwa::id(chat), "text": text});
                if let Some(id) = reply_to {
                    body["quotedMessageId"] = json!(id);
                }
                if !mentions.is_empty() {
                    body["mentions"] = json!(mentions.iter().map(|m| openwa::id(m)).collect::<Vec<_>>());
                }
                let data = self.openwa_scoped("POST", "/messages/send-text", &[], Some(body)).await?;
                non_empty(&parse(&data)["messageId"])
            }
        })
    }

    /// Sends a poll (`WASend`): GOWA's `/send/poll`, OpenWA's `/messages/send-poll`.
    pub async fn send_poll(&self, chat: &str, question: &str, options: &[String], multiple: bool) -> WaResult<Option<String>> {
        Ok(match self.kind {
            GatewayKind::Gowa => {
                let body = json!({"phone": chat, "question": question, "options": options, "max_answer": if multiple { options.len() } else { 1 }});
                let data = self.gowa_scoped("POST", "/send/poll", &[], Some(body)).await?;
                non_empty(&gowa::results(&data)["message_id"])
            }
            GatewayKind::Openwa => {
                let body = json!({"chatId": openwa::id(chat), "name": question, "options": options, "allowMultipleAnswers": multiple});
                let data = self.openwa_scoped("POST", "/messages/send-poll", &[], Some(body)).await?;
                non_empty(&parse(&data)["messageId"])
            }
        })
    }

    /// Whether this gateway votes on a poll for you: OpenWA does (its whatsapp-web.js engine), GOWA has no such call.
    pub fn can_vote(&self) -> bool {
        self.kind == GatewayKind::Openwa
    }

    /// Votes on a poll with `choice` (the options' texts; empty takes your vote back).
    pub async fn vote(&self, chat: &str, poll: &str, choice: &[String]) -> WaResult<()> {
        match self.kind {
            GatewayKind::Gowa => Err(WaError::Refused("vote".into())),
            GatewayKind::Openwa => {
                let body = json!({"chatId": openwa::id(chat), "pollMessageId": poll, "options": choice});
                self.openwa_scoped("POST", "/messages/vote-poll", &[], Some(body)).await.map(|_| ())
            }
        }
    }

    /// Sends a file (`WASend` on the Mac): GOWA as a multipart form to `/send/image|video|audio|sticker|file`, OpenWA as
    /// JSON with the file in base64. The caption goes with a photo, a video, a GIF or a file; a GIF sets `gif_playback`
    /// on GOWA; a voice note is sent as one (`ptt`); a sticker carries no caption and no reply on GOWA.
    pub async fn send_file(&self, chat: &str, file: &OutgoingFile<'_>, reply_to: Option<&str>) -> WaResult<Option<String>> {
        let caption = file.caption.trim();
        match self.kind {
            GatewayKind::Gowa => {
                let (path, field, captioned, allows_reply) = match file.kind {
                    FileKind::Photo => ("/send/image", "image", true, true),
                    FileKind::Video | FileKind::Gif => ("/send/video", "video", true, true),
                    FileKind::Sticker => ("/send/sticker", "sticker", false, false),
                    FileKind::Audio | FileKind::Voice => ("/send/audio", "audio", false, true),
                    FileKind::File => ("/send/file", "file", true, true),
                };
                let mut fields: Vec<(&str, String)> = vec![("phone", chat.to_string())];
                if captioned && !caption.is_empty() {
                    fields.push(("caption", caption.to_string()));
                }
                if allows_reply {
                    if let Some(id) = reply_to {
                        fields.push(("reply_message_id", id.to_string()));
                    }
                }
                if file.kind == FileKind::Gif {
                    fields.push(("gif_playback", "true".into()));
                }
                if file.kind == FileKind::Voice {
                    fields.push(("ptt", "true".into()));
                }
                let boundary = format!("nook-{}", uuid::Uuid::new_v4().simple());
                let body = form(&boundary, &fields, field, file.name, file.mime, file.bytes);
                let scope = self.scope_id().await?;
                let (data, code) = self
                    .http
                    .call_raw(path, &[("device_id", scope)], &format!("multipart/form-data; boundary={boundary}"), body, 120)
                    .await?;
                self.check(&data, code)?;
                Ok(non_empty(&gowa::results(&data)["message_id"]))
            }
            GatewayKind::Openwa => {
                use base64::Engine;
                let path = match file.kind {
                    FileKind::Photo => "/messages/send-image",
                    FileKind::Video | FileKind::Gif => "/messages/send-video",
                    FileKind::Sticker => "/messages/send-sticker",
                    FileKind::Audio | FileKind::Voice => "/messages/send-audio",
                    FileKind::File => "/messages/send-document",
                };
                let mut body = json!({
                    "chatId": openwa::id(chat),
                    "base64": base64::engine::general_purpose::STANDARD.encode(file.bytes),
                    "mimetype": file.mime,
                    "filename": file.name,
                });
                if !caption.is_empty() && !matches!(file.kind, FileKind::Sticker | FileKind::Audio | FileKind::Voice) {
                    body["caption"] = json!(caption.chars().take(1024).collect::<String>());
                }
                if file.kind == FileKind::Voice {
                    body["ptt"] = json!(true);
                }
                if let Some(id) = reply_to {
                    body["quotedMessageId"] = json!(id);
                }
                let data = self.openwa_scoped("POST", path, &[], Some(body)).await?;
                Ok(non_empty(&parse(&data)["messageId"]))
            }
        }
    }

    /// What happens to one message on WhatsApp (`MessageStep`): its words changed, deleted for everyone or for you, or an
    /// emoji put on it ("" takes yours off). GOWA's `/message/{id}/…` calls; OpenWA's REST API has none of them, so there
    /// it says so instead of pretending.
    pub async fn message_step(&self, chat: &str, message: &str, step: MessageStep<'_>) -> WaResult<()> {
        match self.kind {
            GatewayKind::Gowa => {
                let (verb, body) = match step {
                    MessageStep::Edit(text) => ("update", json!({"phone": chat, "message": text})),
                    MessageStep::Revoke => ("revoke", json!({"phone": chat})),
                    MessageStep::DeleteForMe => ("delete", json!({"phone": chat})),
                    MessageStep::React(emoji) => ("reaction", json!({"phone": chat, "emoji": emoji})),
                };
                self.gowa_scoped("POST", &format!("/message/{}/{verb}", path_component(message)), &[], Some(body)).await?;
                Ok(())
            }
            GatewayKind::Openwa => Err(WaError::Refused("OpenWA cannot change, delete or react to a message from Nook.".into())),
        }
    }

    /// Markeert de chat gelezen tot het nieuwste ontvangen bericht.
    pub async fn mark_read(&self, chat: &str, last_incoming: Option<&str>) -> WaResult<()> {
        match self.kind {
            GatewayKind::Gowa => {
                let Some(id) = last_incoming else { return Ok(()) };
                self.gowa_scoped("POST", &format!("/message/{}/read", path_component(id)), &[], Some(json!({"phone": chat}))).await?;
            }
            GatewayKind::Openwa => {
                self.openwa_scoped("POST", "/chats/read", &[], Some(json!({"chatId": openwa::id(chat)}))).await?;
            }
        }
        Ok(())
    }

    /// Online while a chat is open; in a private chat GOWA watches the person too (`/user/presence/subscribe`, as
    /// WhatsApp Web does when a chat opens), so their typing reaches this device. A group needs no watch.
    pub async fn set_online(&self, online: bool, chat: Option<&str>) {
        match self.kind {
            GatewayKind::Gowa => {
                let state = if online { "available" } else { "unavailable" };
                let _ = self.gowa_scoped("POST", "/send/presence", &[], Some(json!({"type": state}))).await;
                if let Some(chat) = chat.filter(|c| online && jid::kind(c) == super::ChatKind::Person && !c.ends_with("@lid")) {
                    let _ = self.gowa_scoped("POST", "/user/presence/subscribe", &[], Some(json!({"phone": chat}))).await;
                }
            }
            GatewayKind::Openwa => {
                let _ = self.openwa_scoped("PUT", "/presence", &[], Some(json!({"available": online}))).await;
                if let Some(chat) = chat.filter(|_| online) {
                    let _ = self.openwa_scoped("POST", "/presence/subscribe", &[], Some(json!({"chatId": openwa::id(chat)}))).await;
                }
            }
        }
    }

    /// A group's members without you, as (JID, name): GOWA's `/group/info` (`Participants`), OpenWA's `/groups/{id}`.
    pub async fn group_members(&self, chat: &str) -> Vec<(String, String)> {
        if !jid::is_group(chat) {
            return vec![];
        }
        let list = match self.kind {
            GatewayKind::Gowa => {
                let Ok(data) = self.gowa_scoped("GET", "/group/info", &[("group_id", chat.into())], None).await else { return vec![] };
                let r = gowa::results(&data);
                let r = if r["data"].is_object() { r["data"].clone() } else { r };
                if r["Participants"].is_null() {
                    r["participants"].clone()
                } else {
                    r["Participants"].clone()
                }
            }
            GatewayKind::Openwa => {
                let Ok(data) = self.openwa_scoped("GET", &format!("/groups/{}", path_component(chat)), &[], None).await else {
                    return vec![];
                };
                parse(&data)["participants"].clone()
            }
        };
        members(&list)
    }

    /// De naam van een groep, als de berichten hem niet meedragen.
    pub async fn group_name(&self, chat: &str) -> Option<String> {
        if !jid::is_group(chat) {
            return None;
        }
        match self.kind {
            GatewayKind::Gowa => {
                non_empty(&gowa::results(&self.gowa_scoped("GET", "/group/info", &[("group_id", chat.into())], None).await.ok()?)["Name"])
            }
            GatewayKind::Openwa => {
                non_empty(&parse(&self.openwa_scoped("GET", &format!("/groups/{}", path_component(chat)), &[], None).await.ok()?)["name"])
            }
        }
    }

    /// What the gateway says about a group besides its messages (`WAGOWA.groupProfile` / `WAOpenWA.groupProfile`).
    pub async fn group_profile(&self, chat: &str) -> Option<GroupProfile> {
        if !jid::is_group(chat) {
            return None;
        }
        let profile = match self.kind {
            GatewayKind::Gowa => {
                let data = self.gowa_scoped("GET", "/group/info", &[("group_id", chat.into())], None).await.ok()?;
                gowa::group_profile(&data)
            }
            GatewayKind::Openwa => {
                let data = self.openwa_scoped("GET", &format!("/groups/{}", path_component(chat)), &[], None).await.ok()?;
                openwa::group_profile(&data)
            }
        };
        (!profile.is_empty()).then_some(profile)
    }

    /// What the gateway says about a person or business (`WhatsAppProvider.personInfo`).
    pub async fn person_profile(&self, chat: &str) -> Option<crate::chats::ChatProfile> {
        if jid::kind(chat) != super::ChatKind::Person {
            return None;
        }
        let profile = match self.kind {
            GatewayKind::Gowa => {
                let data = self.gowa_scoped("GET", "/user/info", &[("phone", chat.into())], None).await.ok()?;
                let person = gowa::person_profile(&data);
                if person.business.is_some() {
                    if let Ok(biz) = self.gowa_scoped("GET", "/user/business-profile", &[("phone", chat.into())], None).await {
                        gowa::business_profile(&biz, person)
                    } else {
                        person
                    }
                } else {
                    person
                }
            }
            GatewayKind::Openwa => {
                let data = self.openwa_scoped("GET", &format!("/contacts/{}", path_component(&openwa::id(chat))), &[], None).await.ok()?;
                openwa::person_profile(&data)
            }
        };
        (!profile.is_empty()).then_some(profile)
    }

    /// The file of one message (a document, photo, video or voice note), only when the card shows it or it is opened.
    pub async fn media(&self, chat: &str, message: &str) -> WaResult<WaFile> {
        let id = self.scope_id().await?;
        match self.kind {
            GatewayKind::Gowa => {
                // GOWA saves the file under its own statics/ first and says where; Nook then fetches it from the
                // configured address, whatever host the link names.
                let query = [("phone", chat.to_string()), ("device_id", id)];
                let (data, code) =
                    self.http.call("GET", &format!("/message/{}/download", path_component(message)), &query, None, 60).await?;
                self.check(&data, code)?;
                let (path, name) = gowa::download(&data).ok_or_else(|| WaError::Refused("media".into()))?;
                let (bytes, code, mime) = self.http.download(&path).await?;
                if code != 200 {
                    return Err(WaError::Refused(format!("HTTP {code}")));
                }
                Ok(WaFile { data: bytes, name, mime })
            }
            GatewayKind::Openwa => {
                let path = format!("/api/sessions/{id}/messages/{}/{}/media", path_component(&openwa::id(chat)), path_component(message));
                let (bytes, code, mime) = self.http.download(&path).await?;
                if code == 401 || code == 403 {
                    return Err(WaError::Unauthorized);
                }
                if code != 200 {
                    return Err(WaError::Refused(openwa::error_message(&bytes).unwrap_or(format!("HTTP {code}"))));
                }
                Ok(WaFile { data: bytes, name: None, mime })
            }
        }
    }

    /// Where a chat's picture is on WhatsApp's picture server; None when it has none (or hides it).
    pub async fn avatar(&self, chat: &str) -> Option<url::Url> {
        match self.kind {
            GatewayKind::Gowa => {
                // A community's picture is only given when asked as one: a group without a picture is asked that way too.
                for community in [false, true] {
                    if community && !jid::is_group(chat) {
                        break;
                    }
                    let query = [("phone", chat.to_string()), ("is_preview", "true".into()), ("is_community", community.to_string())];
                    if let Some(url) = self.gowa_scoped("GET", "/user/avatar", &query, None).await.ok().and_then(|d| avatar::url(&d)) {
                        return Some(url);
                    }
                }
                None
            }
            GatewayKind::Openwa => {
                let path = if jid::is_group(chat) {
                    format!("/groups/{}/picture", path_component(chat))
                } else {
                    format!("/contacts/{}/profile-picture", path_component(&openwa::id(chat)))
                };
                avatar::url(&self.openwa_scoped("GET", &path, &[], None).await.ok()?)
            }
        }
    }

    /// De chats op de telefoon, nieuwste eerst: naar wie Nook op naam mag sturen. GOWA is paged through until
    /// the list runs out or `limit` chats are in.
    pub async fn chats(&self, limit: usize) -> WaResult<Vec<ChatInfo>> {
        Ok(match self.kind {
            GatewayKind::Gowa => self.gowa_chats(limit).await?,
            GatewayKind::Openwa => openwa::chats(&self.openwa_scoped("GET", "/chats", &[], None).await?)
                .into_iter()
                .take(limit)
                .map(|mut c| {
                    c.jid = jid::normalized(&c.jid);
                    c
                })
                .collect(),
        })
    }

    /// Page by page (GOWA refuses more than 100 at once). A page that fails after the first keeps what came; one that
    /// brings nothing new ends it (a gateway that ignores the offset).
    async fn gowa_chats(&self, limit: usize) -> WaResult<Vec<ChatInfo>> {
        let mut out: Vec<ChatInfo> = vec![];
        let mut seen = std::collections::HashSet::new();
        let mut offset = Some(0);
        while let Some(start) = offset.filter(|_| out.len() < limit) {
            let query = [("limit", gowa::CHAT_PAGE.to_string()), ("offset", start.to_string())];
            let data = match self.gowa_scoped("GET", "/chats", &query, None).await {
                Ok(data) => data,
                Err(e) if out.is_empty() => return Err(e),
                Err(_) => break,
            };
            let page: Vec<ChatInfo> = gowa::chats(&data).into_iter().filter(|c| seen.insert(c.jid.clone())).collect();
            offset = if page.is_empty() { None } else { gowa::next_chat_offset(&data, start) };
            out.extend(page);
        }
        out.truncate(limit);
        Ok(out)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::connectors::testserver::TestServer;

    #[test]
    fn avatar_addresses_are_only_whatsapps_own() {
        let gowa = br#"{"code":"SUCCESS","results":{"url":"https://pps.whatsapp.net/v/t61/a.jpg","id":"1","type":"image"}}"#;
        assert_eq!(avatar::url(gowa).unwrap().host_str(), Some("pps.whatsapp.net"));
        assert!(avatar::url(br#"{"url":"https://pps.whatsapp.net/x.jpg"}"#).is_some());
        assert!(avatar::url(br#"{"url":"http://pps.whatsapp.net/x.jpg"}"#).is_none());
        assert!(avatar::url(br#"{"url":"https://evil.example/pps.whatsapp.net/x.jpg"}"#).is_none());
        assert!(avatar::url(br#"{"url":"https://notwhatsapp.net/x.jpg"}"#).is_none());
        assert!(avatar::url(br#"{"results":{}}"#).is_none());
    }

    #[test]
    fn each_account_has_its_own_gowa_device() {
        let devices = br#"{"results":[{"id":"nook-biz001","state":"logged_in","jid":"31622222222@s.whatsapp.net"},{"id":"nook","state":"disconnected"}]}"#;
        let others: std::collections::HashSet<String> = ["nook-biz001".to_string()].into();
        // The first account never takes an added account's device, even a logged-in one.
        assert_eq!(gowa::device_of(devices, None, &others).unwrap().0, "nook");
        let (id, status) = gowa::device_of(devices, Some("nook-biz001"), &Default::default()).unwrap();
        assert_eq!((id.as_str(), status.link), ("nook-biz001", LinkState::Connected));
        // An added account without a device yet: one is made for it.
        assert!(gowa::device_of(devices, Some("nook-new999"), &Default::default()).is_none());
    }

    #[test]
    fn gowa_answers() {
        let devices = br#"{"code":"SUCCESS","results":[{"id":"a","state":"disconnected"},{"id":"nook","state":"logged_in","jid":"31611111111@s.whatsapp.net"}]}"#;
        let (id, status) = gowa::device(devices).unwrap();
        assert_eq!(id, "nook");
        assert_eq!(status, Status { link: LinkState::Connected, me: Some("31611111111@s.whatsapp.net".into()) });
        assert_eq!(gowa::device(br#"{"results":[{"id":"x","state":"connecting"}]}"#).unwrap().1.link, LinkState::NeedsQr);
        assert_eq!(
            gowa::qr_path(br#"{"results":{"qr_link":"http://localhost:3000/statics/qrcode/scan-qr-1.png","qr_duration":30}}"#),
            Some(("/statics/qrcode/scan-qr-1.png".into(), 30))
        );
        assert_eq!(
            gowa::qr_path(br#"{"results":{"qr_link":"http://localhost:3000/q.png","qr_duration":18446744073709551615}}"#),
            Some(("/q.png".into(), gowa::MAX_QR_SECONDS))
        );
        let messages = gowa::messages(br#"{"results":{"data":[{"id":"m1","chat_jid":"1@g.us","sender_jid":"2@s.whatsapp.net","sender_display_name":"Piet","content":"hoi @31611111111","timestamp":"2026-10-18T12:00:00Z","is_from_me":false,"media_type":"image"}],"chat_info":{"name":"Familie"}}}"#, Some("31611111111@s.whatsapp.net"));
        assert_eq!(messages[0].chat_name.as_deref(), Some("Familie"));
        assert!(messages[0].mentions_me);
        assert_eq!(messages[0].media, Media::Image);
        let url = url::Url::parse("http://127.0.0.1:3005").unwrap();
        assert_eq!(gowa::launch_arguments(&url), ["rest", "--host=127.0.0.1", "--port=3005", "--auto-download-media=false"]);
    }

    #[test]
    fn gowa_download_is_fetched_from_the_gateway_itself() {
        let answer = br#"{"code":"SUCCESS","results":{"filename":"offerte.pdf","file_path":"statics/media/316/2026-10-20/offerte.pdf","file_url":"http://localhost:3000/statics/media/316/2026-10-20/offerte.pdf"}}"#;
        assert_eq!(gowa::download(answer), Some(("/statics/media/316/2026-10-20/offerte.pdf".into(), Some("offerte.pdf".into()))));
        let spaced = gowa::download(br#"{"results":{"file_path":"statics/media/a b.pdf"}}"#);
        assert_eq!(spaced.map(|d| d.0).as_deref(), Some("/statics/media/a%20b.pdf"));
        assert_eq!(gowa::download(br#"{"results":{"file_path":"/etc/passwd"}}"#), None);
        assert_eq!(gowa::download(br#"{"results":{"file_path":"statics/../../etc/passwd"}}"#), None);
    }

    #[test]
    fn chat_lists_are_paged_until_they_run_out() {
        let page = |count: usize, total: &str| {
            let rows: Vec<String> = (0..count).map(|i| format!(r#"{{"jid":"{i}@s.whatsapp.net"}}"#)).collect();
            format!(r#"{{"results":{{"data":[{}],"pagination":{{"limit":100,"offset":0{total}}}}}}}"#, rows.join(","))
        };
        assert_eq!(gowa::next_chat_offset(page(100, "").as_bytes(), 0), Some(100));
        assert_eq!(gowa::next_chat_offset(page(100, r#","total":350"#).as_bytes(), 200), Some(300));
        assert_eq!(gowa::next_chat_offset(page(100, r#","total":200"#).as_bytes(), 100), None);
        assert_eq!(gowa::next_chat_offset(page(40, "").as_bytes(), 300), None);
    }

    #[tokio::test]
    async fn media_comes_from_the_gateway_with_its_type() {
        let server = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in","jid":"31611111111@s.whatsapp.net"}]}"#.into()),
            ("GET /message/*", 200, r#"{"results":{"filename":"a.pdf","file_path":"statics/media/a.pdf"}}"#.into()),
            ("GET /statics/*", 200, "%PDF-1.4".into()),
        ])
        .await;
        let provider = Provider::new(GatewayKind::Gowa, &server.url(""), None).unwrap();
        provider.status().await.unwrap();
        let file = provider.media("31622222222@s.whatsapp.net", "M1").await.unwrap();
        assert_eq!(file.data, b"%PDF-1.4");
        assert_eq!(file.name.as_deref(), Some("a.pdf"));
        assert_eq!(file.mime.as_deref(), Some("text/plain"));
        let asked = server.requests();
        assert!(asked[1].path.starts_with("/message/M1/download?"), "{}", asked[1].path);
        assert!(asked[1].path.contains("device_id=nook"));
        assert_eq!(asked[2].path, "/statics/media/a.pdf");
    }

    #[test]
    fn openwa_answers() {
        assert_eq!(openwa::id("316@s.whatsapp.net"), "316@c.us");
        assert_eq!(openwa::id("1@g.us"), "1@g.us");
        assert!(openwa::needs_start("created"));
        assert_eq!(openwa::error_message(br#"{"statusCode":400,"message":["a","b"]}"#).as_deref(), Some("a, b"));
        let png = base64::engine::general_purpose::STANDARD.encode([0x89, 0x50]);
        assert_eq!(openwa::qr_png(format!(r#"{{"qrCode":"data:image/png;base64,{png}"}}"#).as_bytes()), Some(vec![0x89, 0x50]));
    }

    #[tokio::test]
    async fn gowa_status_send_and_auth() {
        let server = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in","jid":"31611111111@s.whatsapp.net"}]}"#.into()),
            ("POST /send/message", 200, r#"{"results":{"message_id":"M9"}}"#.into()),
        ])
        .await;
        let provider = Provider::new(GatewayKind::Gowa, &server.url(""), Some("nook:geheim")).unwrap();
        assert_eq!(provider.status().await.unwrap().link, LinkState::Connected);
        assert_eq!(provider.send("Hoi", "31622222222@s.whatsapp.net").await.unwrap().as_deref(), Some("M9"));
        let sent = server.requests();
        assert_eq!(sent[0].header("authorization"), Some("Basic bm9vazpnZWhlaW0="));
        assert!(sent[1].path.contains("device_id=nook"));
        assert!(sent[1].body.contains("\"phone\":\"31622222222@s.whatsapp.net\""));
        let down = Provider::new(GatewayKind::Gowa, "http://127.0.0.1:9", None).unwrap();
        assert_eq!(down.status().await, Err(WaError::Unreachable));
    }

    #[tokio::test]
    async fn a_file_goes_to_gowa_as_a_form() {
        let server = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in"}]}"#.into()),
            ("POST /send/image", 200, r#"{"results":{"message_id":"F1"}}"#.into()),
        ])
        .await;
        let provider = Provider::new(GatewayKind::Gowa, &server.url(""), None).unwrap();
        let file =
            OutgoingFile { kind: FileKind::of("image/png", false), name: "a.png", mime: "image/png", bytes: b"PNGDATA", caption: " Look " };
        let id = provider.send_file("31622222222@s.whatsapp.net", &file, Some("M1")).await.unwrap();
        assert_eq!(id.as_deref(), Some("F1"));
        let sent = server.requests();
        let form = sent.iter().find(|r| r.path.starts_with("/send/image")).unwrap();
        assert!(form.path.contains("device_id=nook"));
        assert!(form.body.contains("name=\"caption\"\r\n\r\nLook\r\n"), "{}", form.body);
        assert!(form.body.contains("name=\"reply_message_id\"\r\n\r\nM1"));
        assert!(form.body.contains("name=\"image\"; filename=\"a.png\"\r\nContent-Type: image/png\r\n\r\nPNGDATA"));
        assert_eq!(FileKind::of("audio/ogg", true), FileKind::Voice);
        assert_eq!(FileKind::of("image/gif", false), FileKind::Gif);
        assert_eq!(FileKind::of("application/pdf", false), FileKind::File);
    }

    #[tokio::test]
    async fn gif_sets_playback_flag_and_sticker_uses_sticker_route() {
        let gowa = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in"}]}"#.into()),
            ("POST /send/video", 200, r#"{"results":{"message_id":"G1"}}"#.into()),
            ("POST /send/sticker", 200, r#"{"results":{"message_id":"S1"}}"#.into()),
        ])
        .await;
        let provider = Provider::new(GatewayKind::Gowa, &gowa.url(""), None).unwrap();

        let gif = OutgoingFile {
            kind: FileKind::resolve("video/mp4", Some(crate::chats::OutgoingKind::Gif), false),
            name: "GIF.mp4",
            mime: "video/mp4",
            bytes: b"MP4DATA",
            caption: "Party",
        };
        assert_eq!(provider.send_file("31622222222@s.whatsapp.net", &gif, Some("M2")).await.unwrap().as_deref(), Some("G1"));

        let sticker = OutgoingFile {
            kind: FileKind::resolve("image/webp", Some(crate::chats::OutgoingKind::Sticker), false),
            name: "cat.webp",
            mime: "image/webp",
            bytes: b"WEBPDATA",
            caption: "Ignored",
        };
        assert_eq!(provider.send_file("31622222222@s.whatsapp.net", &sticker, Some("M2")).await.unwrap().as_deref(), Some("S1"));

        let sent = gowa.requests();
        let gif_req = sent.iter().find(|r| r.path.starts_with("/send/video")).unwrap();
        assert!(gif_req.body.contains("name=\"gif_playback\"\r\n\r\ntrue\r\n"), "{}", gif_req.body);
        assert!(gif_req.body.contains("name=\"caption\"\r\n\r\nParty\r\n"), "{}", gif_req.body);
        assert!(gif_req.body.contains("name=\"reply_message_id\"\r\n\r\nM2\r\n"), "{}", gif_req.body);

        let sticker_req = sent.iter().find(|r| r.path.starts_with("/send/sticker")).unwrap();
        assert!(sticker_req.body.contains("name=\"sticker\"; filename=\"cat.webp\""), "{}", sticker_req.body);
        assert!(!sticker_req.body.contains("name=\"caption\""), "{}", sticker_req.body);
        assert!(!sticker_req.body.contains("name=\"reply_message_id\""), "{}", sticker_req.body);

        let openwa = TestServer::start(vec![
            ("GET /api/sessions", 200, r#"[{"id":"s1","name":"nook","status":"ready"}]"#.into()),
            ("POST /api/sessions/s1/messages/send-sticker", 200, r#"{"messageId":"OS1"}"#.into()),
            ("POST /api/sessions/s1/messages/send-video", 200, r#"{"messageId":"OG1"}"#.into()),
        ])
        .await;
        let openwa_provider = Provider::new(GatewayKind::Openwa, &openwa.url(""), Some("secret")).unwrap();
        assert_eq!(openwa_provider.send_file("31622222222@s.whatsapp.net", &sticker, None).await.unwrap().as_deref(), Some("OS1"));
        assert_eq!(openwa_provider.send_file("31622222222@s.whatsapp.net", &gif, None).await.unwrap().as_deref(), Some("OG1"));
        let openwa_sent = openwa.requests();
        let ow_sticker = openwa_sent.iter().find(|r| r.path == "/api/sessions/s1/messages/send-sticker").unwrap();
        assert!(!ow_sticker.body.contains("\"caption\""));
        let ow_gif = openwa_sent.iter().find(|r| r.path == "/api/sessions/s1/messages/send-video").unwrap();
        assert!(ow_gif.body.contains("\"caption\":\"Party\""));
    }

    #[tokio::test]
    async fn a_reply_names_the_message_it_answers() {
        let server = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in"}]}"#.into()),
            ("POST /send/message", 200, r#"{"results":{"message_id":"M10"}}"#.into()),
        ])
        .await;
        let provider = Provider::new(GatewayKind::Gowa, &server.url(""), None).unwrap();
        let id = provider.send_reply("Yes", "31622222222@s.whatsapp.net", Some("M3")).await.unwrap();
        assert_eq!(id.as_deref(), Some("M10"));
        let sent = server.requests();
        let send = sent.iter().find(|r| r.path.starts_with("/send/message")).unwrap();
        assert!(send.body.contains("\"reply_message_id\":\"M3\""), "{}", send.body);
        provider.send("Plain", "31622222222@s.whatsapp.net").await.unwrap();
        assert!(!server.requests().last().unwrap().body.contains("reply_message_id"));
    }

    #[test]
    fn group_members_from_either_gateway() {
        let gowa = serde_json::json!([{"JID": "1@lid", "PhoneNumber": "316111@s.whatsapp.net", "DisplayName": "Ann "}, {"JID": "2@lid"}]);
        assert_eq!(members(&gowa), vec![("316111@s.whatsapp.net".to_string(), "Ann".to_string()), ("2@lid".to_string(), String::new())]);
        let openwa = serde_json::json!([{"id": {"_serialized": "316222@c.us"}, "pushname": "Bo"}, {"id": "x", "isSelf": true}]);
        assert_eq!(members(&openwa), vec![("316222@c.us".to_string(), "Bo".to_string())]);
    }

    #[tokio::test]
    async fn gowa_presence_subscribes_for_open_private_chat() {
        let server = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in"}]}"#.into()),
            ("POST /send/presence", 200, r#"{"code":"SUCCESS"}"#.into()),
            ("POST /user/presence/subscribe", 200, r#"{"code":"SUCCESS"}"#.into()),
        ])
        .await;
        let provider = Provider::new(GatewayKind::Gowa, &server.url(""), None).unwrap();
        // Private chat: available + subscribe.
        provider.set_online(true, Some("31611111111@s.whatsapp.net")).await;
        // Group chat: available only, no subscribe.
        provider.set_online(true, Some("120363000000000001@g.us")).await;
        // @lid chat: available only, no subscribe.
        provider.set_online(true, Some("98765432109876@lid")).await;
        // Going offline: unavailable only.
        provider.set_online(false, None).await;
        let requests = server.requests();
        let subscribes: Vec<_> = requests.iter().filter(|r| r.path.starts_with("/user/presence/subscribe")).collect();
        assert_eq!(subscribes.len(), 1);
        assert!(subscribes[0].body.contains("31611111111@s.whatsapp.net"));
        let presences: Vec<_> = requests.iter().filter(|r| r.path.starts_with("/send/presence")).collect();
        assert_eq!(presences.len(), 4);
        assert!(presences[3].body.contains("\"unavailable\""));
    }

    #[test]
    fn gowa_group_and_person_profiles_parse_all_fields() {
        let group = br#"{
            "results": {
                "Topic": "  Weekly planning  ",
                "TopicSetBy": "31611111111@s.whatsapp.net",
                "TopicSetAt": "2024-06-15T10:30:00Z",
                "GroupCreated": "2023-01-20T08:00:00Z",
                "OwnerJID": "31622222222@s.whatsapp.net",
                "IsAnnounce": true,
                "IsLocked": true,
                "Participants": [
                    {"JID": "31611111111@s.whatsapp.net", "DisplayName": "Anna", "IsAdmin": true},
                    {"JID": "31633333333@s.whatsapp.net", "DisplayName": "Bo", "IsAdmin": false}
                ]
            }
        }"#;
        let gp = gowa::group_profile(group);
        assert_eq!(gp.about.as_deref(), Some("Weekly planning"));
        assert_eq!(gp.about_by.as_deref(), Some("31611111111@s.whatsapp.net"));
        assert!(gp.about_since.as_deref().unwrap().starts_with("2024-06-15"));
        assert!(gp.created.as_deref().unwrap().starts_with("2023-01-20"));
        assert_eq!(gp.created_by.as_deref(), Some("31622222222@s.whatsapp.net"));
        assert_eq!(gp.admins, vec![("31611111111@s.whatsapp.net".to_string(), "Anna".to_string())]);
        assert_eq!(gp.admins_only, Some(true));
        assert_eq!(gp.locked, Some(true));

        let deleted_topic = br#"{"results":{"Topic":"Old","TopicDeleted":true,"GroupCreated":"0001-01-01T00:00:00Z"}}"#;
        let empty_gp = gowa::group_profile(deleted_topic);
        assert!(empty_gp.about.is_none());
        assert!(empty_gp.created.is_none());

        let user = br#"{"results":{"status":"Fresh bread daily","verified_name":"Bakkerij Noord"}}"#;
        let biz = br#"{"results":{"email":"info@bakkerij.nl","address":"Damrak 1","categories":[{"name":"Bakery"},{"name":"Cafe"}],"websites":["https://bakkerij.nl"]}}"#;
        let p = gowa::business_profile(biz, gowa::person_profile(user));
        assert_eq!(p.about.as_deref(), Some("Fresh bread daily"));
        assert_eq!(p.business.as_deref(), Some("Bakkerij Noord"));
        assert_eq!(p.verified, Some(true));
        assert_eq!(p.email.as_deref(), Some("info@bakkerij.nl"));
        assert_eq!(p.address.as_deref(), Some("Damrak 1"));
        assert_eq!(p.category.as_deref(), Some("Bakery, Cafe"));
        assert_eq!(p.website.as_deref(), Some("https://bakkerij.nl"));
    }

    #[test]
    fn openwa_group_and_person_profiles_parse_fields() {
        let group = br#"{
            "description": "Team updates",
            "owner": "31611111111@c.us",
            "createdAt": 1700000000,
            "isAnnounce": true,
            "isReadOnly": false,
            "participants": [
                {"id": "31611111111@c.us", "name": "Anna", "isSuperAdmin": true}
            ]
        }"#;
        let gp = openwa::group_profile(group);
        assert_eq!(gp.about.as_deref(), Some("Team updates"));
        assert_eq!(gp.created_by.as_deref(), Some("31611111111@c.us"));
        assert!(gp.created.is_some());
        assert_eq!(gp.admins_only, Some(true));
        assert_eq!(gp.locked, Some(false));
        assert_eq!(gp.admins.len(), 1);

        let contact = br#"{"pushName":"Anna B","isBlocked":true}"#;
        let p = openwa::person_profile(contact);
        assert_eq!(p.own_name.as_deref(), Some("Anna B"));
        assert_eq!(p.blocked, Some(true));
    }
}
