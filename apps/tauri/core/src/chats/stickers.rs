//! Recently sent stickers and GIFs (`ChatStickers` on the Mac, CH-51): a copy of each in `<support>/ChatStickers`,
//! newest first, up to [`LIMIT`], so the sticker shelf offers them again in every chat.

use std::fs;
use std::path::{Path, PathBuf};

/// Maximum number of remembered stickers and GIFs kept on disk.
pub const LIMIT: usize = 36;
/// Largest sticker or GIF file kept on disk (matches `ChatMedia.maxBytes` / GIPHY limit).
pub const MAX_BYTES: usize = 16 * 1024 * 1024;

const INDEX_FILE: &str = "recent.json";

/// One remembered sticker or GIF stored on disk.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct StoredSticker {
    pub file_name: String,
    pub gif: bool,
    pub mime: &'static str,
    pub path: PathBuf,
}

/// Persistent store for recently sent stickers and GIFs.
#[derive(Debug, Clone)]
pub struct StickerStore {
    folder: PathBuf,
}

impl Default for StickerStore {
    fn default() -> Self {
        Self::in_dir(crate::paths::support_directory().join("ChatStickers"))
    }
}

impl StickerStore {
    /// Opens a store backed by `folder`.
    pub fn in_dir(folder: PathBuf) -> Self {
        Self { folder }
    }

    /// Directory where kept files and the order index live.
    pub fn folder(&self) -> &Path {
        &self.folder
    }

    /// Remembered stickers and GIFs, newest first, that still exist on disk.
    pub fn recent(&self) -> Vec<StoredSticker> {
        self.load_index()
            .into_iter()
            .filter(|name| is_safe_file_name(name))
            .filter_map(|file_name| {
                let path = self.folder.join(&file_name);
                path.is_file().then(|| StoredSticker { gif: is_gif(&file_name), mime: mime_for_name(&file_name), file_name, path })
            })
            .collect()
    }

    /// Keeps a sticker or GIF you sent: a copy goes first in the list (identical bytes move up instead of
    /// duplicating), and anything beyond [`LIMIT`] is removed from the list and from disk.
    pub fn remember(&self, bytes: &[u8], original_name: &str, mime: &str, gif: bool) -> Option<String> {
        if bytes.is_empty() || bytes.len() > MAX_BYTES {
            return None;
        }
        fs::create_dir_all(&self.folder).ok()?;
        let mut names: Vec<String> =
            self.load_index().into_iter().filter(|n| is_safe_file_name(n) && self.folder.join(n).is_file()).collect();

        // Identical bytes already kept: move that file to the front instead of duplicating it.
        let known = names
            .iter()
            .find(|existing| is_gif(existing) == gif && fs::read(self.folder.join(existing)).is_ok_and(|data| data == bytes))
            .cloned();

        let name = if let Some(existing) = known {
            existing
        } else {
            let ext = extension_for(original_name, mime, gif);
            let prefix = if gif { "gif-" } else { "sticker-" };
            let generated = format!("{prefix}{}.{ext}", uuid::Uuid::new_v4());
            write_atomic(&self.folder.join(&generated), bytes).ok()?;
            generated
        };

        names.retain(|n| n != &name);
        names.insert(0, name.clone());
        for old in names.iter().skip(LIMIT) {
            let _ = fs::remove_file(self.folder.join(old));
        }
        names.truncate(LIMIT);
        let _ = self.save_index(&names);
        Some(name)
    }

    /// Reads one kept file by its filename, rejecting any path separators or traversal.
    pub fn read(&self, file_name: &str) -> Option<(Vec<u8>, StoredSticker)> {
        if !is_safe_file_name(file_name) {
            return None;
        }
        let path = self.folder.join(file_name);
        let bytes = fs::read(&path).ok()?;
        if bytes.is_empty() || bytes.len() > MAX_BYTES {
            return None;
        }
        let meta = StoredSticker { file_name: file_name.to_string(), gif: is_gif(file_name), mime: mime_for_name(file_name), path };
        Some((bytes, meta))
    }

    fn load_index(&self) -> Vec<String> {
        let Ok(raw) = fs::read(self.folder.join(INDEX_FILE)) else { return vec![] };
        serde_json::from_slice(&raw).unwrap_or_default()
    }

    fn save_index(&self, names: &[String]) -> std::io::Result<()> {
        let data = serde_json::to_vec(names).map_err(std::io::Error::other)?;
        write_atomic(&self.folder.join(INDEX_FILE), &data)
    }
}

/// Whether a kept file was sent as a GIF rather than a sticker.
pub fn is_gif(file_name: &str) -> bool {
    file_name.starts_with("gif-")
}

/// MIME type inferred from a kept filename's extension.
pub fn mime_for_name(file_name: &str) -> &'static str {
    match Path::new(file_name).extension().and_then(|e| e.to_str()).map(str::to_ascii_lowercase).as_deref() {
        Some("webp") => "image/webp",
        Some("gif") => "image/gif",
        Some("jpg" | "jpeg") => "image/jpeg",
        Some("mp4") => "video/mp4",
        Some("mov") => "video/quicktime",
        _ => "image/png",
    }
}

/// Fast FNV-1a 64-bit digest for deduplicating identical stickers between sent recents and an open chat.
pub fn content_hash(bytes: &[u8]) -> u64 {
    let mut hash: u64 = 0xcbf29ce484222325;
    for &b in bytes {
        hash ^= u64::from(b);
        hash = hash.wrapping_mul(0x100000001b3);
    }
    hash
}

fn is_safe_file_name(name: &str) -> bool {
    !name.is_empty() && name != INDEX_FILE && !name.contains(['/', '\\']) && !name.contains("..")
}

fn extension_for(original_name: &str, mime: &str, gif: bool) -> &'static str {
    if let Some(ext) = Path::new(original_name).extension().and_then(|e| e.to_str()) {
        match ext.to_ascii_lowercase().as_str() {
            "webp" => return "webp",
            "png" => return "png",
            "jpg" | "jpeg" => return "jpg",
            "gif" => return "gif",
            "mp4" => return "mp4",
            "mov" => return "mov",
            _ => {}
        }
    }
    match mime.split(';').next().unwrap_or_default().trim().to_ascii_lowercase().as_str() {
        "image/webp" => "webp",
        "image/gif" => "gif",
        "image/jpeg" => "jpg",
        "video/mp4" => "mp4",
        "video/quicktime" => "mov",
        "image/png" => "png",
        _ if gif => "gif",
        _ => "png",
    }
}

fn write_atomic(target: &Path, bytes: &[u8]) -> std::io::Result<()> {
    let tmp = target.with_extension(format!("tmp-{}", uuid::Uuid::new_v4().simple()));
    fs::write(&tmp, bytes)?;
    if let Err(err) = fs::rename(&tmp, target) {
        let _ = fs::remove_file(&tmp);
        return Err(err);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    struct TestDir(PathBuf);

    impl TestDir {
        fn new(label: &str) -> Self {
            let dir = std::env::temp_dir().join(format!("nook-stickers-{label}-{}", uuid::Uuid::new_v4().simple()));
            fs::create_dir_all(&dir).unwrap();
            Self(dir)
        }
    }

    impl Drop for TestDir {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn remembers_stickers_and_gifs_newest_first_and_deduplicates() {
        let dir = TestDir::new("order");
        let store = StickerStore::in_dir(dir.0.clone());

        let cat = store.remember(b"WEBP-CAT", "cat.webp", "image/webp", false).unwrap();
        let party = store.remember(b"MP4-PARTY", "GIF.mp4", "video/mp4", true).unwrap();

        let recent = store.recent();
        assert_eq!(recent.len(), 2);
        assert_eq!(recent[0].file_name, party);
        assert!(recent[0].gif);
        assert_eq!(recent[0].mime, "video/mp4");
        assert_eq!(recent[1].file_name, cat);
        assert!(!recent[1].gif);
        assert_eq!(recent[1].mime, "image/webp");

        // Re-sending identical sticker moves it back to the front without duplicating on disk.
        let cat_again = store.remember(b"WEBP-CAT", "other.webp", "image/webp", false).unwrap();
        assert_eq!(cat_again, cat);
        let recent = store.recent();
        assert_eq!(recent.len(), 2);
        assert_eq!(recent[0].file_name, cat);
        assert_eq!(recent[1].file_name, party);
    }

    #[test]
    fn prunes_oldest_entries_beyond_limit_and_rejects_bad_paths() {
        let dir = TestDir::new("prune");
        let store = StickerStore::in_dir(dir.0.clone());

        let first = store.remember(b"item-0", "0.png", "image/png", false).unwrap();
        for i in 1..=LIMIT {
            store.remember(format!("item-{i}").as_bytes(), "s.png", "image/png", false).unwrap();
        }
        let recent = store.recent();
        assert_eq!(recent.len(), LIMIT);
        assert!(!dir.0.join(&first).exists(), "oldest entry should be evicted from disk");

        assert!(store.read("../secret").is_none());
        assert!(store.read("sub/file.png").is_none());
        assert!(store.read(INDEX_FILE).is_none());
        let (bytes, meta) = store.read(&recent[0].file_name).unwrap();
        assert_eq!(bytes, format!("item-{LIMIT}").as_bytes());
        assert_eq!(meta.mime, "image/png");
    }

    #[test]
    fn skips_empty_and_oversized_files() {
        let dir = TestDir::new("bounds");
        let store = StickerStore::in_dir(dir.0.clone());
        assert!(store.remember(b"", "empty.png", "image/png", false).is_none());
        let too_big = vec![0u8; MAX_BYTES + 1];
        assert!(store.remember(&too_big, "huge.gif", "image/gif", true).is_none());
        assert!(store.recent().is_empty());
    }
}
