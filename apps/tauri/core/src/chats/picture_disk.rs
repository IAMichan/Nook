//! Small pictures chat bubbles draw (a photo at a bubble's size, a video's still frame, a document's first page),
//! kept on disk as well as in memory, the same for every chat app (`ChatPictureDisk` on the Mac).
//!
//! Each picture is filed under its source file's path, size, modification timestamp and variant using FNV-1a 64-bit,
//! so a file that changed is never shown with a stale picture. Kept in Nook's cache directory and trimmed to
//! [`LIMIT`] once per launch, least-recently-modified first.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{SystemTime, UNIX_EPOCH};

use base64::Engine;

/// Maximum disk space the cached chat pictures may occupy (300 MiB, matching `ChatPictureDisk.limit`).
pub const LIMIT: u64 = 300 * 1024 * 1024;
/// Files smaller than this decode almost as fast as reading them back from cache unless `always` is set
/// (`ChatPictureDisk.smallest`).
pub const SMALLEST: u64 = 96 * 1024;

static TRIMMED: AtomicBool = AtomicBool::new(false);

/// Default cache folder for chat media thumbnails (`<cache>/Nook/ChatPictures`).
pub fn folder() -> PathBuf {
    crate::paths::cache_directory().join("ChatPictures")
}

/// Stable FNV-1a 64-bit cache key for `path` and `variant`, returning `None` when `path` is missing, empty, or
/// smaller than [`SMALLEST`] (unless `always` is true, e.g. for video stills and document first pages).
pub fn key(path: &Path, variant: &str, always: bool) -> Option<String> {
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() {
        return None;
    }
    let size = meta.len();
    if size == 0 || (!always && size < SMALLEST) {
        return None;
    }
    let modified_ms = meta.modified().ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_millis() as i64).unwrap_or(0);
    Some(fnv1a_hex(&format!("{}|{size}|{modified_ms}|{variant}", path.to_string_lossy())))
}

fn fnv1a_hex(input: &str) -> String {
    let mut hash: u64 = 0xcbf2_9ce4_8422_2325;
    for byte in input.as_bytes() {
        hash ^= u64::from(*byte);
        hash = hash.wrapping_mul(0x0000_0100_0000_01b3);
    }
    format!("{hash:x}")
}

fn entry_path(dir: &Path, key: &str) -> PathBuf {
    dir.join(key)
}

fn sidecar_path(dir: &Path, key: &str, ext: &str) -> PathBuf {
    dir.join(format!("{key}.{ext}"))
}

/// Detects JPEG or PNG data URL MIME from cached bytes.
pub fn data_url(bytes: &[u8]) -> Option<String> {
    let mime = if bytes.starts_with(&[0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A]) {
        "image/png"
    } else if bytes.starts_with(&[0xFF, 0xD8, 0xFF]) {
        "image/jpeg"
    } else if bytes.len() >= 12 && &bytes[0..4] == b"RIFF" && &bytes[8..12] == b"WEBP" {
        "image/webp"
    } else {
        return None;
    };
    Some(format!("data:{mime};base64,{}", base64::engine::general_purpose::STANDARD.encode(bytes)))
}

/// Reads the cached picture under `key` from `dir` as a `data:image/...;base64,...` URL.
pub fn read_image_in(dir: &Path, key: &str) -> Option<String> {
    let bytes = fs::read(entry_path(dir, key)).ok()?;
    data_url(&bytes)
}

/// Reads the cached picture under `key` from the default [`folder`].
pub fn read_image(key: &str) -> Option<String> {
    read_image_in(&folder(), key)
}

/// Stores encoded picture `bytes` (JPEG or PNG) under `key` in `dir`, atomically via a `.part` temp file, with an
/// optional `.seconds` video duration sidecar.
pub fn store_image_in(dir: &Path, key: &str, bytes: &[u8], seconds: Option<f64>) {
    if bytes.is_empty() {
        return;
    }
    if fs::create_dir_all(dir).is_err() {
        return;
    }
    crate::paths::restrict(dir, 0o700);
    let target = entry_path(dir, key);
    let part = sidecar_path(dir, key, "part");
    if fs::write(&part, bytes).is_ok() {
        crate::paths::restrict(&part, 0o600);
        if fs::rename(&part, &target).is_err() {
            let _ = fs::remove_file(&part);
            return;
        }
    }
    if let Some(secs) = seconds.filter(|s| s.is_finite() && *s >= 0.0) {
        let _ = crate::paths::write_atomic(&sidecar_path(dir, key, "seconds"), secs.to_string().as_bytes());
    }
}

/// Stores encoded picture `bytes` in the default [`folder`] and trims once per launch.
pub fn store_image(key: &str, bytes: &[u8], seconds: Option<f64>) {
    let dir = folder();
    store_image_in(&dir, key, bytes, seconds);
    trim_once(&dir);
}

/// Reads the stored video duration in seconds for `key` from `dir`.
pub fn read_seconds_in(dir: &Path, key: &str) -> Option<f64> {
    fs::read_to_string(sidecar_path(dir, key, "seconds")).ok()?.trim().parse::<f64>().ok().filter(|s| s.is_finite() && *s >= 0.0)
}

/// Reads the stored video duration in seconds for `key` from the default [`folder`].
pub fn read_seconds(key: &str) -> Option<f64> {
    read_seconds_in(&folder(), key)
}

/// Stores a small sidecar note beside `key` (e.g. a document excerpt or link preview title).
pub fn store_note_in(dir: &Path, key: &str, ext: &str, data: &[u8]) {
    if fs::create_dir_all(dir).is_err() {
        return;
    }
    crate::paths::restrict(dir, 0o700);
    let _ = crate::paths::write_atomic(&sidecar_path(dir, key, ext), data);
}

/// Stores a sidecar note in the default [`folder`] and trims once per launch.
pub fn store_note(key: &str, ext: &str, data: &[u8]) {
    let dir = folder();
    store_note_in(&dir, key, ext, data);
    trim_once(&dir);
}

/// Reads a sidecar note stored with [`store_note_in`].
pub fn read_note_in(dir: &Path, key: &str, ext: &str) -> Option<Vec<u8>> {
    fs::read(sidecar_path(dir, key, ext)).ok()
}

/// Reads a sidecar note from the default [`folder`].
pub fn read_note(key: &str, ext: &str) -> Option<Vec<u8>> {
    read_note_in(&folder(), key, ext)
}

fn trim_once(dir: &Path) {
    if TRIMMED.compare_exchange(false, true, Ordering::Relaxed, Ordering::Relaxed).is_ok() {
        let dir = dir.to_path_buf();
        std::thread::spawn(move || {
            trim(&dir, LIMIT);
        });
    }
}

/// Trims `dir` so total file sizes stay within `limit` bytes, deleting least-recently-modified files first.
pub fn trim(dir: &Path, limit: u64) {
    let Ok(entries) = fs::read_dir(dir) else { return };
    let mut files: Vec<(PathBuf, SystemTime, u64)> = entries
        .filter_map(|e| e.ok())
        .filter_map(|e| {
            let path = e.path();
            let meta = e.metadata().ok()?;
            if !meta.is_file() {
                return None;
            }
            let modified = meta.modified().unwrap_or(UNIX_EPOCH);
            Some((path, modified, meta.len()))
        })
        .collect();
    let mut total: u64 = files.iter().map(|(_, _, size)| *size).sum();
    if total <= limit {
        return;
    }
    files.sort_by_key(|(_, modified, _)| *modified);
    for (path, _, size) in files {
        if total <= limit {
            break;
        }
        if fs::remove_file(&path).is_ok() {
            total = total.saturating_sub(size);
        }
    }
}

/// Extracts a clean first-page text excerpt (up to ~260 characters) for PDFs and plain-text documents so a bubble
/// still shows what is on page 1 even when no external PDF rasterizer is installed.
pub fn document_excerpt(path: &Path) -> Option<String> {
    const MAX_CHARS: usize = 260;
    const MAX_BYTES: u64 = 12 * 1024 * 1024;
    let meta = fs::metadata(path).ok()?;
    if !meta.is_file() || meta.len() == 0 || meta.len() > MAX_BYTES {
        return None;
    }
    let ext = path.extension()?.to_string_lossy().to_lowercase();
    let raw = match ext.as_str() {
        "pdf" => {
            let bytes = fs::read(path).ok()?;
            std::panic::catch_unwind(|| pdf_extract::extract_text_from_mem(&bytes).ok()).ok().flatten()?
        }
        "txt" | "md" | "markdown" | "csv" | "json" | "xml" | "yaml" | "yml" | "toml" | "log" | "rtf" => {
            let bytes = fs::read(path).ok()?;
            let slice = &bytes[..bytes.len().min(8192)];
            String::from_utf8_lossy(slice).into_owned()
        }
        _ => return None,
    };
    let collapsed = raw.split_whitespace().collect::<Vec<_>>().join(" ");
    if collapsed.is_empty() {
        return None;
    }
    let trimmed: String = collapsed.chars().take(MAX_CHARS).collect();
    if collapsed.chars().count() > MAX_CHARS {
        Some(format!("{trimmed}…"))
    } else {
        Some(trimmed)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::thread;
    use std::time::Duration;

    fn temp_dir(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("nook-picture-disk-{name}-{}", uuid::Uuid::new_v4()));
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn key_respects_smallest_threshold_unless_always() {
        let dir = temp_dir("threshold");
        let small = dir.join("small.jpg");
        fs::write(&small, vec![1u8; 1024]).unwrap();
        assert!(key(&small, "photo-480", false).is_none());
        let k = key(&small, "frame-960", true);
        assert!(k.is_some());

        let big = dir.join("big.jpg");
        fs::write(&big, vec![1u8; (SMALLEST as usize) + 1]).unwrap();
        assert!(key(&big, "photo-480", false).is_some());
        assert_ne!(key(&big, "photo-480", false), key(&big, "page-560", false));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn key_changes_when_file_size_changes() {
        let dir = temp_dir("invalidation");
        let file = dir.join("video.mp4");
        fs::write(&file, vec![0u8; 2000]).unwrap();
        let first = key(&file, "frame-960", true).unwrap();
        fs::write(&file, vec![0u8; 4000]).unwrap();
        let second = key(&file, "frame-960", true).unwrap();
        assert_ne!(first, second);
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn store_and_read_jpeg_png_seconds_and_notes() {
        let dir = temp_dir("roundtrip");
        let jpeg = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];
        store_image_in(&dir, "vid1", &jpeg, Some(14.5));
        let url = read_image_in(&dir, "vid1").unwrap();
        assert!(url.starts_with("data:image/jpeg;base64,"));
        assert_eq!(read_seconds_in(&dir, "vid1"), Some(14.5));

        let png = [0x89, b'P', b'N', b'G', 0x0D, 0x0A, 0x1A, 0x0A, 0x00];
        store_image_in(&dir, "sticker1", &png, None);
        let png_url = read_image_in(&dir, "sticker1").unwrap();
        assert!(png_url.starts_with("data:image/png;base64,"));
        assert_eq!(read_seconds_in(&dir, "sticker1"), None);

        store_note_in(&dir, "doc1", "excerpt", b"First page text");
        assert_eq!(read_note_in(&dir, "doc1", "excerpt").as_deref(), Some(&b"First page text"[..]));
        let _ = fs::remove_dir_all(&dir);
    }

    #[test]
    fn trim_evicts_oldest_files_until_within_limit() {
        let dir = temp_dir("trim");
        let oldest = dir.join("a");
        fs::write(&oldest, vec![1u8; 60]).unwrap();
        thread::sleep(Duration::from_millis(25));
        let middle = dir.join("b");
        fs::write(&middle, vec![2u8; 60]).unwrap();
        thread::sleep(Duration::from_millis(25));
        let newest = dir.join("c");
        fs::write(&newest, vec![3u8; 60]).unwrap();

        trim(&dir, 120);
        assert!(!oldest.exists());
        assert!(middle.exists());
        assert!(newest.exists());
        let _ = fs::remove_dir_all(&dir);
    }
}
