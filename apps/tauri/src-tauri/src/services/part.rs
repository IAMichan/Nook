//! Screen region capture (⌥⌘4 on Mac, Alt+Ctrl+4 here): take a screenshot, drag a frame, optionally annotate with
//! arrows, boxes and a pen, then ask Nook, paste into the app you were in, or copy to the clipboard.

use base64::Engine as _;
use serde::Serialize;
use tauri::{AppHandle, Manager};

use super::Services;

/// Maximum decoded size accepted for an annotated PNG sent from the overlay webview (32 MiB).
const MAX_ANNOTATED_BYTES: usize = 32 * 1024 * 1024;

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TargetApp {
    pub name: String,
    pub id: String,
    pub pid: u32,
}

pub struct Pending {
    pub png: Vec<u8>,
    pub width: u32,
    pub height: u32,
    pub target: Option<TargetApp>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PartState {
    pub image: String,
    pub width: u32,
    pub height: u32,
    pub target_app: Option<String>,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Attachment {
    pub media_type: String,
    pub base64: String,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum PartAction {
    Ask,
    Copy,
    Paste,
}

fn resolve_action(action: Option<&str>, copy: bool) -> PartAction {
    match action.map(str::trim) {
        Some("paste") => PartAction::Paste,
        Some("copy") => PartAction::Copy,
        Some("ask") => PartAction::Ask,
        _ if copy => PartAction::Copy,
        _ => PartAction::Ask,
    }
}

fn is_self_app(name: &str, id: &str, pid: u32) -> bool {
    if pid != 0 && pid == std::process::id() {
        return true;
    }
    let name_l = name.trim().to_ascii_lowercase();
    let id_l = id.trim().to_ascii_lowercase();
    name_l == "nook" || id_l == "nook" || id_l == "nook.exe" || id_l.ends_with(".nook")
}

fn decode_annotated_png(raw: &str) -> Result<Vec<u8>, String> {
    let trimmed = raw.trim();
    let b64 = trimmed.strip_prefix("data:image/png;base64,").unwrap_or(trimmed);
    let bytes = base64::engine::general_purpose::STANDARD.decode(b64).map_err(|e| format!("Invalid annotated image data: {e}"))?;
    if bytes.is_empty() || bytes.len() > MAX_ANNOTATED_BYTES {
        return Err("Annotated image size is out of bounds.".into());
    }
    let img = image::load_from_memory(&bytes).map_err(|e| format!("Invalid annotated image: {e}"))?;
    if img.width() < 4 || img.height() < 4 {
        return Err("Selection is too small.".into());
    }
    Ok(bytes)
}

/// Captures the screen, remembers the frontmost non-Nook app for Paste, and opens the region overlay.
pub fn begin(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || {
        let services = app.state::<Services>();
        // Capture the frontmost app before hiding Nook's bar so "Paste in {app}" targets where the user was.
        let target = services.platform.screen.active_app().and_then(|front| {
            let name = front.name.trim().to_string();
            if name.is_empty() || is_self_app(&name, &front.id, front.pid) {
                None
            } else {
                Some(TargetApp { name, id: front.id, pid: front.pid })
            }
        });
        // Keep the bar out of the screenshot.
        #[cfg(desktop)]
        if let Some(bar) = app.get_webview_window(crate::platform::desktop::BAR) {
            let _ = bar.hide();
            std::thread::sleep(std::time::Duration::from_millis(150));
        }
        let capture = services.platform.screen.capture_screen();
        #[cfg(desktop)]
        if let Some(bar) = app.get_webview_window(crate::platform::desktop::BAR) {
            let _ = bar.show();
        }
        match capture {
            Ok(capture) => {
                let (w, h) = (capture.width as f64, capture.height as f64);
                *services.part.lock().unwrap_or_else(|e| e.into_inner()) =
                    Some(Pending { png: capture.png, width: capture.width, height: capture.height, target });
                #[cfg(desktop)]
                if let Err(e) = super::windows::open_part(&app, w, h) {
                    log::warn!("Screen region overlay: {e}");
                }
            }
            Err(e) => {
                services.platform.system.notify("Nook", &e);
            }
        }
    });
}

/// The captured screen image as a PNG data URL.
pub fn image(app: &AppHandle) -> Option<String> {
    let services = app.state::<Services>();
    let guard = services.part.lock().unwrap_or_else(|e| e.into_inner());
    guard.as_ref().map(|p| format!("data:image/png;base64,{}", base64::engine::general_purpose::STANDARD.encode(&p.png)))
}

/// The captured screen image along with native dimensions and the target app name (for "Paste in {app}").
pub fn state(app: &AppHandle) -> Option<PartState> {
    let services = app.state::<Services>();
    let guard = services.part.lock().unwrap_or_else(|e| e.into_inner());
    guard.as_ref().map(|p| PartState {
        image: format!("data:image/png;base64,{}", base64::engine::general_purpose::STANDARD.encode(&p.png)),
        width: p.width,
        height: p.height,
        target_app: p.target.as_ref().map(|t| t.name.clone()),
    })
}

/// Finishes the screen region capture: crops the normalized rect (or uses the annotated PNG), closes the overlay,
/// and either asks Nook, copies to clipboard, or pastes into the app that was in front.
pub fn finish(
    app: &AppHandle,
    x: f64,
    y: f64,
    w: f64,
    h: f64,
    copy: bool,
    action: Option<String>,
    annotated_png: Option<String>,
) -> Result<(), String> {
    let services = app.state::<Services>();
    let pending = services.part.lock().unwrap_or_else(|e| e.into_inner()).take().ok_or("No pending screen capture.")?;
    #[cfg(desktop)]
    super::windows::close_part(app);

    let png = if let Some(raw) = annotated_png.as_deref().filter(|s| !s.trim().is_empty()) {
        decode_annotated_png(raw)?
    } else {
        let image = image::load_from_memory(&pending.png).map_err(|e| e.to_string())?;
        let clamp = |v: f64| v.clamp(0.0, 1.0);
        let (px, py) = ((clamp(x) * pending.width as f64) as u32, (clamp(y) * pending.height as f64) as u32);
        let pw = ((clamp(w) * pending.width as f64) as u32).min(pending.width - px).max(1);
        let ph = ((clamp(h) * pending.height as f64) as u32).min(pending.height - py).max(1);
        if pw < 4 || ph < 4 {
            return Err("Selection is too small.".into());
        }
        let crop = image.crop_imm(px, py, pw, ph);
        let mut out = std::io::Cursor::new(Vec::new());
        crop.write_to(&mut out, image::ImageFormat::Png).map_err(|e| e.to_string())?;
        out.into_inner()
    };

    match resolve_action(action.as_deref(), copy) {
        PartAction::Copy => services.platform.system.copy_image(&png),
        PartAction::Paste => {
            let system = services.platform.system.clone();
            let target = pending.target;
            std::thread::spawn(move || {
                // Allow the fullscreen overlay window to fully close before refocusing and pasting.
                std::thread::sleep(std::time::Duration::from_millis(80));
                let pid = target.as_ref().map(|t| t.pid);
                let name = target.as_ref().map(|t| t.name.as_str());
                match system.paste_image(&png, pid, name) {
                    Ok(true) => {}
                    Ok(false) => system.notify("Nook", "Copied to clipboard — press Ctrl+V to paste."),
                    Err(e) => system.notify("Nook", &e),
                }
            });
            Ok(())
        }
        PartAction::Ask => {
            let attachment = Attachment { media_type: "image/png".into(), base64: base64::engine::general_purpose::STANDARD.encode(&png) };
            // The bar's composer picks up the attachment (the main window leaves it alone).
            super::emit(app, "attach-image", attachment);
            #[cfg(desktop)]
            crate::platform::desktop::open_bar(app, "chat");
            Ok(())
        }
    }
}

pub fn cancel(app: &AppHandle) {
    app.state::<Services>().part.lock().unwrap_or_else(|e| e.into_inner()).take();
    #[cfg(desktop)]
    super::windows::close_part(app);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn resolve_action_prefers_explicit_action_over_legacy_copy_flag() {
        assert_eq!(resolve_action(Some("paste"), false), PartAction::Paste);
        assert_eq!(resolve_action(Some("copy"), false), PartAction::Copy);
        assert_eq!(resolve_action(Some("ask"), true), PartAction::Ask);
        assert_eq!(resolve_action(None, true), PartAction::Copy);
        assert_eq!(resolve_action(None, false), PartAction::Ask);
    }

    #[test]
    fn is_self_app_filters_nook_and_keeps_other_apps() {
        assert!(is_self_app("Nook", "nook.exe", 999));
        assert!(is_self_app("Any", "com.nook", std::process::id()));
        assert!(!is_self_app("Visual Studio Code", "Code.exe", std::process::id().wrapping_add(1)));
    }

    #[test]
    fn decode_annotated_png_strips_data_url_and_validates_image() {
        let img = image::RgbaImage::from_pixel(8, 8, image::Rgba([255, 0, 0, 255]));
        let mut png = std::io::Cursor::new(Vec::new());
        img.write_to(&mut png, image::ImageFormat::Png).unwrap();
        let data_url = format!("data:image/png;base64,{}", base64::engine::general_purpose::STANDARD.encode(png.into_inner()));
        let decoded = decode_annotated_png(&data_url).unwrap();
        assert!(!decoded.is_empty());
        assert!(decode_annotated_png("not-valid-base64!!!").is_err());
    }
}
