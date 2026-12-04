//! Media thumbnails for chat bubbles (`ChatFileThumbnails` on the Mac): scaled photos/stickers, video still frames
//! with duration, and document first-page previews, cached in memory and persisted across restarts in
//! [`nook_core::chats::picture_disk`].

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

use nook_core::chats::picture_disk;
use nook_core::connectors::whatsapp::files;

const MEM_LIMIT: usize = 128;
const RETRY_COOLDOWN: Duration = Duration::from_secs(60);

#[derive(Clone, Default)]
pub struct VideoStill {
    pub image: Option<String>,
    pub seconds: Option<f64>,
}

#[derive(Clone, Default)]
pub struct DocumentPreview {
    pub image: Option<String>,
    pub excerpt: Option<String>,
}

fn photo_cache() -> &'static Mutex<HashMap<PathBuf, Option<String>>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, Option<String>>>> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn video_cache() -> &'static Mutex<HashMap<PathBuf, VideoStill>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, VideoStill>>> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn doc_cache() -> &'static Mutex<HashMap<PathBuf, DocumentPreview>> {
    static CACHE: OnceLock<Mutex<HashMap<PathBuf, DocumentPreview>>> = OnceLock::new();
    CACHE.get_or_init(Default::default)
}

fn failed_cache() -> &'static Mutex<HashMap<PathBuf, Instant>> {
    static FAILED: OnceLock<Mutex<HashMap<PathBuf, Instant>>> = OnceLock::new();
    FAILED.get_or_init(Default::default)
}

fn recently_failed(path: &Path) -> bool {
    failed_cache().lock().unwrap_or_else(|e| e.into_inner()).get(path).is_some_and(|at| at.elapsed() < RETRY_COOLDOWN)
}

fn mark_failed(path: &Path) {
    let mut guard = failed_cache().lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() > MEM_LIMIT {
        guard.retain(|_, at| at.elapsed() < RETRY_COOLDOWN);
    }
    guard.insert(path.to_path_buf(), Instant::now());
}

/// Photo or sticker scaled for a chat bubble (max 480 px), cached in memory and on disk across restarts.
pub fn photo(path: &Path) -> Option<String> {
    if let Some(hit) = photo_cache().lock().unwrap_or_else(|e| e.into_inner()).get(path) {
        return hit.clone();
    }
    let disk_key = picture_disk::key(path, "photo-480", false);
    if let Some(ref key) = disk_key {
        if let Some(cached) = picture_disk::read_image(key) {
            store_mem_photo(path, Some(cached.clone()));
            return Some(cached);
        }
    }
    let made = encode_photo(path, 480);
    if let Some((ref bytes, ref url)) = made {
        if let Some(ref key) = disk_key {
            picture_disk::store_image(key, bytes, None);
        }
        store_mem_photo(path, Some(url.clone()));
        return Some(url.clone());
    }
    store_mem_photo(path, None);
    None
}

fn store_mem_photo(path: &Path, value: Option<String>) {
    let mut guard = photo_cache().lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() > MEM_LIMIT {
        guard.clear();
    }
    guard.insert(path.to_path_buf(), value);
}

/// Video still frame (max 960 px) and duration in seconds, cached across restarts in `ChatPictureDisk`.
pub fn video_still(path: &Path) -> VideoStill {
    if let Some(hit) = video_cache().lock().unwrap_or_else(|e| e.into_inner()).get(path) {
        return hit.clone();
    }
    let disk_key = picture_disk::key(path, "frame-960", true);
    if let Some(ref key) = disk_key {
        let cached_image = picture_disk::read_image(key);
        let cached_secs = picture_disk::read_seconds(key);
        if cached_image.is_some() || cached_secs.is_some() {
            let out = VideoStill { image: cached_image, seconds: cached_secs };
            store_mem_video(path, out.clone());
            return out;
        }
    }
    if recently_failed(path) {
        return VideoStill::default();
    }
    let (bytes, seconds) = extract_video_frame_and_duration(path);
    let image = bytes.as_deref().and_then(picture_disk::data_url);
    if image.is_none() && seconds.is_none() {
        mark_failed(path);
        return VideoStill::default();
    }
    if let Some(ref key) = disk_key {
        if let Some(ref raw) = bytes {
            picture_disk::store_image(key, raw, seconds);
        } else if let Some(secs) = seconds.filter(|s| s.is_finite() && *s >= 0.0) {
            picture_disk::store_note(key, "seconds", secs.to_string().as_bytes());
        }
    }
    let out = VideoStill { image, seconds };
    store_mem_video(path, out.clone());
    out
}

fn store_mem_video(path: &Path, value: VideoStill) {
    let mut guard = video_cache().lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() > MEM_LIMIT {
        guard.clear();
    }
    guard.insert(path.to_path_buf(), value);
}

/// Document first-page image (max 560 px) and/or first-page text excerpt, cached across restarts.
pub fn document_preview(path: &Path) -> DocumentPreview {
    if let Some(hit) = doc_cache().lock().unwrap_or_else(|e| e.into_inner()).get(path) {
        return hit.clone();
    }
    let disk_key = picture_disk::key(path, "page-560", true);
    if let Some(ref key) = disk_key {
        let cached_image = picture_disk::read_image(key);
        let cached_excerpt = picture_disk::read_note(key, "excerpt").and_then(|b| String::from_utf8(b).ok()).filter(|s| !s.is_empty());
        if cached_image.is_some() || cached_excerpt.is_some() {
            let out = DocumentPreview { image: cached_image, excerpt: cached_excerpt };
            store_mem_doc(path, out.clone());
            return out;
        }
    }
    if recently_failed(path) {
        return DocumentPreview::default();
    }

    let ext = path.extension().map(|e| e.to_string_lossy().to_lowercase()).unwrap_or_default();
    let image_bytes = match ext.as_str() {
        "jpg" | "jpeg" | "png" | "webp" | "gif" => encode_photo(path, 560).map(|(b, _)| b),
        "pdf" => render_pdf_first_page(path),
        _ => None,
    };
    let image = image_bytes.as_deref().and_then(picture_disk::data_url);
    let excerpt = picture_disk::document_excerpt(path);

    if image.is_none() && excerpt.is_none() {
        mark_failed(path);
        return DocumentPreview::default();
    }
    if let Some(ref key) = disk_key {
        if let Some(ref raw) = image_bytes {
            picture_disk::store_image(key, raw, None);
        }
        if let Some(ref text) = excerpt {
            picture_disk::store_note(key, "excerpt", text.as_bytes());
        }
    }
    let out = DocumentPreview { image, excerpt };
    store_mem_doc(path, out.clone());
    out
}

fn store_mem_doc(path: &Path, value: DocumentPreview) {
    let mut guard = doc_cache().lock().unwrap_or_else(|e| e.into_inner());
    if guard.len() > MEM_LIMIT {
        guard.clear();
    }
    guard.insert(path.to_path_buf(), value);
}

fn encode_photo(path: &Path, max_dim: u32) -> Option<(Vec<u8>, String)> {
    use base64::Engine;
    if let Ok(reader) = image::ImageReader::open(path).and_then(|r| r.with_guessed_format()) {
        if let Ok(decoded) = reader.decode() {
            let resized = decoded.thumbnail(max_dim, max_dim);
            let has_alpha = resized.color().has_alpha();
            let mut out = std::io::Cursor::new(Vec::new());
            if has_alpha {
                if resized.write_to(&mut out, image::ImageFormat::Png).is_ok() {
                    let bytes = out.into_inner();
                    let url = format!("data:image/png;base64,{}", base64::engine::general_purpose::STANDARD.encode(&bytes));
                    return Some((bytes, url));
                }
            } else {
                let rgb = image::DynamicImage::from(resized.to_rgb8());
                if rgb.write_to(&mut out, image::ImageFormat::Jpeg).is_ok() {
                    let bytes = out.into_inner();
                    let url = format!("data:image/jpeg;base64,{}", base64::engine::general_purpose::STANDARD.encode(&bytes));
                    return Some((bytes, url));
                }
            }
        }
    }
    // Fallback for formats not decoded by the enabled `image` features (e.g. WebP stickers or GIFs up to 2 MB).
    let raw = std::fs::read(path).ok().filter(|d| !d.is_empty() && d.len() <= 2 * 1024 * 1024)?;
    let mime = match files::extension(&path.file_name()?.to_string_lossy()).as_deref().or_else(|| files::sniff_extension(&raw)) {
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("png") => "image/png",
        Some("webp") => "image/webp",
        Some("gif") => "image/gif",
        _ => return None,
    };
    let url = format!("data:{mime};base64,{}", base64::engine::general_purpose::STANDARD.encode(&raw));
    Some((raw, url))
}

#[cfg(desktop)]
fn quiet_command(program: &str) -> std::process::Command {
    #[cfg_attr(not(windows), allow(unused_mut))]
    let mut cmd = std::process::Command::new(program);
    #[cfg(windows)]
    {
        use std::os::windows::process::CommandExt;
        cmd.creation_flags(0x0800_0000);
    }
    cmd
}

#[cfg(desktop)]
fn extract_video_frame_and_duration(path: &Path) -> (Option<Vec<u8>>, Option<f64>) {
    let seconds = probe_video_duration(path);
    let seek = seconds.map(|s| if s >= 1.0 { "0.5" } else { "0" }).unwrap_or("0");
    let frame = ffmpeg_frame(path, seek)
        .or_else(|| if seek != "0" { ffmpeg_frame(path, "0") } else { None })
        .or_else(|| quicklook_thumbnail(path, 960));
    (frame, seconds)
}

#[cfg(not(desktop))]
fn extract_video_frame_and_duration(_path: &Path) -> (Option<Vec<u8>>, Option<f64>) {
    (None, None)
}

#[cfg(desktop)]
fn probe_video_duration(path: &Path) -> Option<f64> {
    let out = quiet_command("ffprobe")
        .args(["-v", "error", "-show_entries", "format=duration", "-of", "default=noprint_wrappers=1:nokey=1"])
        .arg(path)
        .output()
        .ok()?;
    if !out.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&out.stdout);
    text.trim().parse::<f64>().ok().filter(|s| s.is_finite() && *s > 0.0)
}

#[cfg(desktop)]
fn ffmpeg_frame(path: &Path, seek: &str) -> Option<Vec<u8>> {
    let out = quiet_command("ffmpeg")
        .args(["-nostdin", "-v", "error", "-ss", seek, "-i"])
        .arg(path)
        .args(["-frames:v", "1", "-vf", "scale='min(960,iw)':-2", "-f", "image2pipe", "-vcodec", "mjpeg", "-q:v", "4", "-"])
        .output()
        .ok()?;
    if out.status.success() && out.stdout.starts_with(&[0xFF, 0xD8, 0xFF]) {
        Some(out.stdout)
    } else {
        None
    }
}

#[cfg(desktop)]
fn render_pdf_first_page(path: &Path) -> Option<Vec<u8>> {
    pdftoppm_first_page(path).or_else(|| mutool_first_page(path)).or_else(|| quicklook_thumbnail(path, 560))
}

#[cfg(not(desktop))]
fn render_pdf_first_page(_path: &Path) -> Option<Vec<u8>> {
    None
}

#[cfg(desktop)]
fn pdftoppm_first_page(path: &Path) -> Option<Vec<u8>> {
    let out = quiet_command("pdftoppm").args(["-png", "-f", "1", "-l", "1", "-singlefile", "-scale-to", "560"]).arg(path).output().ok()?;
    if out.status.success() && out.stdout.starts_with(&[0x89, b'P', b'N', b'G']) {
        Some(out.stdout)
    } else {
        None
    }
}

#[cfg(desktop)]
fn mutool_first_page(path: &Path) -> Option<Vec<u8>> {
    let tmp = std::env::temp_dir().join(format!("nook-pdf-{}.png", uuid::Uuid::new_v4()));
    let status = quiet_command("mutool").args(["draw", "-F", "png", "-r", "120", "-o"]).arg(&tmp).arg(path).arg("1").status().ok()?;
    let bytes = if status.success() { std::fs::read(&tmp).ok() } else { None };
    let _ = std::fs::remove_file(&tmp);
    bytes.filter(|b| b.starts_with(&[0x89, b'P', b'N', b'G']))
}

#[cfg(target_os = "macos")]
fn quicklook_thumbnail(path: &Path, size: u32) -> Option<Vec<u8>> {
    let tmp = std::env::temp_dir().join(format!("nook-ql-{}", uuid::Uuid::new_v4()));
    std::fs::create_dir_all(&tmp).ok()?;
    let status = quiet_command("qlmanage").args(["-t", "-s", &size.to_string(), "-o"]).arg(&tmp).arg(path).output().ok()?.status;
    let bytes = if status.success() {
        std::fs::read_dir(&tmp).ok().and_then(|mut it| it.find_map(|e| e.ok().map(|f| f.path()))).and_then(|p| std::fs::read(p).ok())
    } else {
        None
    };
    let _ = std::fs::remove_dir_all(&tmp);
    bytes.filter(|b| b.starts_with(&[0x89, b'P', b'N', b'G']) || b.starts_with(&[0xFF, 0xD8, 0xFF]))
}

#[cfg(all(desktop, not(target_os = "macos")))]
fn quicklook_thumbnail(_path: &Path, _size: u32) -> Option<Vec<u8>> {
    None
}
