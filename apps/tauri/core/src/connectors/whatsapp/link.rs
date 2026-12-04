//! WhatsApp live: Nook praat met de lokale koppeling van de gebruiker (GOWA, die Nook op de desktop kan starten, of
//! OpenWA), krijgt nieuwe berichten op een webhook op 127.0.0.1 (en kijkt zelf als die niet komt), en houdt de
//! gesprekken alleen in het geheugen: niets van een bericht gaat naar schijf of een logboek, en alles is weg als Nook
//! stopt of WhatsApp uitgaat. Versturen kan alleen naar chats op de telefoon, hooguit zes per minuut, en alleen na
//! Uitvoeren of nadat de gebruiker zelf antwoordde.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use async_trait::async_trait;
use base64::Engine;
use chrono::{DateTime, Utc};
use serde::Serialize;
use serde_json::{json, Value};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

use super::provider::{ChatInfo, LinkState, Provider, WaError};
use super::{
    files, jid, match_recipient, overview, parse_webhook, verify, ChatKind, ChatMode, Conversation, HttpRequest, Inbox, Message, Outcome,
    Parse, RateLimit, WebhookEvent, WhatsAppSettings, CREDENTIAL_ACCOUNT, KEEP, MAX_LENGTH, SECRET_ACCOUNT, WEBHOOK_PATH,
};
use crate::brain::LoopTool;
use crate::connectors::hub::{Connector, Env, Scope};
use crate::connectors::{CResult, ConnectorError, ConnectorItem, ConnectorState, ConnectorStatus, ErrorKind, Tone};

/// How many of the phone's chats Nook lists at most: every one the gateway knows, short of an account so large that
/// listing it would slow the chat list and search down.
const CHAT_LIST_LIMIT: usize = 5000;

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind", content = "message")]
pub enum Link {
    Off,
    Connecting,
    /// De koppeling draait, WhatsApp is nog niet gekoppeld: de QR staat in de instellingen.
    NeedsQr,
    Connected,
    Unreachable,
    Unauthorized,
    Failed(String),
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase", tag = "kind", content = "message")]
pub enum Webhook {
    Off,
    Listening,
    Registered,
    PortBusy,
    Refused(String),
}

/// Een nieuw bericht dat de gebruiker moet zien (geen stille groep, niet van jezelf).
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Arrived {
    /// The chat's key across accounts (its JID for the first account).
    pub chat: String,
    /// The shared inbox's key of the chat.
    pub key: String,
    pub name: String,
    pub preview: String,
    pub unread: usize,
}

/// One chat in Settings › WhatsApp › Per chat: its kind, its choice, and whether it is hidden.
#[derive(Debug, Clone, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SettingsChat {
    pub jid: String,
    pub name: String,
    pub kind: ChatKind,
    pub mode: ChatMode,
    pub hidden: bool,
}

/// How many chats' pictures one request fetches, and how long a chat without one waits before it is asked again.
const AVATAR_BATCH: usize = 60;
const AVATAR_RETRY: Duration = Duration::from_secs(6 * 3600);
/// How many of a chat's newest photos, videos and documents its card fetches to show.
pub const PREVIEW_COUNT: usize = 6;
/// How many fetched files stay at most; the oldest go first, from memory and from disk.
pub const PREVIEW_LIMIT: usize = 48;
/// How long a preview that failed waits before it is tried again (matches Mac `previewRetry`).
const PREVIEW_RETRY: Duration = Duration::from_secs(3);
/// How many messages are fetched when catching up a chat that moved behind the inbox (`WhatsAppLink.lineFetch`).
const LINE_FETCH: usize = 5;
/// Waits (seconds) between arrival-fetch retries: the gateway may not have stored a message yet when its webhook fires.
const ARRIVAL_WAITS: &[u64] = &[0, 1, 3, 8];

/// Hoe het ervoor staat, voor de instellingen.
#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct LinkView {
    pub link: Link,
    pub webhook: Webhook,
    pub status_line: String,
    pub webhook_line: String,
    /// De QR als data-URL, zolang er een te scannen is.
    pub qr: Option<String>,
    pub me: Option<String>,
    pub unread: usize,
    pub hidden_chats: usize,
    pub gowa_running: bool,
}

#[derive(Default)]
struct Inner {
    provider: Option<Arc<Provider>>,
    inbox: Inbox,
    link: Option<Link>,
    webhook: Option<Webhook>,
    qr: Option<Vec<u8>>,
    qr_expiry: Option<DateTime<Utc>>,
    me: Option<String>,
    known: Vec<ChatInfo>,
    generation: u64,
    backfilled: bool,
    /// When this link began taking messages live (its backfill): a quiet chat that moved after it should be caught up.
    live_since: Option<DateTime<Utc>>,
    /// The newest `ChatInfo::last` already asked for per chat, so a behind move is fetched at most once.
    caught_up: HashMap<String, DateTime<Utc>>,
    last_webhook: Option<DateTime<Utc>>,
    last_poll: Option<DateTime<Utc>>,
    last_chat_list: Option<DateTime<Utc>>,
    naming: HashSet<String>,
    rate: Option<RateLimit>,
    failures: u32,
    tick: u64,
    refreshing: bool,
    polling: bool,
    /// The chat currently open in Nook (so the gateway stays online and watches its typing).
    online_chat: Option<String>,
    /// Live typists per inbox thread key (`app#id`), ephemeral in memory only.
    typing: crate::chats::typing::TypingState,
    /// Chats whose older messages were fetched for the card: once per chat while linked.
    /// How many extra pages of older messages each chat asked for (`load_history`).
    history_pages: HashMap<String, usize>,
    /// Files the card shows or the user opened, by message id (oldest first in `preview_order`).
    previews: HashMap<String, PathBuf>,
    preview_order: VecDeque<String>,
    previews_loading: HashSet<String>,
    preview_failed: HashMap<String, Instant>,
    /// Each chat's picture bytes (a person's profile photo, a group's), once fetched; the chats asked for and found
    /// without one are asked again after [`AVATAR_RETRY`].
    avatars: HashMap<String, Vec<u8>>,
    avatar_asked: HashMap<String, Instant>,
}

/// Een chat die bij een zoekvraag past: id, naam en de berichten die passen.
type Found = (String, String, Vec<Message>);
type ArrivedFn = Arc<dyn Fn(Arrived) + Send + Sync>;
type ChangedFn = Arc<dyn Fn() + Send + Sync>;
type ReceiptFn = Arc<dyn Fn(String) + Send + Sync>;
type TypingFn = Arc<dyn Fn(String, Vec<String>) + Send + Sync>;

pub struct WhatsAppLink {
    env: Arc<Env>,
    /// The account this link is for: empty for the first, else its id ([`super::accounts::WaAccount`]).
    account: String,
    inner: Mutex<Inner>,
    tasks: Mutex<Vec<tokio::task::JoinHandle<()>>>,
    gowa: Mutex<Gowa>,
    /// Alleen op de desktop mag Nook GOWA zelf starten.
    desktop: bool,
    on_arrived: Mutex<Option<ArrivedFn>>,
    on_changed: Mutex<Option<ChangedFn>>,
    on_receipt: Mutex<Option<ReceiptFn>>,
    on_typing: Mutex<Option<TypingFn>>,
    /// Where fetched files wait for the app that shows them: a folder of Nook's own in its data directory, emptied
    /// when Nook starts, when WhatsApp stops and when Nook quits.
    files_dir: Mutex<PathBuf>,
}

#[derive(Default)]
struct Gowa {
    child: Option<std::process::Child>,
    signature: Option<String>,
    last_start: Option<std::time::Instant>,
}

impl WhatsAppLink {
    pub fn new(env: Arc<Env>, desktop: bool) -> Arc<Self> {
        Self::for_account(env, desktop, "")
    }

    /// The link of one account (empty: the first), on a device (GOWA) or session (OpenWA) of its own.
    pub fn for_account(env: Arc<Env>, desktop: bool, account: &str) -> Arc<Self> {
        let inbox = super::Inbox::for_account(env.chats.clone(), account);
        let files = if account.is_empty() { "WhatsApp files".to_string() } else { format!("WhatsApp files ({account})") };
        let link = Arc::new(Self {
            env,
            account: account.to_string(),
            inner: Mutex::new(Inner { inbox, ..Default::default() }),
            tasks: Mutex::default(),
            gowa: Mutex::default(),
            desktop,
            on_arrived: Mutex::default(),
            on_changed: Mutex::default(),
            on_receipt: Mutex::default(),
            on_typing: Mutex::default(),
            files_dir: Mutex::new(crate::paths::support_directory().join(files)),
        });
        link.restore_preview_index();
        link
    }

    /// The account this link is for: empty for the first.
    pub fn account(&self) -> &str {
        &self.account
    }

    /// This account's own number (JID), once linked.
    pub fn me(&self) -> Option<String> {
        self.with(|i| i.me.clone())
    }

    /// A chat of this account as the rest of Nook knows it ([`super::accounts::chat_key`]).
    pub fn chat_key(&self, chat: &str) -> String {
        super::accounts::chat_key(&jid::normalized(chat), &self.account)
    }

    fn keyed(&self, mut c: Conversation) -> Conversation {
        c.id = self.chat_key(&c.id);
        for m in &mut c.messages {
            m.chat = c.id.clone();
        }
        c
    }

    /// The account's name on its chats from now on (`None` while only one account is linked).
    pub fn set_label(&self, label: Option<String>) {
        self.with(|i| i.inbox.set_label(label));
    }

    /// The port of this account's webhook; `None` for an account that is gone.
    fn port(&self) -> Option<u16> {
        self.settings().webhook_port_of(&self.account)
    }

    /// An added account you removed: its device or session goes from the gateway (which unlinks it from the phone) and
    /// what Nook kept of it goes too.
    pub async fn remove(&self) {
        let provider = self.with(|i| i.provider.clone()).or_else(|| self.make_provider().map(Arc::new));
        self.stop(true);
        if let Some(p) = provider {
            p.remove_account().await;
        }
        self.clear_files();
    }

    /// Your own messages in a chat got new ticks (delivered, read).
    pub fn on_receipt(&self, f: impl Fn(String) + Send + Sync + 'static) {
        *self.on_receipt.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(f));
    }

    /// Live typing state changed for a chat (`inbox_key`, active typist names).
    pub fn on_typing(&self, f: impl Fn(String, Vec<String>) + Send + Sync + 'static) {
        *self.on_typing.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(f));
    }

    fn emit_typing(&self, key: String, names: Vec<String>) {
        let f = self.on_typing.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(f) = f {
            f(key, names);
        }
    }

    /// Names of people currently typing in the inbox thread `key` (`whatsapp#chat`).
    pub fn typing_in(&self, key: &str) -> Vec<String> {
        self.with(|i| i.typing.names(key, Utc::now()))
    }

    /// Snapshot of all WhatsApp chats that currently have active typists, keyed by inbox key.
    pub fn all_typing(&self) -> HashMap<String, Vec<String>> {
        self.with(|i| i.typing.all_names(Utc::now()))
    }

    /// A WhatsApp chat opened in Nook (its JID), or none is open any more (`None`). Tells the gateway to stay online
    /// and subscribe to the open private chat's presence so typing reaches this device.
    pub fn set_online(self: &Arc<Self>, chat: Option<&str>) {
        let key = chat.map(jid::normalized);
        let Some(provider) = self.with(|i| {
            if i.online_chat == key || i.link != Some(Link::Connected) {
                return None;
            }
            i.online_chat = key.clone();
            i.provider.clone()
        }) else {
            return;
        };
        if let Ok(rt) = tokio::runtime::Handle::try_current() {
            rt.spawn(async move {
                provider.set_online(key.is_some(), key.as_deref()).await;
            });
        }
    }

    /// Whether a message's file is fetched the moment it comes in: a photo, a sticker or a voice message (small and
    /// shown as itself). A video or document is fetched lazily when its bubble comes into view or is opened.
    pub fn fetches_on_arrival(media: &super::Media) -> bool {
        matches!(media, super::Media::Image | super::Media::Sticker | super::Media::Voice)
    }

    /// Another folder for fetched files (tests).
    pub fn set_files_dir(&self, dir: PathBuf) {
        *self.files_dir.lock().unwrap_or_else(|e| e.into_inner()) = dir;
        self.with(|i| {
            i.previews.clear();
            i.preview_order.clear();
        });
        self.restore_preview_index();
    }

    pub fn files_dir(&self) -> PathBuf {
        self.files_dir.lock().unwrap_or_else(|e| e.into_inner()).clone()
    }

    /// Removes every fetched file.
    pub fn clear_files(&self) {
        self.with(|i| {
            i.previews.clear();
            i.preview_order.clear();
        });
        let _ = std::fs::remove_dir_all(self.files_dir());
    }

    pub fn on_arrived(&self, f: impl Fn(Arrived) + Send + Sync + 'static) {
        *self.on_arrived.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(f));
    }

    pub fn on_changed(&self, f: impl Fn() + Send + Sync + 'static) {
        *self.on_changed.lock().unwrap_or_else(|e| e.into_inner()) = Some(Arc::new(f));
    }

    fn changed(&self) {
        let f = self.on_changed.lock().unwrap_or_else(|e| e.into_inner()).clone();
        if let Some(f) = f {
            f();
        }
    }

    fn with<T>(&self, f: impl FnOnce(&mut Inner) -> T) -> T {
        f(&mut self.inner.lock().unwrap_or_else(|e| e.into_inner()))
    }

    pub fn settings(&self) -> WhatsAppSettings {
        self.env.store.read(|c| c.whatsapp.clone())
    }

    pub fn update_settings(self: &Arc<Self>, f: impl FnOnce(&mut WhatsAppSettings)) {
        self.env.store.update(|c| f(&mut c.whatsapp));
        self.settings_changed();
    }

    /// GOWA: `user:pass` voor basic auth. OpenWA: de API-sleutel.
    pub fn set_credential(self: &Arc<Self>, value: &str) -> CResult<()> {
        self.env.secrets.write(CREDENTIAL_ACCOUNT, value).map_err(ConnectorError::new)?;
        self.settings_changed();
        Ok(())
    }

    pub fn has_credential(&self) -> bool {
        self.env.secret(CREDENTIAL_ACCOUNT).is_some()
    }

    /// Het geheim van de webhook, één keer gemaakt (willekeurig, 64 hex-tekens).
    fn webhook_secret(&self) -> String {
        if let Some(s) = self.env.secret(SECRET_ACCOUNT).filter(|s| s.len() >= 16) {
            return s;
        }
        let mut bytes = [0u8; 32];
        rand::TryRng::try_fill_bytes(&mut rand::rngs::SysRng, &mut bytes).expect("de systeemgenerator geeft willekeurige bytes");
        let secret = super::hex(&bytes);
        let _ = self.env.secrets.write(SECRET_ACCOUNT, &secret);
        secret
    }

    fn make_provider(&self) -> Option<Provider> {
        let s = self.settings();
        let others = s.accounts.iter().map(|a| a.id.clone()).filter(|id| *id != self.account);
        Provider::new(s.gateway, &s.address(), self.env.secret(CREDENTIAL_ACCOUNT).as_deref())
            .map(|p| p.for_account(Some(self.account.as_str()), others))
    }

    pub fn is_connected(&self) -> bool {
        self.with(|i| i.link == Some(Link::Connected))
    }

    fn link(&self) -> Link {
        self.with(|i| i.link.clone().unwrap_or(Link::Off))
    }

    /// Eén keer bij de start.
    pub fn start(self: &Arc<Self>) {
        self.clear_files();
        self.update();
    }

    /// Instellingen veranderd (aan/uit, koppeling, adres, wachtwoord, poort): opnieuw beginnen.
    pub fn settings_changed(self: &Arc<Self>) {
        let enabled = self.settings().enabled;
        self.stop(!enabled);
        self.update();
        self.changed();
    }

    fn update(self: &Arc<Self>) {
        let enabled = self.settings().enabled;
        let running = self.with(|i| i.provider.is_some());
        if enabled && !running {
            self.begin();
        } else if !enabled && running {
            self.stop(true);
        }
    }

    fn begin(self: &Arc<Self>) {
        let Some(provider) = self.make_provider() else {
            self.with(|i| i.link = Some(Link::Failed("Het adres van de WhatsApp-koppeling klopt niet. Kijk bij Geavanceerd.".into())));
            return;
        };
        let kind = provider.kind;
        self.with(|i| {
            i.provider = Some(Arc::new(provider));
            i.generation += 1;
            i.link = Some(Link::Connecting);
            i.rate = Some(RateLimit::new(6, 60));
        });
        self.start_listener(kind);
        self.sync_gowa();
        let me = Arc::downgrade(self);
        let timer = tokio::spawn(async move {
            loop {
                tokio::time::sleep(Duration::from_secs(5)).await;
                let Some(link) = me.upgrade() else { break };
                link.on_tick();
            }
        });
        self.tasks.lock().unwrap_or_else(|e| e.into_inner()).push(timer);
        self.refresh();
    }

    fn stop(&self, forget: bool) {
        for task in self.tasks.lock().unwrap_or_else(|e| e.into_inner()).drain(..) {
            task.abort();
        }
        let offline = self.with(|i| {
            let offline = i.online_chat.take().and_then(|_| i.provider.clone());
            i.generation += 1;
            i.refreshing = false;
            i.polling = false;
            i.provider = None;
            i.avatars.clear();
            i.avatar_asked.clear();
            i.link = None;
            i.webhook = None;
            i.qr = None;
            i.me = None;
            i.backfilled = false;
            i.live_since = None;
            i.caught_up.clear();
            i.last_webhook = None;
            i.naming.clear();
            i.failures = 0;
            i.typing.clear();
            i.history_pages.clear();
            i.previews.clear();
            i.preview_order.clear();
            i.previews_loading.clear();
            i.preview_failed.clear();
            if forget {
                i.inbox.clear();
                i.known.clear();
            }
            offline
        });
        if let Some(provider) = offline {
            if let Ok(rt) = tokio::runtime::Handle::try_current() {
                rt.spawn(async move {
                    provider.set_online(false, None).await;
                });
            }
        }
        self.clear_files();
        if !self.settings().enabled && self.account.is_empty() {
            self.stop_gowa();
        }
    }

    fn on_tick(self: &Arc<Self>) {
        let (tick, connected, failures) = self.with(|i| {
            i.tick += 1;
            (i.tick, i.link == Some(Link::Connected), i.failures)
        });
        if !connected {
            // Elke 5 s tijdens het koppelen; elke 30 s als de koppeling al een minuut weg is.
            if failures > 12 && tick % 6 != 0 {
                return;
            }
            self.refresh();
        } else {
            if tick % 12 == 0 {
                self.refresh();
            }
            if tick % 4 == 0 {
                self.poll();
            }
        }
    }

    // Status en QR

    pub fn refresh(self: &Arc<Self>) {
        let Some((provider, gen)) = self.with(|i| {
            if i.refreshing {
                return None;
            }
            i.refreshing = true;
            i.provider.clone().map(|p| (p, i.generation))
        }) else {
            return;
        };
        let me = self.clone();
        tokio::spawn(async move {
            me.refresh_with(provider, gen).await;
            me.with(|i| {
                if i.generation == gen {
                    i.refreshing = false;
                }
            });
            me.changed();
        });
    }

    async fn refresh_with(self: &Arc<Self>, provider: Arc<Provider>, gen: u64) {
        let current = |me: &Self| me.with(|i| i.generation == gen);
        match provider.status().await {
            Ok(status) => {
                if !current(self) {
                    return;
                }
                self.with(|i| {
                    i.failures = 0;
                    i.me = status.me.clone();
                });
                match status.link {
                    LinkState::Connected => {
                        let (listening, backfilled, stale_chats) = self.with(|i| {
                            if i.link != Some(Link::Connected) {
                                i.qr = None;
                            }
                            i.link = Some(Link::Connected);
                            (
                                i.webhook == Some(Webhook::Listening),
                                i.backfilled,
                                i.last_chat_list.map(|t| (Utc::now() - t).num_seconds() > 300).unwrap_or(true),
                            )
                        });
                        if listening {
                            self.register(&provider, gen).await;
                        }
                        if !backfilled && current(self) {
                            self.backfill(&provider, gen).await;
                        }
                        if stale_chats {
                            self.load_chats(&provider, gen).await;
                        }
                    }
                    LinkState::NeedsQr => {
                        let ask = self.with(|i| {
                            i.link = Some(Link::NeedsQr);
                            let due = i.qr.is_none() || i.qr_expiry.map(|e| Utc::now() > e).unwrap_or(true);
                            if due {
                                // 15 s niet opnieuw vragen, ook als er niets kwam: elke GOWA-login herstart het koppelen.
                                i.qr_expiry = Some(Utc::now() + chrono::Duration::seconds(15));
                            }
                            due
                        });
                        if ask {
                            if let Ok(Some((png, seconds))) = provider.qr_code().await {
                                self.with(|i| {
                                    if i.generation == gen {
                                        i.qr = Some(png);
                                        i.qr_expiry = Some(Utc::now() + chrono::Duration::seconds(seconds as i64));
                                    }
                                });
                            }
                        }
                    }
                    LinkState::Connecting => self.with(|i| i.link = Some(Link::Connecting)),
                }
            }
            Err(e) => {
                if current(self) {
                    self.apply(e);
                }
            }
        }
    }

    fn apply(self: &Arc<Self>, error: WaError) {
        let not_logged_in = error == WaError::NotLoggedIn;
        let unreachable = error == WaError::Unreachable;
        self.with(|i| {
            i.link = Some(match error {
                WaError::Unreachable => Link::Unreachable,
                WaError::Unauthorized => Link::Unauthorized,
                WaError::NotLoggedIn => Link::NeedsQr,
                WaError::Refused(why) => Link::Failed(why),
            });
            if !not_logged_in {
                i.failures += 1;
            }
        });
        // GOWA die Nook startte en weg is (gecrasht, gestopt): opnieuw gestart, hooguit één keer per minuut.
        if unreachable {
            self.sync_gowa();
        }
    }

    /// De koppeling in één zin, voor de instellingen en voor het brein als WhatsApp niet bereikbaar is.
    pub fn status_line(&self) -> String {
        status_text(&self.link(), self.with(|i| i.me.clone()).as_deref())
    }

    pub fn view(&self) -> LinkView {
        let settings = self.settings();
        let port = settings.webhook_port_of(&self.account).unwrap_or(0);
        let filters = settings.filters();
        self.with(|i| {
            let webhook = i.webhook.clone().unwrap_or(Webhook::Off);
            LinkView {
                link: i.link.clone().unwrap_or(Link::Off),
                status_line: status_text(i.link.as_ref().unwrap_or(&Link::Off), i.me.as_deref()),
                webhook_line: match &webhook {
                    Webhook::Off => String::new(),
                    Webhook::Listening => format!("Wacht op berichten op 127.0.0.1:{port}…"),
                    Webhook::Registered => "Nieuwe berichten komen direct binnen.".into(),
                    Webhook::PortBusy => format!("Poort {port} is bezet: Nook kijkt elke 20 seconden zelf."),
                    Webhook::Refused(why) => format!("De koppeling weigerde de webhook ({why}): Nook kijkt elke 20 seconden zelf."),
                },
                webhook,
                qr: i.qr.as_ref().map(|png| format!("data:image/png;base64,{}", base64::engine::general_purpose::STANDARD.encode(png))),
                me: i.me.clone(),
                unread: i.inbox.visible_unread(&filters),
                hidden_chats: settings.ignored.len(),
                gowa_running: false,
            }
        })
    }

    /// De gesprekken die de interface toont, nieuwste eerst.
    pub fn visible(&self) -> Vec<super::Conversation> {
        let filters = self.settings().filters();
        self.with(|i| i.inbox.visible(&filters)).into_iter().map(|c| self.keyed(c)).collect()
    }

    /// Every chat for the Chats tab, as on the Mac: the ones with messages here and then the rest of the phone's chats
    /// from the gateway, newest first. Quiet groups are in; hidden chats and status updates are not.
    pub fn chat_list(&self) -> Vec<super::Conversation> {
        let ignored = self.settings().ignored;
        self.with(|i| {
            let mut out: Vec<super::Conversation> =
                i.inbox.sorted().into_iter().filter(|c| !ignored.contains(&c.id) && c.kind != super::ChatKind::Status).collect();
            let have: HashSet<String> = out.iter().map(|c| c.id.clone()).collect();
            for k in &i.known {
                let kind = jid::kind(&k.jid);
                if have.contains(&k.jid) || ignored.contains(&k.jid) || kind == super::ChatKind::Status {
                    continue;
                }
                out.push(super::Conversation {
                    id: k.jid.clone(),
                    name: if jid::is_placeholder_name(&k.jid, &k.name) { jid::fallback_name(&k.jid) } else { k.name.clone() },
                    is_group: kind == super::ChatKind::Group,
                    kind,
                    messages: vec![],
                    unread: 0,
                    last_activity: k.last,
                });
            }
            out.sort_by_key(|c| std::cmp::Reverse(c.last_activity));
            out
        })
        .into_iter()
        .map(|c| self.keyed(c))
        .collect()
    }

    pub fn gowa_running(&self) -> bool {
        let mut g = self.gowa.lock().unwrap_or_else(|e| e.into_inner());
        match g.child.as_mut() {
            Some(c) => matches!(c.try_wait(), Ok(None)),
            None => false,
        }
    }

    // Webhook

    fn start_listener(self: &Arc<Self>, kind: super::GatewayKind) {
        let secret = self.webhook_secret();
        let Some(port) = self.port() else {
            self.with(|i| i.webhook = Some(Webhook::PortBusy));
            return;
        };
        let me = self.clone();
        let task = tokio::spawn(async move {
            let listener = match TcpListener::bind(("127.0.0.1", port)).await {
                Ok(l) => l,
                Err(_) => {
                    me.with(|i| i.webhook = Some(Webhook::PortBusy));
                    me.changed();
                    return;
                }
            };
            me.with(|i| {
                if i.webhook.is_none() || i.webhook == Some(Webhook::PortBusy) {
                    i.webhook = Some(Webhook::Listening);
                }
            });
            me.refresh();
            loop {
                let Ok((mut socket, peer)) = listener.accept().await else { continue };
                // Alleen de loopback: de luisteraar zit er al aan vast, dit is een tweede slot.
                if !peer.ip().is_loopback() {
                    continue;
                }
                let me = me.clone();
                let secret = secret.clone();
                tokio::spawn(async move {
                    let mut buffer = vec![];
                    let mut chunk = [0u8; 16_384];
                    let read = async {
                        loop {
                            let n = socket.read(&mut chunk).await.unwrap_or(0);
                            if n > 0 {
                                buffer.extend_from_slice(&chunk[..n]);
                            }
                            match HttpRequest::parse(&buffer, 1_000_000) {
                                Parse::Incomplete if n > 0 => continue,
                                other => return other,
                            }
                        }
                    };
                    // Een verzoek dat nooit af komt, wordt na 10 seconden verbroken.
                    let parsed = tokio::time::timeout(Duration::from_secs(10), read).await.unwrap_or(Parse::Invalid);
                    let response = match parsed {
                        Parse::Done(request) => {
                            let status = if request.method != "POST" || !request.path.starts_with(WEBHOOK_PATH) {
                                404
                            } else if !verify(kind, &request.headers, &request.body, &secret) {
                                401
                            } else {
                                me.received(&request.body, kind);
                                200
                            };
                            let reason = match status {
                                200 => "OK",
                                401 => "Unauthorized",
                                _ => "Not Found",
                            };
                            HttpRequest::response(status, reason)
                        }
                        _ => HttpRequest::response(400, "Bad Request"),
                    };
                    let _ = socket.write_all(&response).await;
                    let _ = socket.shutdown().await;
                });
            }
        });
        self.tasks.lock().unwrap_or_else(|e| e.into_inner()).push(task);
    }

    async fn register(&self, provider: &Provider, gen: u64) {
        let Some(port) = self.port() else { return };
        let url = format!("http://127.0.0.1:{port}{WEBHOOK_PATH}");
        match provider.register_webhook(&url, &self.webhook_secret()).await {
            Ok(()) => self.with(|i| {
                if i.generation == gen {
                    i.webhook = Some(Webhook::Registered);
                }
            }),
            Err(WaError::Refused(why)) => self.with(|i| {
                if i.generation == gen {
                    i.webhook = Some(Webhook::Refused(why));
                }
            }),
            // De volgende controle probeert het opnieuw.
            Err(_) => {}
        }
    }

    fn received(self: &Arc<Self>, body: &[u8], kind: super::GatewayKind) {
        let me = self.with(|i| {
            i.last_webhook = Some(Utc::now());
            if i.webhook != Some(Webhook::Registered) {
                i.webhook = Some(Webhook::Registered);
            }
            i.me.clone()
        });
        match parse_webhook(kind, body, me.as_deref()) {
            Some(WebhookEvent::Message(message)) => self.ingest(vec![message], true),
            Some(WebhookEvent::Receipt { ids, chat, status }) => {
                if let Some(changed) = self.with(|i| i.inbox.apply_receipt(status, &ids, &chat)) {
                    let f = self.on_receipt.lock().unwrap_or_else(|e| e.into_inner()).clone();
                    if let Some(f) = f {
                        f(changed);
                    }
                }
            }
            Some(WebhookEvent::Reaction { chat, message, emoji, sender, from_me }) => {
                let key = super::Inbox::key_in(&self.account, &chat);
                let who = if from_me { String::new() } else { self.person_name(&chat, &sender) };
                self.env.chats.with(|inbox| inbox.react_as(&key, &message, &emoji, &who));
            }
            Some(WebhookEvent::Edited { chat, message, text }) => {
                let key = super::Inbox::key_in(&self.account, &chat);
                self.env.chats.with(|inbox| inbox.edit_message(&key, &message, &text));
            }
            Some(WebhookEvent::Revoked { chat, message }) => {
                let key = super::Inbox::key_in(&self.account, &chat);
                self.env.chats.with(|inbox| inbox.withdraw_message(&key, &message));
            }
            Some(WebhookEvent::PollVote { chat, poll, voter, choice, from_me }) => {
                let key = super::Inbox::key_in(&self.account, &chat);
                let (id, name) = if from_me {
                    ("\u{1}me".to_string(), String::new())
                } else {
                    (jid::normalized(&voter), self.person_name(&chat, &voter))
                };
                let ballot = crate::chats::poll::Ballot { name, mine: from_me, choice };
                self.env.chats.with(|inbox| inbox.ballot(&key, &poll, &id, ballot));
            }
            Some(WebhookEvent::Typing { chat, people }) => {
                let normalized = jid::normalized(&chat);
                let inbox_key = super::Inbox::key_in(&self.account, &normalized);
                let group = jid::is_group(&normalized);
                let me_norm = me.as_deref().map(jid::normalized);
                let now = Utc::now();
                let until = now + chrono::Duration::seconds(crate::chats::typing::TypingState::DEFAULT_HOLD_SECS);
                let mut any_active = false;
                let mut touched = false;
                for typing in people {
                    let person = if group { jid::normalized(&typing.from) } else { normalized.clone() };
                    if me_norm.as_deref().is_some_and(|m| jid::same_user(&person, m)) {
                        continue;
                    }
                    if typing.active {
                        let name = if !group {
                            String::new()
                        } else if !typing.name.is_empty() {
                            typing.name
                        } else {
                            self.person_name(&normalized, &typing.from)
                        };
                        self.with(|i| i.typing.typing(&inbox_key, &person, &name, until));
                        any_active = true;
                        touched = true;
                    } else if self.with(|i| i.typing.stopped(&inbox_key, &person)) {
                        touched = true;
                    }
                }
                if touched {
                    let names = self.typing_in(&inbox_key);
                    self.emit_typing(inbox_key, names);
                }
                if any_active {
                    let weak = Arc::downgrade(self);
                    let gen = self.with(|i| i.generation);
                    if let Ok(rt) = tokio::runtime::Handle::try_current() {
                        rt.spawn(async move {
                            tokio::time::sleep(Duration::from_millis(
                                (crate::chats::typing::TypingState::DEFAULT_HOLD_SECS as u64) * 1000 + 250,
                            ))
                            .await;
                            let Some(link) = weak.upgrade() else { return };
                            let expired = link.with(|i| {
                                if i.generation != gen {
                                    return vec![];
                                }
                                let now = Utc::now();
                                i.typing
                                    .expire_keys(now)
                                    .into_iter()
                                    .map(|k| {
                                        let names = i.typing.names(&k, now);
                                        (k, names)
                                    })
                                    .collect::<Vec<_>>()
                            });
                            for (k, names) in expired {
                                link.emit_typing(k, names);
                            }
                        });
                    }
                }
                return;
            }
            _ => {}
        }
        self.changed();
    }

    /// Who `sender` is in `chat`, by name: the person a private chat is with, the name a group member wrote under, a
    /// chat on the phone with their number, else their number.
    fn person_name(&self, chat: &str, sender: &str) -> String {
        let person = jid::normalized(sender);
        let key = super::Inbox::key_in(&self.account, chat);
        let from_messages = self.env.chats.read(|inbox| {
            let thread = inbox.threads.get(&key)?;
            if !jid::is_group(chat) {
                return Some(thread.name.clone());
            }
            thread
                .messages
                .iter()
                .rev()
                .find(|m| m.sender_id.as_deref().is_some_and(|s| jid::same_user(s, &person)) && !m.sender.is_empty())
                .map(|m| m.sender.clone())
        });
        from_messages
            .or_else(|| {
                self.with(|i| i.known.iter().find(|k| jid::same_user(&k.jid, &person)).map(|k| k.name.clone()).filter(|n| !n.is_empty()))
            })
            .unwrap_or_else(|| jid::display_number(&person))
    }

    fn webhook_alive(&self) -> bool {
        self.with(|i| i.last_webhook.map(|t| (Utc::now() - t).num_seconds() < 300).unwrap_or(false))
    }

    // Berichten

    /// De laatste uren geschiedenis na het koppelen: bewaard, maar niets telt als nieuw.
    async fn backfill(self: &Arc<Self>, provider: &Provider, gen: u64) {
        let me_id = self.with(|i| {
            i.backfilled = true;
            i.live_since = Some(Utc::now());
            i.me.clone()
        });
        let since = Utc::now() - chrono::Duration::hours(12);
        let Ok(messages) = provider.recent_messages(since, me_id.as_deref()).await else { return };
        let filters = self.settings().filters();
        let chats: Vec<String> = self.with(|i| {
            if i.generation != gen {
                return vec![];
            }
            let mut chats = vec![];
            for m in messages {
                chats.push(jid::normalized(&m.chat));
                i.inbox.add(m, &filters, None, true);
            }
            i.last_poll = Some(Utc::now());
            chats
        });
        for chat in chats {
            self.name_group(&chat);
        }
    }

    async fn load_chats(&self, provider: &Provider, gen: u64) {
        self.with(|i| i.last_chat_list = Some(Utc::now()));
        let chats = match provider.chats(CHAT_LIST_LIMIT).await {
            Ok(chats) => chats,
            Err(e) => {
                log::warn!("WhatsApp: chat list failed: {e:?}");
                return;
            }
        };
        self.with(|i| {
            if i.generation == gen {
                i.known = chats.into_iter().map(|c| ChatInfo { jid: jid::normalized(&c.jid), ..c }).collect();
            }
        });
        // The gateway names a group it has no subject for after its id: ask for the real names of the newest ones.
        let unnamed: Vec<String> = self.with(|i| {
            i.known
                .iter()
                .filter(|k| jid::is_group(&k.jid) && jid::is_placeholder_name(&k.jid, &k.name))
                .take(40)
                .map(|k| k.jid.clone())
                .collect()
        });
        for chat in unnamed {
            if let Some(name) = provider.group_name(&chat).await {
                self.with(|i| {
                    if i.generation == gen {
                        if let Some(k) = i.known.iter_mut().find(|k| k.jid == chat) {
                            k.name = name;
                        }
                    }
                });
            }
        }
        // The list moved a chat on past the newest message Nook holds of it (or a quiet chat moved after the link began
        // listening): fetch its newest messages so it shows up without waiting for someone else to write.
        let behind = self.with(|i| {
            if i.generation != gen {
                return vec![];
            }
            i.inbox.behind(&i.known, &i.caught_up, i.live_since, Utc::now())
        });
        for chat in behind {
            if self.with(|i| i.generation != gen) || !self.is_connected() {
                return;
            }
            self.with(|i| {
                i.caught_up.insert(chat.jid.clone(), chat.last);
            });
            let _ = self.messages_of(&chat.jid, LINE_FETCH).await;
        }
    }

    fn poll(self: &Arc<Self>) {
        if self.webhook_alive() {
            return;
        }
        let Some((provider, gen, since, me_id)) = self.with(|i| {
            if i.polling || !i.backfilled {
                return None;
            }
            i.polling = true;
            // Een beetje overlap; dubbele berichten vallen weg.
            let since = i.last_poll.unwrap_or_else(Utc::now) - chrono::Duration::seconds(30);
            i.provider.clone().map(|p| (p, i.generation, since, i.me.clone()))
        }) else {
            return;
        };
        let me = self.clone();
        tokio::spawn(async move {
            let started = Utc::now();
            match provider.recent_messages(since, me_id.as_deref()).await {
                Ok(messages) => {
                    if me.with(|i| i.generation == gen) {
                        me.with(|i| i.last_poll = Some(started));
                        me.ingest(messages, true);
                        me.changed();
                    }
                }
                Err(e) => {
                    // The safety net for what the webhook missed (your own message from the phone too): its failing is said.
                    log::warn!("WhatsApp: poll failed: {e:?}");
                }
            }
            me.with(|i| {
                if i.generation == gen {
                    i.polling = false;
                }
            });
        });
    }

    fn ingest(self: &Arc<Self>, messages: Vec<Message>, announce: bool) {
        let filters = self.settings().filters();
        let mut fresh = None;
        let mut chats = vec![];
        let mut files: HashMap<String, Vec<String>> = HashMap::new();
        let mut stopped_typing: Vec<(String, Vec<String>)> = vec![];
        self.with(|i| {
            let now = Utc::now();
            for m in messages {
                let key = jid::normalized(&m.chat);
                let from_me = m.from_me;
                // Their message is here: they stopped typing it.
                if !from_me {
                    let inbox_key = super::Inbox::key_in(&self.account, &key);
                    let person = if jid::is_group(&key) { jid::normalized(&m.sender) } else { key.clone() };
                    if i.typing.stopped(&inbox_key, &person) {
                        stopped_typing.push((inbox_key.clone(), i.typing.names(&inbox_key, now)));
                    }
                }
                let id = m.id.clone();
                let media = m.media.clone();
                let outcome = i.inbox.add(m, &filters, None, false);
                chats.push(key.clone());
                if outcome == Outcome::Notify && !from_me {
                    fresh = Some(key.clone());
                }
                if matches!(outcome, Outcome::Notify | Outcome::Quiet)
                    && Self::fetches_on_arrival(&media)
                    && jid::kind(&key) != ChatKind::Status
                {
                    files.entry(key).or_default().push(id);
                }
            }
        });
        for (inbox_key, names) in stopped_typing {
            self.emit_typing(inbox_key, names);
        }
        for chat in chats {
            self.name_group(&chat);
        }
        if let (true, Some(chat), true) = (announce, fresh, self.settings().notify) {
            let arrived = self.with(|i| {
                i.inbox.get(&chat).map(|c| Arrived {
                    chat: self.chat_key(&c.id),
                    key: i.inbox.key_of(&c.id),
                    name: c.name.clone(),
                    preview: c.messages.last().map(|m| super::label(&m.media).unwrap_or_default() + &m.text).unwrap_or_default(),
                    unread: c.unread,
                })
            });
            let f = self.on_arrived.lock().unwrap_or_else(|e| e.into_inner()).clone();
            if let (Some(a), Some(f)) = (arrived, f) {
                f(a);
            }
        }
        for (chat, ids) in files {
            self.fetch_on_arrival(ids, chat);
        }
    }

    /// Fetches these new messages' files now, so the chat (and its card) shows the photo, sticker or voice note with the
    /// message rather than a placeholder until its bubble asks for it.
    fn fetch_on_arrival(self: &Arc<Self>, ids: Vec<String>, chat: String) {
        let gen = self.with(|i| i.generation);
        let weak = Arc::downgrade(self);
        let Ok(rt) = tokio::runtime::Handle::try_current() else { return };
        rt.spawn(async move {
            for &wait in ARRIVAL_WAITS {
                if wait > 0 {
                    tokio::time::sleep(Duration::from_secs(wait)).await;
                }
                let Some(link) = weak.upgrade() else { return };
                let missing: Vec<String> = link.with(|i| {
                    if i.generation != gen {
                        return vec![];
                    }
                    let missing: Vec<String> = ids.iter().filter(|id| !i.previews.contains_key(*id)).cloned().collect();
                    // A refusal a moment ago does not hold these back: they are new, and the gateway may just have stored them.
                    for id in &missing {
                        i.preview_failed.remove(id);
                    }
                    missing
                });
                if missing.is_empty() {
                    return;
                }
                if link.load_preview_ids(&missing, &chat).await {
                    link.changed();
                }
            }
        });
    }

    /// Groepen komen binnen onder hun id (de webhook van GOWA noemt de naam niet): één keer gevraagd.
    fn name_group(self: &Arc<Self>, chat: &str) {
        let Some((provider, gen)) = self.with(|i| {
            let conversation = i.inbox.get(chat)?;
            if !jid::is_group(chat) || !jid::is_placeholder_name(chat, &conversation.name) || !i.naming.insert(chat.to_string()) {
                return None;
            }
            i.provider.clone().map(|p| (p, i.generation))
        }) else {
            return;
        };
        let me = self.clone();
        let chat = chat.to_string();
        tokio::spawn(async move {
            if let Some(name) = provider.group_name(&chat).await {
                me.with(|i| {
                    if i.generation == gen {
                        i.inbox.rename(&chat, &name);
                    }
                });
            }
        });
    }

    /// De nieuwste berichten van één chat, van de koppeling (of wat Nook bewaarde).
    pub async fn messages_of(&self, chat: &str, limit: usize) -> CResult<Vec<Message>> {
        let (provider, me) = self.with(|i| (i.provider.clone(), i.me.clone()));
        let Some(provider) = provider.filter(|_| self.is_connected()) else { return Err(ConnectorError::new(self.status_line())) };
        let key = jid::normalized(chat);
        if let Ok(fetched) = provider.messages(&key, limit, me.as_deref()).await {
            if !fetched.is_empty() {
                let filters = self.settings().filters();
                self.with(|i| {
                    for m in &fetched {
                        i.inbox.add(m.clone(), &filters, None, true);
                    }
                });
                return Ok(fetched);
            }
        }
        Ok(self.with(|i| i.inbox.get(&key).map(|c| c.messages.clone()).unwrap_or_default()))
    }

    /// A group's members without you, as (JID, name), named as Nook knows them when the gateway gives no name.
    pub async fn group_members(&self, chat: &str) -> Vec<(String, String)> {
        let Some(provider) = self.with(|i| i.provider.clone()).filter(|_| self.is_connected()) else { return vec![] };
        let me = self.with(|i| i.me.clone());
        let mut list = provider.group_members(&jid::normalized(chat)).await;
        list.retain(|(id, _)| !me.as_deref().is_some_and(|m| jid::same_user(id, m)));
        for (id, name) in &mut list {
            if name.is_empty() {
                *name = self.person_name(chat, id);
            }
        }
        list
    }

    /// What WhatsApp's gateway says about a group (description, created by/on, admins, rules) or a person/business
    /// (about, verified business, email, address, category, website, push name, blocked).
    pub async fn chat_profile(&self, chat: &str) -> Option<crate::chats::ChatProfile> {
        let provider = self.with(|i| i.provider.clone()).filter(|_| self.is_connected())?;
        let target = jid::normalized(chat);
        let me = self.with(|i| i.me.clone());
        let resolve = |id: &str, hint: &str| -> Option<String> {
            if me.as_deref().is_some_and(|m| jid::same_user(id, m)) {
                return Some(crate::chats::membership::ME.to_string());
            }
            if !hint.trim().is_empty() {
                return Some(hint.trim().to_string());
            }
            let name = self.person_name(&target, id);
            (!name.trim().is_empty()).then_some(name)
        };
        if jid::is_group(&target) {
            let group = provider.group_profile(&target).await?;
            let admins: Vec<String> = group.admins.iter().filter_map(|(id, name)| resolve(id, name)).collect();
            let profile = crate::chats::ChatProfile {
                about: group.about,
                about_by: group.about_by.as_deref().and_then(|id| resolve(id, "")),
                about_since: group.about_since,
                created: group.created,
                created_by: group.created_by.as_deref().and_then(|id| resolve(id, "")),
                admins: (!admins.is_empty()).then_some(admins),
                admins_only: group.admins_only,
                locked: group.locked,
                ..Default::default()
            };
            return (!profile.is_empty()).then_some(profile);
        }
        let mut profile = provider.person_profile(&target).await.unwrap_or_default();
        if profile.phone.is_none() && jid::kind(&target) == super::ChatKind::Person {
            let number = jid::display_number(&target);
            if number.starts_with('+') {
                profile.phone = Some(number);
            }
        }
        (!profile.is_empty()).then_some(profile)
    }

    /// Sends a file to a chat (`WASend`), after your own click, with its caption, as an answer when `reply_to` names a
    /// message. The chat shows it as yours once the gateway took it.
    pub async fn send_file(&self, chat: &str, file: &super::provider::OutgoingFile<'_>, reply_to: Option<&str>) -> CResult<()> {
        use super::provider::FileKind;
        let provider =
            self.with(|i| i.provider.clone()).filter(|_| self.is_connected()).ok_or_else(|| ConnectorError::new(self.status_line()))?;
        if file.bytes.len() > files::MAX_BYTES {
            return Err(ConnectorError::new("The file is larger than WhatsApp's gateway takes (50 MB)."));
        }
        if !self.with(|i| i.rate.get_or_insert_with(|| RateLimit::new(6, 60)).allow(Utc::now())) {
            return Err(ConnectorError::new("Even rustig: Nook stuurt hoogstens 6 WhatsApp-berichten per minuut."));
        }
        let target = jid::normalized(chat);
        let id = provider.send_file(&target, file, reply_to).await.map_err(|e| ConnectorError::new(wa_text(&e)))?;
        let me = self.with(|i| i.me.clone()).unwrap_or_default();
        let caption = if matches!(file.kind, FileKind::Audio | FileKind::Voice | FileKind::Sticker) { "" } else { file.caption.trim() };
        let mut mine =
            Message::new(&id.unwrap_or_else(|| format!("nook-{}", uuid::Uuid::new_v4())), &target, &me, "", caption, Utc::now(), true);
        mine.media = match file.kind {
            FileKind::Photo => super::Media::Image,
            FileKind::Video | FileKind::Gif => super::Media::Video,
            FileKind::Sticker => super::Media::Sticker,
            FileKind::Audio => super::Media::Audio,
            FileKind::Voice => super::Media::Voice,
            FileKind::File => super::Media::Document { name: Some(file.name.to_string()) },
        };
        mine.reply_to = reply_to.map(str::to_string);
        let filters = self.settings().filters();
        self.with(|i| i.inbox.add(mine, &filters, None, false));
        self.changed();
        Ok(())
    }

    /// One step on one of a chat's messages, after your own click: its words changed, deleted for everyone or for you, or
    /// an emoji on it ("" takes yours off). WhatsApp is told first; the chat shows it once WhatsApp took it.
    pub async fn message_step(&self, chat: &str, message: &str, step: super::provider::MessageStep<'_>) -> CResult<()> {
        use super::provider::MessageStep;
        let provider =
            self.with(|i| i.provider.clone()).filter(|_| self.is_connected()).ok_or_else(|| ConnectorError::new(self.status_line()))?;
        let target = jid::normalized(chat);
        provider.message_step(&target, message, step).await.map_err(|e| ConnectorError::new(wa_text(&e)))?;
        let key = super::Inbox::key_in(&self.account, &target);
        self.env.chats.with(|inbox| match step {
            MessageStep::Edit(text) => inbox.edit_message(&key, message, text),
            MessageStep::Revoke => inbox.withdraw_message(&key, message),
            MessageStep::DeleteForMe => inbox.forget_message(&key, message),
            MessageStep::React(emoji) => inbox.react_mine(&key, message, emoji),
        });
        self.changed();
        Ok(())
    }

    /// Sends a poll after your own click (`ChatPollForm`); it shows in the chat once the gateway took it.
    pub async fn send_poll(&self, chat: &str, draft: &crate::chats::poll::PollDraft) -> CResult<()> {
        let provider =
            self.with(|i| i.provider.clone()).filter(|_| self.is_connected()).ok_or_else(|| ConnectorError::new(self.status_line()))?;
        if !self.with(|i| i.rate.get_or_insert_with(|| RateLimit::new(6, 60)).allow(Utc::now())) {
            return Err(ConnectorError::new("Even rustig: Nook stuurt hoogstens 6 WhatsApp-berichten per minuut."));
        }
        let (question, options) = (draft.clean_question(), draft.clean_options());
        let target = jid::normalized(chat);
        let id = provider.send_poll(&target, &question, &options, draft.multiple).await.map_err(|e| ConnectorError::new(wa_text(&e)))?;
        let me = self.with(|i| i.me.clone()).unwrap_or_default();
        let mut mine =
            Message::new(&id.unwrap_or_else(|| format!("nook-{}", uuid::Uuid::new_v4())), &target, &me, "", "", Utc::now(), true);
        mine.poll = Some(crate::chats::poll::ChatPoll::new(&question, &options, draft.multiple));
        let filters = self.settings().filters();
        self.with(|i| i.inbox.add(mine, &filters, None, false));
        self.changed();
        Ok(())
    }

    /// Whether this account's gateway can vote on a poll for you.
    pub fn can_vote(&self) -> bool {
        self.is_connected() && self.with(|i| i.provider.as_ref().is_some_and(|p| p.can_vote()))
    }

    /// Your vote on a poll, after your click; the counts move at once.
    pub async fn vote(&self, chat: &str, poll: &str, choice: &[String]) -> CResult<()> {
        let provider =
            self.with(|i| i.provider.clone()).filter(|_| self.is_connected()).ok_or_else(|| ConnectorError::new(self.status_line()))?;
        let target = jid::normalized(chat);
        provider.vote(&target, poll, choice).await.map_err(|e| ConnectorError::new(wa_text(&e)))?;
        let key = super::Inbox::key_in(&self.account, &target);
        self.env.chats.with(|inbox| inbox.vote_mine(&key, poll, choice));
        self.changed();
        Ok(())
    }

    /// Markeert de chat hier en op WhatsApp als gelezen (tot het nieuwste ontvangen bericht).
    pub fn mark_read(&self, chat: &str) {
        let key = jid::normalized(chat);
        let mark = self.settings().mark_read_on_reply;
        let Some((provider, last)) = self.with(|i| {
            let conversation = i.inbox.get(&key)?;
            let had = conversation.unread > 0;
            let last = conversation.messages.iter().rev().find(|m| !m.from_me).map(|m| m.id.clone());
            i.inbox.mark_read(&key);
            (had && mark).then(|| i.provider.clone()).flatten().map(|p| (p, last))
        }) else {
            return;
        };
        tokio::spawn(async move {
            let _ = provider.mark_read(&key, last.as_deref()).await;
        });
    }

    /// Unread again by hand (the companion's "Mark as unread"): in Nook only, WhatsApp is not told.
    pub fn mark_unread(&self, chat: &str) {
        let key = jid::normalized(chat);
        if self.with(|i| i.inbox.mark_unread(&key)) {
            self.changed();
        }
    }

    /// What `f` makes of a chat's picture when Nook already fetched it; never asks the gateway, so a list can say which
    /// chats have one every time it is drawn.
    pub fn with_avatar<T>(&self, chat: &str, f: impl FnOnce(&[u8]) -> T) -> Option<T> {
        self.with(|i| i.avatars.get(&jid::normalized(chat)).map(|bytes| f(bytes)))
    }

    /// Wie een naam, nummer of chat-id bedoelt: een chat op de telefoon of een die jou schreef. Nooit een nieuw
    /// nummer: Nook is geen massaverzender en een verkeerde gok mag nooit bij een vreemde aankomen.
    pub fn resolve(&self, recipient: &str) -> Option<(String, String)> {
        let wanted = recipient.trim();
        if wanted.is_empty() {
            return None;
        }
        let chats = self.with(|i| {
            let mut chats: Vec<(String, String)> = i.inbox.sorted().iter().map(|c| (c.id.clone(), c.name.clone())).collect();
            for k in &i.known {
                if !chats.iter().any(|(j, _)| *j == k.jid) {
                    chats.push((k.jid.clone(), if k.name.is_empty() { jid::display_number(&k.jid) } else { k.name.clone() }));
                }
            }
            chats
        });
        match_recipient(wanted, &chats)
    }

    fn chat_names(&self, limit: usize) -> Vec<String> {
        self.with(|i| {
            let mut names: Vec<String> = vec![];
            for n in i.inbox.sorted().iter().map(|c| c.name.clone()).chain(i.known.iter().take(12).map(|k| k.name.clone())) {
                if !n.is_empty() && !names.contains(&n) {
                    names.push(n);
                }
            }
            names.truncate(limit);
            names
        })
    }

    /// Stuurt tekst naar een chat. Fouten zijn een zin waar de gebruiker iets mee kan.
    pub async fn send(&self, text: &str, recipient: &str) -> CResult<String> {
        self.send_reply(text, recipient, None).await
    }

    /// Sends text to a chat, as an answer to one of its messages when `reply_to` names one (it shows quoted above it).
    pub async fn send_reply(&self, text: &str, recipient: &str, reply_to: Option<&str>) -> CResult<String> {
        let provider =
            self.with(|i| i.provider.clone()).filter(|_| self.is_connected()).ok_or_else(|| ConnectorError::new(self.status_line()))?;
        let body = text.trim();
        if body.is_empty() {
            return Err(ConnectorError::new("Het bericht is leeg."));
        }
        if body.chars().count() > MAX_LENGTH {
            return Err(ConnectorError::new("Het bericht is te lang voor WhatsApp (maximaal 4096 tekens)."));
        }
        let Some((target, name)) = self.resolve(recipient) else {
            return Err(ConnectorError::new(format!(
                "Ik vind geen WhatsApp-chat met {recipient}. Chats op je telefoon: {}.",
                self.chat_names(12).join(", ")
            )));
        };
        if !self.with(|i| i.rate.get_or_insert_with(|| RateLimit::new(6, 60)).allow(Utc::now())) {
            return Err(ConnectorError::new("Even rustig: Nook stuurt hoogstens 6 WhatsApp-berichten per minuut."));
        }
        let gen = self.with(|i| i.generation);
        // "@Name" of a group member goes as WhatsApp's own tag: "@<number>" in the text, their JID in `mentions`.
        let (sent, mentions) = if jid::is_group(&target) && body.contains('@') {
            tag_members(body, &self.group_members(&target).await)
        } else {
            (body.to_string(), vec![])
        };
        let id = provider.send_message(&sent, &target, reply_to, &mentions).await.map_err(|e| ConnectorError::new(wa_text(&e)))?;
        if self.with(|i| i.generation) != gen {
            return Ok(name);
        }
        let filters = self.settings().filters();
        let me = self.with(|i| i.me.clone()).unwrap_or_default();
        let mut mine =
            Message::new(&id.unwrap_or_else(|| format!("nook-{}", uuid::Uuid::new_v4())), &target, &me, "", body, Utc::now(), true);
        mine.chat_name = Some(name.clone());
        self.with(|i| i.inbox.add(mine, &filters, Some(&name), false));
        // Antwoorden leest het gesprek.
        if self.settings().mark_read_on_reply {
            let last = self.with(|i| i.inbox.get(&target).and_then(|c| c.messages.iter().rev().find(|m| !m.from_me).map(|m| m.id.clone())));
            let _ = provider.mark_read(&target, last.as_deref()).await;
        }
        self.changed();
        Ok(name)
    }

    /// One conversation as the card shows it (also a quiet or hidden one: the card asked for it by id).
    pub fn conversation(&self, chat: &str) -> Option<Conversation> {
        self.with(|i| i.inbox.get(chat)).map(|c| self.keyed(c))
    }

    /// How many more messages each scroll back asks the gateway for (`ChatInbox::KEEP` is one page).
    const HISTORY_STEP: usize = 50;
    /// The most messages of one chat Nook asks for.
    const HISTORY_MAX: usize = 1000;

    /// One more page of older messages for a chat (`ChatHistoryBridge`): the gateway hands out the newest `limit`
    /// messages, so each call asks for a page more than the last. True while it brought something new, false once the
    /// chat has nothing older (or the gateway stopped giving more).
    pub async fn load_history(&self, chat: &str) -> bool {
        let key = jid::normalized(chat);
        if !self.is_connected() {
            return false;
        }
        let pages = self.with(|i| {
            let pages = i.history_pages.entry(key.clone()).or_insert(0);
            *pages += 1;
            *pages
        });
        let limit = KEEP + pages * Self::HISTORY_STEP;
        if limit > Self::HISTORY_MAX {
            return false;
        }
        let count = |me: &Self| me.with(|i| i.inbox.get(&key).map(|c| c.messages.len()).unwrap_or(0));
        let before = count(self);
        let _ = self.messages_of(&key, limit).await;
        count(self) != before
    }

    /// A file already fetched for the card.
    pub fn preview(&self, id: &str) -> Option<PathBuf> {
        self.with(|i| i.previews.get(id).cloned()).filter(|p| p.is_file())
    }

    /// The message ids of a chat's newest photos, videos and documents (a fixed few, so a redraw never reaches
    /// further back).
    pub fn preview_ids(&self, chat: &str) -> Vec<String> {
        self.with(|i| {
            let Some(c) = i.inbox.get(&jid::normalized(chat)) else { return vec![] };
            let all: Vec<String> = c.messages.iter().filter(|m| m.media.is_previewed()).map(|m| m.id.clone()).collect();
            all[all.len().saturating_sub(PREVIEW_COUNT)..].to_vec()
        })
    }

    /// Fetches the card's newest files that are not here yet. One that failed is tried again after [`PREVIEW_RETRY`].
    /// True when at least one came in while the link stayed the same.
    pub async fn load_previews(&self, chat: &str) -> bool {
        let ids = self.preview_ids(chat);
        self.load_preview_ids(&ids, chat).await
    }

    /// Fetches the requested message files for `chat` that are not here yet, skipping ones already fetched, in flight,
    /// or recently failed (within [`PREVIEW_RETRY`]). True when at least one file loaded under the current generation.
    pub async fn load_preview_ids(&self, ids: &[String], chat: &str) -> bool {
        let gen = self.with(|i| i.generation);
        let mut loaded = false;
        for id in ids {
            let wanted = self.with(|i| {
                let failed_recently = i.preview_failed.get(id).is_some_and(|t| t.elapsed() < PREVIEW_RETRY);
                let wanted = !i.previews.contains_key(id) && !i.previews_loading.contains(id) && !failed_recently;
                if wanted {
                    i.previews_loading.insert(id.clone());
                }
                wanted
            });
            if !wanted {
                continue;
            }
            let fetched = self.fetch_file(id, chat).await;
            let current = self.with(|i| {
                i.previews_loading.remove(id);
                i.generation == gen
            });
            if !current {
                if let Ok(path) = fetched {
                    remove_saved(&path);
                }
                return false;
            }
            match fetched {
                Ok(path) => {
                    self.keep_preview(id, path);
                    loaded = true;
                }
                Err(_) => self.with(|i| {
                    i.preview_failed.insert(id.clone(), Instant::now());
                }),
            }
        }
        loaded
    }

    fn keep_preview(&self, id: &str, path: PathBuf) {
        let (dropped, snapshot) = self.with(|i| {
            i.preview_failed.remove(id);
            if i.previews.insert(id.to_string(), path).is_none() {
                i.preview_order.push_back(id.to_string());
            }
            let mut dropped = vec![];
            while i.preview_order.len() > PREVIEW_LIMIT {
                if let Some(old) = i.preview_order.pop_front().and_then(|old| i.previews.remove(&old)) {
                    dropped.push(old);
                }
            }
            let snapshot: Vec<(String, PathBuf)> =
                i.preview_order.iter().filter_map(|key| i.previews.get(key).map(|p| (key.clone(), p.clone()))).collect();
            (dropped, snapshot)
        });
        for path in dropped {
            remove_saved(&path);
        }
        self.save_preview_index(&snapshot);
    }

    /// Loads previously fetched media paths from `index.json` inside [`Self::files_dir`] so a restart does not
    /// re-download photos, videos, documents or voice notes that are already on disk.
    fn restore_preview_index(&self) {
        let root = self.files_dir();
        let index_path = root.join("index.json");
        let Ok(raw) = std::fs::read(&index_path) else { return };
        let Ok(entries) = serde_json::from_slice::<Vec<(String, String)>>(&raw) else { return };
        let Ok(canon_root) = root.canonicalize() else { return };
        let mut restored: Vec<(String, PathBuf)> = Vec::new();
        for (id, rel) in entries {
            if id.is_empty() || rel.is_empty() {
                continue;
            }
            let candidate = root.join(&rel);
            let Ok(canon) = candidate.canonicalize() else { continue };
            if canon.starts_with(&canon_root) && canon.is_file() {
                restored.push((id, canon));
            }
        }
        if restored.len() > PREVIEW_LIMIT {
            restored = restored.split_off(restored.len() - PREVIEW_LIMIT);
        }
        self.with(|i| {
            for (id, path) in restored {
                if i.previews.insert(id.clone(), path).is_none() {
                    i.preview_order.push_back(id);
                }
            }
        });
    }

    fn save_preview_index(&self, entries: &[(String, PathBuf)]) {
        let root = self.files_dir();
        let canon_root = root.canonicalize().unwrap_or_else(|_| root.clone());
        let relative: Vec<(String, String)> = entries
            .iter()
            .filter_map(|(id, path)| {
                let rel = path.strip_prefix(&root).or_else(|_| path.strip_prefix(&canon_root)).ok()?;
                Some((id.clone(), rel.to_string_lossy().into_owned()))
            })
            .collect();
        if let Ok(bytes) = serde_json::to_vec(&relative) {
            let _ = crate::paths::write_atomic(&root.join("index.json"), &bytes);
        }
    }

    /// A message's file on this computer, fetched from the gateway only when the card shows it or the user opens it.
    pub async fn download(&self, id: &str, chat: &str) -> CResult<PathBuf> {
        if let Some(saved) = self.preview(id) {
            return Ok(saved);
        }
        let gen = self.with(|i| i.generation);
        let path = self.fetch_file(id, chat).await?;
        if self.with(|i| i.generation) != gen {
            remove_saved(&path);
            return Err(ConnectorError::new(self.status_line()));
        }
        self.keep_preview(id, path.clone());
        log::info!("WhatsApp: opened a file");
        Ok(path)
    }

    /// Fetches one message's file and saves it under its own folder in [`Self::files_dir`].
    async fn fetch_file(&self, id: &str, chat: &str) -> CResult<PathBuf> {
        let provider =
            self.with(|i| i.provider.clone()).filter(|_| self.is_connected()).ok_or_else(|| ConnectorError::new(self.status_line()))?;
        let key = jid::normalized(chat);
        let media = self
            .with(|i| i.inbox.get(&key)?.messages.iter().find(|m| m.id == id).map(|m| m.media.clone()))
            .filter(|m| m.is_openable())
            .ok_or_else(|| ConnectorError::new("Dit bericht is niet meer in Nook; open het op je telefoon."))?;
        let file = provider.media(&key, id).await.map_err(|e| match e {
            WaError::Refused(why) if why == "too large" => ConnectorError::new("Dit bestand is groter dan 50 MB; open het op je telefoon."),
            WaError::Refused(_) => ConnectorError::new(FETCH_FAILED),
            other => ConnectorError::new(wa_text(&other)),
        })?;
        if file.data.is_empty() {
            return Err(ConnectorError::new(FETCH_FAILED));
        }
        let mut name = files::file_name(&media, file.name.as_deref(), file.mime.as_deref());
        if files::extension(&name).is_none() {
            if let Some(ext) = files::sniff_extension(&file.data) {
                name = format!("{name}.{ext}");
            }
        }
        let root = self.files_dir();
        let folder = root.join(uuid::Uuid::new_v4().to_string());
        std::fs::create_dir_all(&folder).map_err(|e| ConnectorError::new(e.to_string()))?;
        crate::paths::restrict(&root, 0o700);
        let path = folder.join(name);
        std::fs::write(&path, &file.data).map_err(|e| ConnectorError::new(e.to_string()))?;
        Ok(path)
    }

    /// The pictures of these chats that the phone has, by chat: the gateway says where each one is on WhatsApp's own
    /// picture server and only that server is asked for it. A chat without one is asked again after six hours.
    pub async fn avatars(&self, chats: &[String]) -> HashMap<String, Vec<u8>> {
        let Some((provider, gen)) = self.with(|i| i.provider.clone().map(|p| (p, i.generation))).filter(|_| self.is_connected()) else {
            return HashMap::new();
        };
        let mut out = HashMap::new();
        for chat in chats.iter().map(|c| jid::normalized(c)).take(AVATAR_BATCH) {
            if jid::is_status(&chat) {
                continue;
            }
            let (have, asked) = self.with(|i| (i.avatars.get(&chat).cloned(), i.avatar_asked.get(&chat).copied()));
            if let Some(bytes) = have {
                out.insert(chat, bytes);
                continue;
            }
            if asked.is_some_and(|t| t.elapsed() < AVATAR_RETRY) {
                continue;
            }
            let bytes = match provider.avatar(&chat).await {
                Some(url) => super::provider::avatar::fetch(&url).await,
                None => None,
            };
            if self.with(|i| i.generation) != gen {
                return out;
            }
            self.with(|i| {
                i.avatar_asked.insert(chat.clone(), Instant::now());
                if let Some(b) = &bytes {
                    i.avatars.insert(chat.clone(), b.clone());
                }
            });
            if let Some(b) = bytes {
                out.insert(chat, b);
            }
        }
        out
    }

    /// Whether `path` is a file Nook itself fetched into its own folder (and nothing outside it, through a link or
    /// `..`): the only kind it hands to another app.
    pub fn owns_file(&self, path: &Path) -> bool {
        let (Ok(root), Ok(file)) = (self.files_dir().canonicalize(), path.canonicalize()) else { return false };
        file.starts_with(&root) && file != root && file.is_file()
    }

    /// Keeps the chat but stops it from reaching you (the card's Dempen).
    pub fn mute(self: &Arc<Self>, chat: &str) {
        self.set_mode(chat, ChatMode::Muted);
    }

    pub fn set_mode(self: &Arc<Self>, chat: &str, mode: ChatMode) {
        self.env.store.update(|c| c.whatsapp.set_mode(chat, mode));
        self.changed();
    }

    /// A hidden chat comes back (one at a time).
    pub fn unhide(self: &Arc<Self>, chat: &str) {
        let key = jid::normalized(chat);
        self.env.store.update(|c| {
            c.whatsapp.ignored.remove(&key);
        });
        self.changed();
    }

    /// Every chat Settings › WhatsApp can name: the ones with messages, then the gateway's list, newest first; hidden
    /// chats last.
    pub fn chats_for_settings(&self) -> Vec<SettingsChat> {
        let settings = self.settings();
        let filters = settings.filters();
        let mut seen = HashSet::new();
        let mut out = vec![];
        self.with(|i| {
            for c in i.inbox.sorted() {
                if seen.insert(c.id.clone()) {
                    out.push((c.id.clone(), c.name.clone()));
                }
            }
            for k in &i.known {
                if seen.insert(k.jid.clone()) {
                    out.push((
                        k.jid.clone(),
                        if jid::is_placeholder_name(&k.jid, &k.name) { jid::fallback_name(&k.jid) } else { k.name.clone() },
                    ));
                }
            }
        });
        for hidden in &settings.ignored {
            if seen.insert(hidden.clone()) {
                out.push((hidden.clone(), jid::fallback_name(hidden)));
            }
        }
        out.into_iter()
            .map(|(jid, name)| SettingsChat {
                kind: jid::kind(&jid),
                mode: filters.mode(&jid),
                hidden: settings.ignored.contains(&jid),
                jid,
                name,
            })
            .collect()
    }

    pub fn ignore(self: &Arc<Self>, chat: &str) {
        let key = jid::normalized(chat);
        self.env.store.update(|c| {
            c.whatsapp.ignored.insert(key.clone());
        });
        self.with(|i| i.inbox.remove(&key));
        self.changed();
    }

    /// Eén controle vanuit "Test" in de instellingen.
    pub async fn test_connection(&self) -> String {
        let provider = match self.with(|i| i.provider.clone()) {
            Some(p) => p,
            None => match self.make_provider() {
                Some(p) => Arc::new(p),
                None => return "Het adres van de WhatsApp-koppeling klopt niet. Kijk bij Geavanceerd.".into(),
            },
        };
        let mut attempt = 0;
        loop {
            match provider.status().await {
                Ok(status) => {
                    return status_text(
                        &match status.link {
                            LinkState::Connected => Link::Connected,
                            LinkState::NeedsQr => Link::NeedsQr,
                            LinkState::Connecting => Link::Connecting,
                        },
                        status.me.as_deref(),
                    )
                }
                // GOWA net gestart door Nook: een paar seconden om op te komen.
                Err(WaError::Unreachable) if self.gowa_running() && attempt < 8 => {
                    attempt += 1;
                    tokio::time::sleep(Duration::from_secs(1)).await;
                }
                Err(e) => return wa_text(&e),
            }
        }
    }

    // GOWA starten

    /// Brengt GOWA in lijn met de instellingen: gestart als "GOWA automatisch starten" aan staat (en de koppeling GOWA
    /// op deze computer is), alleen herstart als binary, adres of wachtwoord veranderde, gestopt als het uit staat.
    pub fn sync_gowa(&self) -> bool {
        // One GOWA serves every account; the first account's link runs it.
        if !self.account.is_empty() {
            return false;
        }
        let s = self.settings();
        if !self.desktop || !s.auto_start || s.gateway != super::GatewayKind::Gowa {
            self.stop_gowa();
            return false;
        }
        let path = expand_home(&s.gowa_path);
        let Ok(url) = url::Url::parse(&s.address()) else {
            self.stop_gowa();
            return false;
        };
        // Alleen op deze computer: een adres elders is de koppeling van een ander.
        if path.is_empty()
            || !std::path::Path::new(&path).is_file()
            || !["127.0.0.1", "localhost", "[::1]"].contains(&url.host_str().unwrap_or(""))
        {
            self.stop_gowa();
            return false;
        }
        let credential = self.env.secret(CREDENTIAL_ACCOUNT).unwrap_or_default();
        let signature = format!("{path}\u{1f}{url}\u{1f}{credential}");
        let running = self.gowa_running();
        {
            let g = self.gowa.lock().unwrap_or_else(|e| e.into_inner());
            if running && g.signature.as_deref() == Some(signature.as_str()) {
                return true;
            }
            if !running
                && g.signature.as_deref() == Some(signature.as_str())
                && g.last_start.map(|t| t.elapsed().as_secs() < 60).unwrap_or(false)
            {
                return true;
            }
        }
        self.stop_gowa();
        let dir = crate::paths::support_directory().join("GOWA");
        let _ = std::fs::create_dir_all(&dir);
        let mut cmd = std::process::Command::new(&path);
        cmd.args(super::provider::gowa::launch_arguments(&url)).current_dir(&dir);
        // Het wachtwoord gaat via de omgeving, niet via de opdrachtregel (die ziet iedereen).
        if credential.contains(':') {
            cmd.env("APP_BASIC_AUTH", &credential);
        }
        cmd.env("APP_UI_ENABLED", "false")
            .stdin(std::process::Stdio::null())
            .stdout(std::process::Stdio::null())
            .stderr(std::process::Stdio::null());
        #[cfg(target_os = "windows")]
        {
            use std::os::windows::process::CommandExt;
            cmd.creation_flags(0x0800_0000);
        }
        match cmd.spawn() {
            Ok(child) => {
                let mut g = self.gowa.lock().unwrap_or_else(|e| e.into_inner());
                g.child = Some(child);
                g.signature = Some(signature);
                g.last_start = Some(std::time::Instant::now());
                true
            }
            Err(e) => {
                log::info!("WhatsApp: GOWA kon niet starten: {e}");
                false
            }
        }
    }

    /// Stopt GOWA als Nook hem startte (bij afsluiten, of voor een herstart zodat er nooit twee dezelfde database delen).
    pub fn stop_gowa(&self) {
        let mut g = self.gowa.lock().unwrap_or_else(|e| e.into_inner());
        g.signature = None;
        if let Some(mut child) = g.child.take() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    fn live_tools(self: &Arc<Self>) -> Vec<LoopTool> {
        let (a, b, c, d) = (self.clone(), self.clone(), self.clone(), self.clone());
        vec![
            LoopTool::read(
                "whatsapp_live",
                "WhatsApp through the user's linked phone (live, includes what arrived a minute ago). Without chat: the recent conversations with unread counts and the newest message. With chat (a name, number or chat id): the newest messages of that chat.",
                json!({"type": "object", "properties": {
                    "chat": {"type": "string", "description": "Name, phone number or chat id. Leave empty for the overview."},
                    "limit": {"type": "integer", "description": "How many messages of the chat (default 20, at most 50)."}
                }}),
                move |input| {
                    let link = a.clone();
                    async move { link.live(&input).await.map_err(Into::into) }
                },
            ),
            LoopTool::read(
                "read_whatsapp",
                "Reads one WhatsApp chat from the linked phone: its newest messages in time order. Give the chat id from search_whatsapp or whatsapp_live, or a name.",
                json!({"type": "object", "properties": {
                    "chat": {"type": "string", "description": "The chat id from search_whatsapp, or a name."},
                    "limit": {"type": "integer", "description": "How many messages (default 20, at most 50)."}
                }, "required": ["chat"]}),
                move |input| {
                    let link = b.clone();
                    async move { link.live(&input).await.map_err(Into::into) }
                },
            ),
            LoopTool::read(
                "search_whatsapp",
                "Searches the WhatsApp chats of the linked phone (the last hours kept by Nook, plus chats whose name matches) by keywords in the text and by chat or contact name. Returns matching chats with their matching messages and a chat id; read a whole chat with read_whatsapp.",
                json!({"type": "object", "properties": {"query": {"type": "string", "description": "One or more keywords or a name, separated by spaces."}}, "required": ["query"]}),
                move |input| {
                    let link = c.clone();
                    async move { link.search(crate::connectors::text(&input, "query")).await.map_err(Into::into) }
                },
            ),
            LoopTool::read(
                "whatsapp_open_chats",
                "Lists the WhatsApp chats that are still open on the linked phone: unread ones, and one-on-one chats where the other person wrote last (waiting for the user's reply), with the newest message and a chat id.",
                json!({"type": "object", "properties": {}}),
                move |_| {
                    let link = d.clone();
                    async move { Ok(link.open_chats()) }
                },
            ),
            LoopTool::action(
                "whatsapp_send",
                "Sends a WhatsApp message from the user's own account to an existing chat (a contact or group on their phone), through the linked phone. Use when the user asks to app, WhatsApp or message someone on WhatsApp. Write the message as the user would, in their language and tone, without a signature. The user sees the exact text and recipient and approves before anything is sent.",
                json!({"type": "object", "properties": {
                    "to": {"type": "string", "description": "The chat: a contact or group name as on the phone, a phone number, or a chat id from whatsapp_live."},
                    "message": {"type": "string", "description": "The full text to send."}
                }, "required": ["to", "message"]}),
            ),
        ]
    }

    async fn live(&self, input: &Value) -> CResult<String> {
        let chat = crate::connectors::text(input, "chat").trim().to_string();
        if chat.is_empty() {
            let filters = self.settings().filters();
            return Ok(self.with(|i| {
                let list = i.inbox.visible(&filters);
                if list.is_empty() {
                    let names: Vec<String> = i.known.iter().take(15).map(|k| k.name.clone()).filter(|n| !n.is_empty()).collect();
                    if names.is_empty() {
                        "No recent WhatsApp messages in the last 12 hours.".to_string()
                    } else {
                        format!("No new WhatsApp messages in the last 12 hours. Recent chats: {}.", names.join(", "))
                    }
                } else {
                    format!("Recent WhatsApp conversations (newest first):\n{}", overview(&list, 12))
                }
            }));
        }
        let Some((target, name)) = self.resolve(&chat) else {
            return Err(ConnectorError::new(format!(
                "Ik vind geen WhatsApp-chat met {chat}. Chats op je telefoon: {}.",
                self.chat_names(12).join(", ")
            )));
        };
        let limit = crate::connectors::int(&input["limit"]).unwrap_or(20).clamp(1, 50) as usize;
        let messages = self.messages_of(&target, limit).await?;
        if messages.is_empty() {
            return Ok(format!("No messages found in the WhatsApp chat with {name}."));
        }
        Ok(format!("WhatsApp chat with {name} (chat id {target}):\n{}", super::lines_with_trust(&messages, &name)))
    }

    async fn search(&self, query: &str) -> CResult<String> {
        let words: Vec<String> = query.split_whitespace().map(|w| w.to_lowercase()).filter(|w| w.chars().count() >= 2).collect();
        if words.is_empty() {
            return Err(ConnectorError::new("Zoekterm ontbreekt."));
        }
        let hit = |text: &str| {
            let lower = text.to_lowercase();
            words.iter().any(|w| lower.contains(w))
        };
        let (mut found, extra): (Vec<Found>, Vec<ChatInfo>) = self.with(|i| {
            let found = i
                .inbox
                .sorted()
                .iter()
                .filter_map(|c| {
                    let matching: Vec<Message> = c.messages.iter().filter(|m| hit(&m.text)).cloned().collect();
                    if !matching.is_empty() || hit(&c.name) {
                        Some((
                            c.id.clone(),
                            c.name.clone(),
                            if matching.is_empty() { c.messages.iter().rev().take(5).cloned().collect() } else { matching },
                        ))
                    } else {
                        None
                    }
                })
                .collect();
            let extra = i.known.iter().filter(|k| hit(&k.name) && !i.inbox.contains(&k.jid)).take(3).cloned().collect();
            (found, extra)
        });
        for chat in extra {
            if let Ok(messages) = self.messages_of(&chat.jid, 10).await {
                found.push((chat.jid.clone(), chat.name.clone(), messages));
            }
        }
        if found.is_empty() {
            return Ok(format!(
                "Geen WhatsApp-berichten gevonden voor \"{query}\" (Nook kent alleen de laatste uren en de chats op je telefoon)."
            ));
        }
        let mut out = vec![format!("WhatsApp chats matching \"{query}\":")];
        for (id, name, messages) in found.iter().take(8) {
            out.push(format!("\n{name} (chat id {id}):"));
            out.push(super::lines_with_trust(&messages.iter().rev().take(8).cloned().collect::<Vec<_>>(), name));
        }
        Ok(out.join("\n"))
    }

    fn open_chats(&self) -> String {
        let filters = self.settings().filters();
        self.with(|i| {
            let list: Vec<_> = i
                .inbox
                .visible(&filters)
                .into_iter()
                .filter(|c| c.unread > 0 || (!c.is_group && c.messages.last().map(|m| !m.from_me).unwrap_or(false)))
                .collect();
            if list.is_empty() {
                return "No open WhatsApp chats: nothing unread and nobody waiting for a reply.".into();
            }
            let lines: Vec<String> = list
                .iter()
                .map(|c| {
                    let state = if c.unread > 0 { format!("{} unread", c.unread) } else { "waiting for your reply".into() };
                    let last = c.messages.last().map(|m| m.text.chars().take(120).collect::<String>()).unwrap_or_default();
                    format!("- {} ({state}, chat id {}): {last}", c.name, c.id)
                })
                .collect();
            format!("Open WhatsApp chats:\n{}", lines.join("\n"))
        })
    }
}

fn status_text(link: &Link, me: Option<&str>) -> String {
    match link {
        Link::Off => "Uit".into(),
        Link::Connecting => "Verbinden met de koppeling…".into(),
        Link::NeedsQr => "Nog niet gekoppeld: scan de QR-code met WhatsApp op je telefoon.".into(),
        Link::Connected => format!("Gekoppeld {}", me.map(jid::display_number).unwrap_or_default()).trim().to_string(),
        Link::Unreachable => "De WhatsApp-koppeling op deze computer antwoordt niet. Draait hij?".into(),
        Link::Unauthorized => "De koppeling weigert het wachtwoord of de sleutel. Kijk bij Geavanceerd.".into(),
        Link::Failed(why) => why.clone(),
    }
}

fn wa_text(error: &WaError) -> String {
    match error {
        WaError::Unreachable => status_text(&Link::Unreachable, None),
        WaError::Unauthorized => status_text(&Link::Unauthorized, None),
        WaError::NotLoggedIn => status_text(&Link::NeedsQr, None),
        WaError::Refused(why) => why.clone(),
    }
}

const FETCH_FAILED: &str =
    "De WhatsApp-koppeling kon dit bestand niet ophalen. Het is misschien te oud of nog niet gedownload op je telefoon.";

/// Removes a fetched file together with the folder of its own it was saved in.
fn remove_saved(path: &Path) {
    match path.parent() {
        Some(folder) => {
            let _ = std::fs::remove_dir_all(folder);
        }
        None => {
            let _ = std::fs::remove_file(path);
        }
    }
}

fn expand_home(path: &str) -> String {
    let p = path.trim();
    match (p.strip_prefix("~/"), dirs::home_dir()) {
        (Some(rest), Some(home)) => home.join(rest).display().to_string(),
        _ => p.to_string(),
    }
}

#[async_trait]
impl Connector for WhatsAppLink {
    fn id(&self) -> String {
        "whatsapp".into()
    }

    fn title(&self) -> String {
        "WhatsApp".into()
    }

    fn configured(&self) -> bool {
        self.settings().enabled
    }

    fn active(&self) -> bool {
        self.is_connected() && self.env.store.is_on("whatsapp")
    }

    fn status(&self) -> ConnectorStatus {
        let line = self.status_line();
        match self.link() {
            Link::Off => ConnectorStatus::default(),
            Link::Connected => {
                let filters = self.settings().filters();
                let (unread, items) = self.with(|i| {
                    let list = i.inbox.visible(&filters);
                    let items = list
                        .iter()
                        .take(5)
                        .map(|c| {
                            ConnectorItem::new(
                                &c.id,
                                &c.name,
                                c.messages.last().map(|m| m.text.clone()).unwrap_or_default(),
                                if c.unread > 0 { Tone::Attention } else { Tone::Neutral },
                                None,
                            )
                        })
                        .collect();
                    (i.inbox.visible_unread(&filters), items)
                });
                let detail = if unread > 0 { format!("{unread} ongelezen") } else { "Alles gelezen".into() };
                ConnectorStatus::ok(line, detail, items, unread > 0)
            }
            Link::Connecting | Link::NeedsQr => ConnectorStatus { state: ConnectorState::Loading, headline: line, ..Default::default() },
            Link::Unauthorized => ConnectorStatus::failed(&ConnectorError::kind(line, ErrorKind::Auth)),
            Link::Unreachable => ConnectorStatus::failed(&ConnectorError::kind(line, ErrorKind::Network)),
            Link::Failed(_) => ConnectorStatus::failed(&ConnectorError::new(line)),
        }
    }

    fn refresh_interval(&self) -> u64 {
        3600
    }

    async fn refresh(&self) {}

    fn context_lines(&self) -> Vec<String> {
        if !self.is_connected() {
            return vec![];
        }
        let mut lines = vec!["WhatsApp is linked live (the user's phone through a local gateway): read chats with whatsapp_live, send with whatsapp_send (the user approves first).".to_string()];
        let filters = self.settings().filters();
        let unread = self.with(|i| {
            let list: Vec<_> = i.inbox.visible(&filters).into_iter().filter(|c| c.unread > 0).collect();
            (!list.is_empty()).then(|| overview(&list, 6))
        });
        if let Some(text) = unread {
            lines.push(format!("Unread WhatsApp chats:\n{text}"));
        }
        lines
    }

    fn tools(self: Arc<Self>, _scope: &Scope) -> Vec<LoopTool> {
        if !self.is_connected() {
            return vec![];
        }
        self.live_tools()
    }

    fn summarize(&self, tool: &str, input: &Value) -> Option<String> {
        (tool == "whatsapp_send")
            .then(|| format!("WhatsApp → {}: {}", crate::connectors::text(input, "to").trim(), crate::connectors::text(input, "message")))
    }

    async fn execute(&self, tool: &str, input: &Value) -> Option<CResult<String>> {
        if tool != "whatsapp_send" {
            return None;
        }
        let to = crate::connectors::text(input, "to").to_string();
        let message = crate::connectors::text(input, "message").to_string();
        Some(self.send(&message, &to).await.map(|name| format!("WhatsApp-bericht verstuurd naar {name}.")))
    }
}

/// The text with each "@Name" of a group member (the longest name first) as "@<number>", which WhatsApp tags, and the
/// JIDs it tags.
pub fn tag_members(text: &str, members: &[(String, String)]) -> (String, Vec<String>) {
    let mut people: Vec<&(String, String)> = members.iter().filter(|(_, n)| !n.is_empty()).collect();
    people.sort_by_key(|(_, n)| std::cmp::Reverse(n.len()));
    let mut out = String::with_capacity(text.len());
    let mut tagged: Vec<String> = vec![];
    let mut rest = text;
    while let Some(at) = rest.find('@') {
        out.push_str(&rest[..at]);
        let after = &rest[at + 1..];
        match people.iter().find(|(_, name)| after.starts_with(name.as_str())) {
            Some((id, name)) => {
                let number = id.split('@').next().unwrap_or(id).split(':').next().unwrap_or(id);
                out.push('@');
                out.push_str(number);
                if !tagged.contains(id) {
                    tagged.push(id.clone());
                }
                rest = &after[name.len()..];
            }
            None => {
                out.push('@');
                rest = after;
            }
        }
    }
    out.push_str(rest);
    (out, tagged)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::connectors::testserver::TestServer;
    use crate::connectors::ConnectorStore;
    use crate::secrets::MemorySecrets;

    #[tokio::test]
    async fn links_to_a_gateway_reads_and_sends() {
        let server = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in","jid":"31611111111@s.whatsapp.net"}]}"#.into()),
            ("PATCH /devices/nook/webhook", 200, "{}".into()),
            ("GET /chats", 200, r#"{"results":{"data":[{"jid":"31622222222@s.whatsapp.net","name":"Jan Bakker","last_message_time":"2026-10-18T12:00:00Z"}]}}"#.into()),
            ("GET /chat/*", 200, r#"{"results":{"data":[{"id":"m1","chat_jid":"31622222222@s.whatsapp.net","sender_jid":"31622222222@s.whatsapp.net","sender_display_name":"Jan","content":"Kom je vanavond?","timestamp":"2026-10-18T12:00:00Z","is_from_me":false},{"id":"d1","chat_jid":"31622222222@s.whatsapp.net","sender_jid":"31622222222@s.whatsapp.net","content":"","timestamp":"2026-10-18T12:01:00Z","is_from_me":false,"media_type":"document","filename":"../plan.exe"},{"id":"d2","chat_jid":"31622222222@s.whatsapp.net","sender_jid":"31622222222@s.whatsapp.net","content":"","timestamp":"2026-10-18T12:02:00Z","is_from_me":false,"media_type":"document","filename":"plan.pdf"}]}}"#.into()),
            ("POST /send/message", 200, r#"{"results":{"message_id":"M9"}}"#.into()),
            ("GET /message/*", 200, r#"{"results":{"file_path":"statics/media/x"}}"#.into()),
            ("GET /statics/*", 200, "%PDF-1.4".into()),
        ])
        .await;
        let env = Env::new(Arc::new(MemorySecrets::default()), Arc::new(ConnectorStore::in_memory()));
        env.store.update(|c| {
            c.whatsapp.enabled = true;
            c.whatsapp.url = server.url("");
            c.whatsapp.port = 0;
        });
        let link = WhatsAppLink::new(env, false);
        let files_dir = std::env::temp_dir().join(format!("nook-wa-test-{}", uuid::Uuid::new_v4()));
        link.set_files_dir(files_dir.clone());
        let receipts = Arc::new(Mutex::new(vec![]));
        let seen = receipts.clone();
        link.on_receipt(move |chat| seen.lock().unwrap().push(chat));
        let arrived = Arc::new(Mutex::new(vec![]));
        let log = arrived.clone();
        link.on_arrived(move |a| log.lock().unwrap().push(a));
        link.start();
        for _ in 0..50 {
            if link.is_connected() && link.with(|i| !i.known.is_empty()) {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(link.is_connected());
        assert_eq!(link.status_line(), "Gekoppeld +31611111111");
        let read = link.live(&json!({"chat": "Jan"})).await.unwrap();
        assert!(read.contains("Jan: Kom je vanavond?"), "{read}");
        assert_eq!(link.send("Ja, tot zo!", "Jan").await.unwrap(), "Jan");
        assert!(link.send("Hoi", "Pieter").await.unwrap_err().message.starts_with("Ik vind geen WhatsApp-chat met Pieter"));
        let tool_names: Vec<String> = link.clone().tools(&Scope::default()).iter().map(|t| t.name.clone()).collect();
        assert!(tool_names.contains(&"whatsapp_send".to_string()));
        // Een webhook-levering van een nieuw bericht wordt gemeld.
        let body = br#"{"event":"message","payload":{"id":"N1","chat_id":"31622222222@s.whatsapp.net","from":"31622222222@s.whatsapp.net","from_name":"Jan","timestamp":"2026-10-18T13:00:00Z","body":"Top!"}}"#;
        link.received(body, super::super::GatewayKind::Gowa);
        assert_eq!(arrived.lock().unwrap().last().map(|a| a.name.clone()).as_deref(), Some("Jan"));

        // Your sent message gets its ticks from the gateway's receipts.
        let ack = br#"{"event":"message.ack","payload":{"ids":["M9"],"chat_id":"31622222222@s.whatsapp.net","receipt_type":"read"}}"#;
        link.received(ack, super::super::GatewayKind::Gowa);
        assert_eq!(receipts.lock().unwrap().as_slice(), ["31622222222@s.whatsapp.net"]);
        let card = link.conversation("31622222222@s.whatsapp.net").unwrap();
        assert_eq!(card.messages.iter().find(|m| m.id == "M9").and_then(|m| m.receipt), Some(super::super::Receipt::Read));

        // Files are fetched into Nook's own folder, under a safe name; nothing else counts as Nook's.
        assert_eq!(link.preview_ids("31622222222@s.whatsapp.net"), ["d1", "d2"]);
        assert!(link.load_previews("31622222222@s.whatsapp.net").await);
        let saved = link.download("d2", "31622222222@s.whatsapp.net").await.unwrap();
        assert!(saved.starts_with(&files_dir) && saved.ends_with("plan.pdf"), "{saved:?}");
        assert!(link.owns_file(&saved));
        assert_eq!(std::fs::read(&saved).unwrap(), b"%PDF-1.4");
        let odd = link.preview("d1").unwrap();
        assert_eq!(odd.file_name().unwrap(), "-plan.exe");
        assert!(!super::super::files::may_open("-plan.exe"));
        assert!(!link.owns_file(std::path::Path::new("/etc/hosts")));
        assert!(link.download("m1", "31622222222@s.whatsapp.net").await.is_err(), "a text message has no file");

        // Per chat: muted chats stay, hidden ones come back one at a time.
        link.mute("31622222222@s.whatsapp.net");
        assert_eq!(link.settings().filters().mode("31622222222@s.whatsapp.net"), super::super::ChatMode::Muted);
        assert!(link.visible().is_empty());
        link.ignore("31622222222@s.whatsapp.net");
        let listed = link.chats_for_settings();
        assert!(listed.iter().any(|c| c.jid == "31622222222@s.whatsapp.net" && c.hidden));
        link.unhide("31622222222@s.whatsapp.net");
        assert!(link.settings().ignored.is_empty());

        link.stop(true);
        assert!(!files_dir.exists(), "fetched files go when WhatsApp stops");
    }

    #[test]
    fn a_member_named_with_at_goes_as_their_number() {
        let members = vec![
            ("31611111111@s.whatsapp.net".to_string(), "Anna".to_string()),
            ("31622222222@s.whatsapp.net".to_string(), "Anna Bakker".to_string()),
        ];
        let (text, tagged) = super::tag_members("Hi @Anna Bakker and @Anna, mail me@home", &members);
        assert_eq!(text, "Hi @31622222222 and @31611111111, mail me@home");
        assert_eq!(tagged, vec!["31622222222@s.whatsapp.net".to_string(), "31611111111@s.whatsapp.net".to_string()]);
    }

    #[test]
    fn fetches_only_small_inline_media_on_arrival() {
        use super::super::Media;
        assert!(WhatsAppLink::fetches_on_arrival(&Media::Image));
        assert!(WhatsAppLink::fetches_on_arrival(&Media::Sticker));
        assert!(WhatsAppLink::fetches_on_arrival(&Media::Voice));
        assert!(!WhatsAppLink::fetches_on_arrival(&Media::Video));
        assert!(!WhatsAppLink::fetches_on_arrival(&Media::Audio));
        assert!(!WhatsAppLink::fetches_on_arrival(&Media::Document { name: Some("report.pdf".into()) }));
        assert!(!WhatsAppLink::fetches_on_arrival(&Media::None));
        assert!(!WhatsAppLink::fetches_on_arrival(&Media::Location));
    }

    #[tokio::test]
    async fn fetches_photo_and_clears_typing_on_message_arrival() {
        let server = TestServer::start(vec![
            ("GET /devices", 200, r#"{"results":[{"id":"nook","state":"logged_in","jid":"31611111111@s.whatsapp.net"}]}"#.into()),
            ("PATCH /devices/nook/webhook", 200, "{}".into()),
            (
                "GET /chats",
                200,
                r#"{"results":{"data":[{"jid":"31622222222@s.whatsapp.net","name":"Jan","last_message_time":"2026-10-18T12:00:00Z"}]}}"#
                    .into(),
            ),
            ("GET /chat/*", 200, r#"{"results":{"data":[]}}"#.into()),
            ("GET /message/*", 200, r#"{"results":{"file_path":"statics/media/photo.jpg","media_type":"image/jpeg"}}"#.into()),
            ("GET /statics/*", 200, "\u{FF}\u{D8}\u{FF}\u{E0}fakejpg".into()),
        ])
        .await;
        let env = Env::new(Arc::new(MemorySecrets::default()), Arc::new(ConnectorStore::in_memory()));
        env.store.update(|c| {
            c.whatsapp.enabled = true;
            c.whatsapp.url = server.url("");
            c.whatsapp.port = 0;
        });
        let link = WhatsAppLink::new(env, false);
        let files_dir = std::env::temp_dir().join(format!("nook-wa-arrival-test-{}", uuid::Uuid::new_v4()));
        link.set_files_dir(files_dir.clone());
        let typing_events = Arc::new(Mutex::new(vec![]));
        let log = typing_events.clone();
        link.on_typing(move |key, names| log.lock().unwrap().push((key, names)));
        link.start();
        for _ in 0..50 {
            if link.is_connected() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(link.is_connected());

        // GOWA private chat typing arrives with @lid chat_id and phone `from`: mapped to the phone chat.
        let typing_body = br#"{"event":"chat_presence","payload":{"chat_id":"269119252840836@lid","from":"31622222222@s.whatsapp.net","state":"composing","media":""}}"#;
        link.received(typing_body, super::super::GatewayKind::Gowa);
        let inbox_key = "whatsapp#31622222222@s.whatsapp.net";
        assert_eq!(link.typing_in(inbox_key), vec![""]);
        assert_eq!(typing_events.lock().unwrap().last(), Some(&(inbox_key.to_string(), vec!["".to_string()])));

        // Incoming photo message clears typing and fetches the image automatically on arrival.
        let photo_body = br#"{"event":"message","payload":{"id":"IMG1","chat_id":"31622222222@s.whatsapp.net","from":"31622222222@s.whatsapp.net","from_name":"Jan","timestamp":"2026-10-18T13:00:00Z","image":{"caption":"Kijk!"}}}"#;
        link.received(photo_body, super::super::GatewayKind::Gowa);
        assert!(link.typing_in(inbox_key).is_empty(), "typing clears when their message arrives");
        assert_eq!(typing_events.lock().unwrap().last(), Some(&(inbox_key.to_string(), vec![])));

        for _ in 0..40 {
            if link.preview("IMG1").is_some() {
                break;
            }
            tokio::time::sleep(Duration::from_millis(50)).await;
        }
        assert!(link.preview("IMG1").is_some(), "photo fetched automatically on arrival");

        // Incoming video stays lazy (not fetched automatically on arrival).
        let video_body = br#"{"event":"message","payload":{"id":"VID1","chat_id":"31622222222@s.whatsapp.net","from":"31622222222@s.whatsapp.net","from_name":"Jan","timestamp":"2026-10-18T13:01:00Z","video":{"caption":"Film"}}}"#;
        link.received(video_body, super::super::GatewayKind::Gowa);
        tokio::time::sleep(Duration::from_millis(150)).await;
        assert!(link.preview("VID1").is_none(), "video stays lazy until opened or previewed");

        link.stop(true);
    }

    #[test]
    fn media_cache_survives_restart() {
        let dir = std::env::temp_dir().join(format!("nook-wa-persist-test-{}", uuid::Uuid::new_v4()));
        let sub = dir.join("abc");
        std::fs::create_dir_all(&sub).unwrap();
        let file = sub.join("clip.mp4");
        std::fs::write(&file, b"fake mp4 bytes").unwrap();

        let env = Env::new(Arc::new(MemorySecrets::default()), Arc::new(ConnectorStore::in_memory()));
        let first = WhatsAppLink::new(env.clone(), false);
        first.set_files_dir(dir.clone());
        first.keep_preview("MSG-VID-1", file.clone());
        assert_eq!(first.preview("MSG-VID-1"), Some(file.clone()));

        // Fresh link pointing at the same files_dir restores the cached media without re-downloading.
        let second = WhatsAppLink::new(env, false);
        second.set_files_dir(dir.clone());
        assert_eq!(second.preview("MSG-VID-1").and_then(|p| p.canonicalize().ok()), file.canonicalize().ok());

        let _ = std::fs::remove_dir_all(&dir);
    }
}
