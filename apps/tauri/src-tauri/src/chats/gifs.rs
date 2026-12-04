//! GIFs for the chat's "+" (`ChatGIFShelf`, `Giphy` on the Mac) and your own GIPHY key in Settings › Chat options. The
//! grid shows GIPHY's previews straight from GIPHY; the GIF you pick is fetched here (GIPHY's own files only, never
//! larger than [`giphy::MAX_BYTES`]) and handed to the page to go out like any file, for every chat app that takes one.

use base64::Engine;
use nook_core::chats::giphy;
use nook_core::i18n::tr;
use serde::Serialize;
use tauri::State;

use crate::connectors::Connectors;

type Res<T> = Result<T, String>;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GifPage {
    gifs: Vec<giphy::Gif>,
    /// Why GIPHY gave nothing (a wrong key, its limit, no connection); `None` while it answers.
    problem: Option<String>,
}

fn client() -> reqwest::Client {
    reqwest::Client::builder()
        .connect_timeout(std::time::Duration::from_secs(10))
        .timeout(std::time::Duration::from_secs(30))
        .user_agent("Nook")
        // A redirect may only stay with GIPHY.
        .redirect(reqwest::redirect::Policy::custom(|attempt| {
            let host = attempt.url().host_str().unwrap_or("").to_lowercase();
            if attempt.url().scheme() == "https" && (host == "giphy.com" || host.ends_with(".giphy.com")) && attempt.previous().len() < 5 {
                attempt.follow()
            } else {
                attempt.stop()
            }
        }))
        .build()
        .unwrap_or_default()
}

/// GIPHY's trending GIFs while nothing is typed, else the ones matching the words.
#[tauri::command]
pub async fn chat_gifs(c: State<'_, Connectors>, query: String, offset: Option<usize>) -> Res<GifPage> {
    let own = c.env.secrets.read(giphy::KEY_ACCOUNT);
    let Some(key) = giphy::key(own.as_deref()) else {
        return Ok(GifPage {
            gifs: vec![],
            problem: Some(tr("Voeg een GIPHY-sleutel toe om GIF's te zoeken.", "Add a GIPHY key to search GIFs.").into()),
        });
    };
    let url = giphy::request(&query, &key, nook_core::i18n::language(), offset.unwrap_or(0));
    let response = match client().get(&url).send().await {
        Ok(r) => r,
        Err(_) => return Ok(GifPage { gifs: vec![], problem: Some(tr("Geen verbinding met GIPHY.", "No connection to GIPHY.").into()) }),
    };
    let status = response.status().as_u16();
    let data = response.bytes().await.map_err(|e| e.to_string())?;
    if status != 200 {
        let why = giphy::problem(&data).unwrap_or_else(|| format!("HTTP {status}"));
        return Ok(GifPage {
            gifs: vec![],
            problem: Some(nook_core::i18n::trf("GIPHY gaf geen GIF's: {why}", "GIPHY gave no GIFs: {why}", &[("why", &why)])),
        });
    }
    let gifs = giphy::gifs(&data);
    let problem = gifs.is_empty().then(|| tr("Geen GIF's gevonden.", "No GIFs found.").to_string());
    Ok(GifPage { gifs, problem })
}

/// The file of the GIF you picked, to send.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GifFile {
    name: String,
    mime: String,
    base64: String,
}

#[tauri::command]
pub async fn chat_gif_file(file: String) -> Res<GifFile> {
    let not_sent = || tr("De GIF kon niet worden opgehaald.", "The GIF could not be fetched.").to_string();
    let url = giphy::media(&serde_json::Value::String(file.clone())).ok_or_else(not_sent)?;
    let response = client().get(&url).send().await.map_err(|_| not_sent())?;
    if !response.status().is_success() || response.content_length().is_some_and(|n| n as usize > giphy::MAX_BYTES) {
        return Err(not_sent());
    }
    let bytes = response.bytes().await.map_err(|_| not_sent())?;
    if bytes.len() > giphy::MAX_BYTES || bytes.is_empty() {
        return Err(not_sent());
    }
    let name = giphy::file_name(&url);
    let mime = if name.ends_with(".gif") { "image/gif" } else { "video/mp4" };
    Ok(GifFile { name, mime: mime.into(), base64: base64::engine::general_purpose::STANDARD.encode(&bytes) })
}

/// Whether you added a GIPHY key of your own.
#[tauri::command]
pub fn chat_giphy_key_set(c: State<'_, Connectors>) -> bool {
    c.env.secrets.read(giphy::KEY_ACCOUNT).is_some_and(|k| !k.trim().is_empty())
}

#[tauri::command]
pub fn chat_giphy_key_save(c: State<'_, Connectors>, key: String) -> Res<()> {
    let key = nook_core::secrets::clean_secret(&key);
    if key.is_empty() {
        return Err(tr("De GIPHY-sleutel kon niet bewaard worden", "The GIPHY key could not be saved").into());
    }
    c.env
        .secrets
        .write(giphy::KEY_ACCOUNT, &key)
        .map_err(|_| tr("De GIPHY-sleutel kon niet bewaard worden", "The GIPHY key could not be saved").to_string())
}

#[tauri::command]
pub fn chat_giphy_key_remove(c: State<'_, Connectors>) -> Res<()> {
    c.env.secrets.remove(giphy::KEY_ACCOUNT)
}

/// One sticker or GIF shown on the Stickers & GIFs shelf (`ChatStickerShelf` on the Mac).
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StickerShelfItem {
    /// `recent:<file_name>` for a remembered file or `chat:<message_id>` for a sticker/GIF from this chat.
    id: String,
    name: String,
    /// Inline `data:` URL (image or looping video preview).
    preview: String,
    gif: bool,
    is_video: bool,
}

/// One sticker or GIF file fetched from the shelf to send.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct StickerFile {
    name: String,
    mime: String,
    base64: String,
    gif: bool,
}

const MAX_INLINE_PREVIEW_BYTES: usize = 2 * 1024 * 1024;

fn preview_for_path(path: &std::path::Path, mime: &str, bytes: &[u8]) -> Option<(String, bool)> {
    if mime == "image/gif" && bytes.len() <= MAX_INLINE_PREVIEW_BYTES {
        let url = format!("data:image/gif;base64,{}", base64::engine::general_purpose::STANDARD.encode(bytes));
        return Some((url, false));
    }
    if mime.starts_with("video/") {
        if bytes.len() <= MAX_INLINE_PREVIEW_BYTES {
            let url = format!("data:{mime};base64,{}", base64::engine::general_purpose::STANDARD.encode(bytes));
            return Some((url, true));
        }
        return super::thumbnails::video_still(path).image.map(|url| (url, false));
    }
    super::thumbnails::photo(path).map(|url| (url, false))
}

fn mime_for_chat_media(path: &std::path::Path, bytes: &[u8], fallback_sticker: bool) -> &'static str {
    use nook_core::connectors::whatsapp::files;
    let ext =
        path.file_name().and_then(|n| files::extension(&n.to_string_lossy())).or_else(|| files::sniff_extension(bytes).map(str::to_string));
    match ext.as_deref() {
        Some("webp") => "image/webp",
        Some("gif") => "image/gif",
        Some("png") => "image/png",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("mp4") => "video/mp4",
        Some("mov") => "video/quicktime",
        _ if fallback_sticker => "image/webp",
        _ => "image/png",
    }
}

/// Stickers and GIFs for the chat's Stickers shelf: the ones you sent lately first, then the stickers (and GIFs) that
/// came in this chat, newest first, deduplicated by content (`ChatStickerShelf` on the Mac).
#[tauri::command]
pub fn chat_stickers(c: State<'_, Connectors>, key: String) -> Vec<StickerShelfItem> {
    use nook_core::chats::stickers::{content_hash, StickerStore, LIMIT, MAX_BYTES};
    use nook_core::chats::ChatMedia;
    use nook_core::connectors::whatsapp;
    use std::collections::HashSet;

    let mut out = Vec::new();
    let mut seen: HashSet<u64> = HashSet::new();

    // 1. Stickers & GIFs you sent lately (`ChatStickers.recent`).
    let store = StickerStore::default();
    for item in store.recent() {
        let Ok(bytes) = std::fs::read(&item.path) else { continue };
        if bytes.is_empty() || bytes.len() > MAX_BYTES {
            continue;
        }
        let hash = content_hash(&bytes);
        if !seen.insert(hash) {
            continue;
        }
        let Some((preview, is_video)) = preview_for_path(&item.path, item.mime, &bytes) else { continue };
        out.push(StickerShelfItem { id: format!("recent:{}", item.file_name), name: item.file_name, preview, gif: item.gif, is_video });
    }

    // 2. Stickers (and GIFs) that arrived in this chat, newest first (`ChatsTab.shelfItems`).
    let chat_meta = c.env.chats.read(|inbox| {
        let thread = inbox.threads.get(&key)?;
        let ids: Vec<(String, bool)> = thread
            .messages
            .iter()
            .rev()
            .filter(|m| !m.deleted)
            .filter_map(|m| match &m.media {
                ChatMedia::Sticker => Some((m.id.clone(), false)),
                ChatMedia::Image => Some((m.id.clone(), true)),
                _ => None,
            })
            .collect();
        Some((thread.app.clone(), thread.chat_id.clone().unwrap_or_default(), ids))
    });

    let (source, chat_id, candidates) = match chat_meta {
        Some(meta) => meta,
        None => {
            let raw = key.strip_prefix("whatsapp#").unwrap_or(&key);
            let ids = c
                .wa(raw)
                .conversation(raw)
                .map(|conv| {
                    conv.messages
                        .iter()
                        .rev()
                        .filter_map(|m| match m.media {
                            whatsapp::Media::Sticker => Some((m.id.clone(), false)),
                            whatsapp::Media::Image => Some((m.id.clone(), true)),
                            _ => None,
                        })
                        .collect()
                })
                .unwrap_or_default();
            (whatsapp::APP.to_string(), raw.to_string(), ids)
        }
    };

    if source == whatsapp::APP && !chat_id.is_empty() {
        let link = c.wa(&chat_id);
        for (msg_id, only_if_gif) in candidates {
            if out.len() >= LIMIT * 2 {
                break;
            }
            let Some(path) = link.preview(&msg_id).filter(|p| link.owns_file(p) && p.is_file()) else { continue };
            let Ok(bytes) = std::fs::read(&path) else { continue };
            if bytes.is_empty() || bytes.len() > MAX_BYTES {
                continue;
            }
            let mime = mime_for_chat_media(&path, &bytes, !only_if_gif);
            let is_gif = mime == "image/gif";
            if only_if_gif && !is_gif {
                continue;
            }
            let hash = content_hash(&bytes);
            if !seen.insert(hash) {
                continue;
            }
            let Some((preview, is_video)) = preview_for_path(&path, mime, &bytes) else { continue };
            let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| "sticker.webp".into());
            out.push(StickerShelfItem { id: format!("chat:{msg_id}"), name, preview, gif: is_gif, is_video });
        }
    }

    out
}

/// Loads the bytes of one item from the Stickers & GIFs shelf (`recent:<name>` or `chat:<message_id>`) so a single
/// click sends it.
#[tauri::command]
pub fn chat_sticker_file(c: State<'_, Connectors>, key: String, id: String) -> Res<StickerFile> {
    use nook_core::chats::stickers::{StickerStore, MAX_BYTES};
    use nook_core::connectors::whatsapp;

    let not_found = || tr("De sticker kon niet worden geladen.", "The sticker could not be loaded.").to_string();
    if let Some(file_name) = id.strip_prefix("recent:") {
        let (bytes, meta) = StickerStore::default().read(file_name).ok_or_else(not_found)?;
        return Ok(StickerFile {
            name: meta.file_name,
            mime: meta.mime.into(),
            base64: base64::engine::general_purpose::STANDARD.encode(&bytes),
            gif: meta.gif,
        });
    }
    if let Some(msg_id) = id.strip_prefix("chat:") {
        let chat_id = c
            .env
            .chats
            .read(|inbox| inbox.threads.get(&key).filter(|t| t.app == whatsapp::APP).and_then(|t| t.chat_id.clone()))
            .or_else(|| key.strip_prefix("whatsapp#").map(str::to_string))
            .ok_or_else(not_found)?;
        let link = c.wa(&chat_id);
        let path = link.preview(msg_id).filter(|p| link.owns_file(p) && p.is_file()).ok_or_else(not_found)?;
        let bytes = std::fs::read(&path).map_err(|_| not_found())?;
        if bytes.is_empty() || bytes.len() > MAX_BYTES {
            return Err(not_found());
        }
        let mime = mime_for_chat_media(&path, &bytes, true);
        let name = path.file_name().map(|n| n.to_string_lossy().to_string()).unwrap_or_else(|| "sticker.webp".into());
        return Ok(StickerFile {
            name,
            mime: mime.into(),
            base64: base64::engine::general_purpose::STANDARD.encode(&bytes),
            gif: mime == "image/gif",
        });
    }
    Err(not_found())
}
