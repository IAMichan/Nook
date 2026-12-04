//! Front-window capture shortcut (`WindowCapture` + `AppModel+WindowCapture` on the Mac, SV-70):
//! captures the frontmost window's picture and its structured accessibility outline (UI Automation on Windows,
//! AT-SPI on Linux; OCR fallback when accessibility text is unavailable), saves both to `<temp>/NookCaptures`,
//! and delivers them to the active agent session composer or to the Nook chat according to `window_capture_target`.

use base64::Engine as _;
use nook_core::i18n::tr;
use nook_core::services::window_capture::{self, TextSource, WindowCaptureTarget};
use serde::Serialize;
use tauri::{AppHandle, Manager};

use super::Services;

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowCaptureDelivery {
    pub id: String,
    pub target: WindowCaptureTarget,
    pub app: String,
    pub title: String,
    pub name: String,
    pub image_path: String,
    pub text_path: Option<String>,
    pub image_base64: String,
    pub media_type: String,
    pub text: String,
    pub chat_description: String,
    pub source: TextSource,
}

#[derive(Debug, Clone, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WindowCaptureNotice {
    pub level: &'static str,
    pub message: String,
}

/// Emits an error notice to the UI and system notifications for a failed window capture or attach.
pub(crate) fn notify_error(app: &AppHandle, message: String) {
    let services = app.state::<Services>();
    super::emit(app, "window-capture-notice", WindowCaptureNotice { level: "error", message: message.clone() });
    services.platform.system.notify(tr("Leg het voorste venster vast", "Capture the front window"), &message);
}

/// Saves a captured window's PNG + text outline and routes it to the configured composer (`Session` or `Chat`).
pub(crate) fn deliver_captured(app: &AppHandle, captured: nook_core::platform::CapturedWindow) {
    let services = app.state::<Services>();
    let name = window_capture::display_name(&captured.app, &captured.title);
    let doc = (!captured.text.trim().is_empty())
        .then(|| window_capture::document(&captured.app, &captured.title, &captured.text, captured.source));
    let (image_path, text_path) = match window_capture::save_capture_files(&captured.png, doc.as_deref(), &name) {
        Ok(paths) => paths,
        Err(err) => {
            notify_error(app, err.to_string());
            return;
        }
    };

    let prefs = services.prefs();
    let has_session =
        app.try_state::<crate::workspace::WorkspaceState>().is_some_and(|ws| ws.manager.runs().into_iter().any(|r| !r.archived));
    let effective_target = match prefs.window_capture_target {
        WindowCaptureTarget::Session if has_session => WindowCaptureTarget::Session,
        _ => WindowCaptureTarget::Chat,
    };

    let delivery = WindowCaptureDelivery {
        id: uuid::Uuid::new_v4().to_string(),
        target: effective_target,
        app: captured.app,
        title: captured.title,
        name: name.clone(),
        image_path: image_path.to_string_lossy().to_string(),
        text_path: text_path.map(|p| p.to_string_lossy().to_string()),
        image_base64: base64::engine::general_purpose::STANDARD.encode(&captured.png),
        media_type: "image/png".into(),
        text: captured.text.clone(),
        chat_description: window_capture::describe_for_chat(&name, &captured.text),
        source: captured.source,
    };

    *services.window_capture.lock().unwrap_or_else(|e| e.into_inner()) = Some(delivery.clone());

    match effective_target {
        WindowCaptureTarget::Session => {
            crate::platform::desktop_or_main(app, "agents");
        }
        WindowCaptureTarget::Chat => {
            #[cfg(desktop)]
            {
                let show_bar = app.state::<crate::state::AppState>().settings().show_bar;
                if show_bar {
                    crate::platform::desktop::open_bar(app, "chat");
                } else {
                    crate::platform::desktop::show_main(app, "chat");
                }
            }
            #[cfg(not(desktop))]
            crate::platform::desktop_or_main(app, "chat");
        }
    }
    super::emit(app, "window-capture", delivery);
}

/// Captures the front window off the main thread and routes it to the chosen composer.
pub fn capture(app: &AppHandle) {
    let app = app.clone();
    std::thread::spawn(move || {
        let services = app.state::<Services>();
        let captured = match services.platform.screen.capture_front_window() {
            Ok(Some(c)) => c,
            Ok(None) => {
                let message = tr("Er staat geen venster vooraan om vast te leggen.", "There is no window in front to capture.").to_string();
                super::emit(&app, "window-capture-notice", WindowCaptureNotice { level: "warning", message: message.clone() });
                services.platform.system.notify(tr("Leg het voorste venster vast", "Capture the front window"), &message);
                return;
            }
            Err(err) => {
                notify_error(&app, err);
                return;
            }
        };
        deliver_captured(&app, captured);
    });
}

/// Takes any pending front-window capture waiting for the frontend window that just opened or focused.
/// When `target` is given, only a delivery matching that target is taken.
pub fn take(app: &AppHandle, target: Option<WindowCaptureTarget>) -> Option<WindowCaptureDelivery> {
    let services = app.state::<Services>();
    let mut guard = services.window_capture.lock().unwrap_or_else(|e| e.into_inner());
    let matches = match (guard.as_ref(), target) {
        (Some(_), None) => true,
        (Some(d), Some(wanted)) => d.target == wanted,
        (None, _) => false,
    };
    if matches {
        guard.take()
    } else {
        None
    }
}
