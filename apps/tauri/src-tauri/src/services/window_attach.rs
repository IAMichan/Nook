//! Drag-the-orb window attach (`WindowAttach` on the Mac, SV-71): hold Alt and drag Nook's orb/bar onto any other
//! window. A transparent, click-through floating halo highlights the window underneath (~15 fps lookup), and letting
//! go captures that window's screenshot + accessibility/OCR text through the shared `window_capture` pipeline.

use std::sync::Mutex;
use std::time::{Duration, Instant};

use nook_core::i18n::trf;
use nook_core::platform::{ScreenRect, WindowTarget};
use nook_core::services::window_capture;
use tauri::{AppHandle, Manager};

use super::Services;

/// Window label for the transparent floating halo overlay.
pub const HALO: &str = "window-halo";
/// Listing desktop windows is not free: look up about 15 times a second during a drag (matching macOS `1.0 / 15`).
const LOOKUP_INTERVAL: Duration = Duration::from_millis(66);
/// Halo ring outset around the target window's frame (matching `insetBy(dx: -4, dy: -4)` on macOS).
const HALO_INSET: f64 = 4.0;

#[derive(Default)]
struct AttachSession {
    dragging: bool,
    last_lookup: Option<Instant>,
    target: Option<WindowTarget>,
}

#[derive(Default)]
pub struct WindowAttachState {
    inner: Mutex<AttachSession>,
}

/// Called as the user drags Nook with Alt held. Throttled to ~15 fps; updates the floating halo around the hovered
/// non-Nook window and returns the current target.
pub fn drag_moved(app: &AppHandle, screen_x: f64, screen_y: f64) -> Option<WindowTarget> {
    let services = app.state::<Services>();
    {
        let mut session = services.window_attach.inner.lock().unwrap_or_else(|e| e.into_inner());
        session.dragging = true;
        if let Some(last) = session.last_lookup {
            if last.elapsed() < LOOKUP_INTERVAL {
                return session.target.clone();
            }
        }
        session.last_lookup = Some(Instant::now());
    }

    let (x, y) = services.platform.screen.cursor_position().unwrap_or((screen_x, screen_y));
    let found = services.platform.screen.window_at(x, y);

    let changed = {
        let mut session = services.window_attach.inner.lock().unwrap_or_else(|e| e.into_inner());
        if !session.dragging {
            return None;
        }
        if session.target == found {
            false
        } else {
            session.target = found.clone();
            true
        }
    };

    if changed {
        match &found {
            Some(target) => show_halo(app, target.bounds),
            None => hide_halo(app),
        }
    }
    found
}

/// Called when the user releases the mouse at the end of an Alt-drag: hides the halo, performs a final lookup at the
/// drop point, and captures & delivers that window off the main thread.
pub fn drag_ended(app: &AppHandle, screen_x: f64, screen_y: f64) {
    let services = app.state::<Services>();
    let was_dragging = {
        let mut session = services.window_attach.inner.lock().unwrap_or_else(|e| e.into_inner());
        let dragging = session.dragging;
        session.dragging = false;
        session.last_lookup = None;
        session.target = None;
        dragging
    };
    hide_halo(app);
    if !was_dragging {
        return;
    }

    let (x, y) = services.platform.screen.cursor_position().unwrap_or((screen_x, screen_y));
    let Some(target) = services.platform.screen.window_at(x, y) else {
        return;
    };

    let app = app.clone();
    std::thread::spawn(move || {
        let services = app.state::<Services>();
        match services.platform.screen.capture_window_by_id(&target.id) {
            Ok(Some(captured)) => super::window_capture::deliver_captured(&app, captured),
            Ok(None) => {
                let label = window_capture::display_name(&target.app, &target.title);
                let message = trf("Kon {app} niet vastleggen.", "Could not capture {app}.", &[("app", &label)]);
                super::window_capture::notify_error(&app, message);
            }
            Err(err) => super::window_capture::notify_error(&app, err),
        }
    });
}

/// Cancels an active attach drag (e.g. Escape or pointer cancel) and hides the halo without capturing.
pub fn drag_cancelled(app: &AppHandle) {
    let services = app.state::<Services>();
    {
        let mut session = services.window_attach.inner.lock().unwrap_or_else(|e| e.into_inner());
        session.dragging = false;
        session.last_lookup = None;
        session.target = None;
    }
    hide_halo(app);
}

#[cfg(desktop)]
fn ensure_halo(app: &AppHandle) -> Option<tauri::WebviewWindow> {
    if let Some(window) = app.get_webview_window(HALO) {
        return Some(window);
    }
    let window = tauri::WebviewWindowBuilder::new(app, HALO, tauri::WebviewUrl::App("index.html#halo".into()))
        .title("Nook")
        .inner_size(200.0, 200.0)
        .decorations(false)
        .transparent(true)
        .shadow(false)
        .resizable(false)
        .always_on_top(true)
        .skip_taskbar(true)
        .focused(false)
        .visible(false)
        .build()
        .ok()?;
    let _ = window.set_ignore_cursor_events(true);
    #[cfg(target_os = "windows")]
    if let Ok(hwnd) = window.hwnd() {
        app.state::<Services>().platform.text_input.prepare_overlay(hwnd.0 as isize);
    }
    Some(window)
}

#[cfg(desktop)]
fn show_halo(app: &AppHandle, bounds: ScreenRect) {
    use tauri::Emitter;
    let Some(window) = ensure_halo(app) else { return };
    let scale = window.scale_factor().unwrap_or(1.0);
    let rect = window_capture::halo_bounds(bounds, HALO_INSET * scale);
    let _ = window.emit("window-halo", serde_json::json!({ "active": true }));
    #[cfg(target_os = "windows")]
    {
        if let Ok(hwnd) = window.hwnd() {
            app.state::<Services>().platform.text_input.place_overlay(hwnd.0 as isize, Some(rect));
            return;
        }
    }
    let _ = window.set_position(tauri::PhysicalPosition::new(rect.x.round() as i32, rect.y.round() as i32));
    let _ = window.set_size(tauri::PhysicalSize::new(rect.width.round().max(1.0) as u32, rect.height.round().max(1.0) as u32));
    let _ = window.show();
}

#[cfg(desktop)]
fn hide_halo(app: &AppHandle) {
    use tauri::Emitter;
    let Some(window) = app.get_webview_window(HALO) else { return };
    let _ = window.emit("window-halo", serde_json::json!({ "active": false }));
    #[cfg(target_os = "windows")]
    {
        if let Ok(hwnd) = window.hwnd() {
            app.state::<Services>().platform.text_input.place_overlay(hwnd.0 as isize, None);
            return;
        }
    }
    let _ = window.hide();
}

#[cfg(not(desktop))]
fn show_halo(_app: &AppHandle, _bounds: ScreenRect) {}

#[cfg(not(desktop))]
fn hide_halo(_app: &AppHandle) {}
