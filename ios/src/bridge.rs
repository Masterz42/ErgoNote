//! Rust <-> Objective-C bridge for iPadOS / iOS (`ErgoNoteBridge.m`).
//!
//! Only the small `unsafe` FFI boundaries use `#[allow(unsafe_code)]`; pure parsing helpers
//! live at the top of the module so they run under the workspace host unit test suite.

use std::path::PathBuf;

/// Async platform callback events queued from UIKit/AVFoundation for the next egui frame.
#[cfg_attr(not(target_os = "ios"), allow(dead_code))]
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum BridgeEvent {
    FilePicked(Option<PathBuf>),
    FileSaved { ok: bool, name: String },
    TtsDone,
    HardwareKey { key_code: u16, modifiers: u8, pressed: bool },
}

/// Decodes an Objective-C `UIKeyboardHIDUsage` bridge code and modifier bitmask into an `egui::Event`.
#[cfg_attr(not(target_os = "ios"), allow(dead_code))]
pub fn hardware_key_to_egui(key_code: u16, modifiers: u8, pressed: bool) -> Option<egui::Event> {
    let key = match key_code {
        1 => egui::Key::ArrowLeft,
        2 => egui::Key::ArrowRight,
        3 => egui::Key::ArrowUp,
        4 => egui::Key::ArrowDown,
        5 => egui::Key::Escape,
        6 => egui::Key::Tab,
        7 => egui::Key::Delete,
        8 => egui::Key::Home,
        9 => egui::Key::End,
        10 => egui::Key::PageUp,
        11 => egui::Key::PageDown,
        12 => egui::Key::Enter,
        101 => egui::Key::A,
        102 => egui::Key::C,
        103 => egui::Key::V,
        104 => egui::Key::X,
        105 => egui::Key::Z,
        106 => egui::Key::Y,
        107 => egui::Key::S,
        108 => egui::Key::F,
        _ => return None,
    };
    let shift = (modifiers & (1 << 0)) != 0;
    let ctrl = (modifiers & (1 << 1)) != 0;
    let alt = (modifiers & (1 << 2)) != 0;
    let mac_cmd = (modifiers & (1 << 3)) != 0;
    Some(egui::Event::Key {
        key,
        physical_key: Some(key),
        pressed,
        repeat: false,
        modifiers: egui::Modifiers { alt, ctrl, shift, mac_cmd, command: ctrl || mac_cmd },
    })
}

/// Reads width and height from a PNG `IHDR` chunk without pulling an extra decoder crate.
#[cfg_attr(not(target_os = "ios"), allow(dead_code))]
pub fn png_dimensions(bytes: &[u8]) -> Option<(u32, u32)> {
    const PNG_SIG: &[u8; 8] = b"\x89PNG\r\n\x1a\n";
    if bytes.len() < 24 || &bytes[0..8] != PNG_SIG || &bytes[12..16] != b"IHDR" {
        return None;
    }
    let w = u32::from_be_bytes([bytes[16], bytes[17], bytes[18], bytes[19]]);
    let h = u32::from_be_bytes([bytes[20], bytes[21], bytes[22], bytes[23]]);
    (w > 0 && h > 0).then_some((w, h))
}

/// Parses `w\th` + `x0\ty0\tx1\ty1\ttext` rows returned by `ergonote_ios_ocr_image`.
#[cfg_attr(not(target_os = "ios"), allow(dead_code))]
pub fn parse_vision_ocr_tsv(tsv: &str) -> Option<(f32, f32, Vec<(f32, f32, f32, f32, String)>)> {
    let mut lines = tsv.lines();
    let header = lines.next()?;
    let (w_s, h_s) = header.split_once('\t')?;
    let img_w = w_s.trim().parse::<f32>().ok()?;
    let img_h = h_s.trim().parse::<f32>().ok()?;
    if !img_w.is_finite() || !img_h.is_finite() || img_w < 4.0 || img_h < 4.0 {
        return None;
    }
    let mut raw = Vec::new();
    for line in lines {
        let mut cols = line.splitn(5, '\t');
        let (Some(x0_s), Some(y0_s), Some(x1_s), Some(y1_s), Some(txt)) = (cols.next(), cols.next(), cols.next(), cols.next(), cols.next()) else {
            continue;
        };
        let (Ok(x0), Ok(y0), Ok(x1), Ok(y1)) =
            (x0_s.trim().parse::<f32>(), y0_s.trim().parse::<f32>(), x1_s.trim().parse::<f32>(), y1_s.trim().parse::<f32>())
        else {
            continue;
        };
        let clean = txt.trim();
        if !clean.is_empty() && x1 > x0 && y1 > y0 {
            raw.push((x0, y0, x1, y1, clean.to_string()));
        }
    }
    (!raw.is_empty()).then_some((img_w, img_h, raw))
}

#[cfg(target_os = "ios")]
mod ios_native {
    use super::{BridgeEvent, parse_vision_ocr_tsv, png_dimensions};
    use ergonote_ui_egui::clipboard::{Board, Picture};
    use ergonote_ui_egui::ocr::{OcrDocument, document_from_lines};
    use std::collections::VecDeque;
    use std::ffi::{CStr, CString, c_char, c_void};
    use std::path::{Path, PathBuf};
    use std::sync::{Mutex, OnceLock};

    static EVENTS: Mutex<VecDeque<BridgeEvent>> = Mutex::new(VecDeque::new());
    static REPAINT_CTX: OnceLock<egui::Context> = OnceLock::new();

    #[allow(unsafe_code)]
    unsafe extern "C" {
        fn ergonote_ios_init_bridge();
        fn ergonote_ios_get_insets(left: *mut f32, top: *mut f32, right: *mut f32, bottom: *mut f32);
        fn ergonote_ios_open_url(url: *const c_char);
        fn ergonote_ios_pick_file(mime: *const c_char);
        fn ergonote_ios_print_html(title: *const c_char, path: *const c_char);
        fn ergonote_ios_share_or_save_file(path: *const c_char, name: *const c_char);
        fn ergonote_ios_tts_speak(text: *const c_char, locale: *const c_char, rate: f32);
        fn ergonote_ios_tts_stop();
        fn ergonote_ios_ocr_image(bytes: *const u8, len: usize) -> *mut c_char;
        fn ergonote_ios_clipboard_get_text() -> *mut c_char;
        fn ergonote_ios_clipboard_get_html() -> *mut c_char;
        fn ergonote_ios_clipboard_has_image() -> bool;
        fn ergonote_ios_clipboard_get_png(out_len: *mut usize) -> *mut u8;
        fn ergonote_ios_clipboard_set_text(text: *const c_char);
        fn ergonote_ios_clipboard_set_html(html: *const c_char, text: *const c_char);
        fn ergonote_ios_free_mem(ptr: *mut c_void);
    }

    pub fn set_repaint_ctx(ctx: egui::Context) {
        let _ = REPAINT_CTX.set(ctx);
    }

    fn request_repaint() {
        if let Some(ctx) = REPAINT_CTX.get() {
            ctx.request_repaint();
        }
    }

    fn push_event(ev: BridgeEvent) {
        if let Ok(mut queue) = EVENTS.lock() {
            queue.push_back(ev);
        }
        request_repaint();
    }

    pub fn take_events() -> Vec<BridgeEvent> {
        let Ok(mut queue) = EVENTS.lock() else {
            return Vec::new();
        };
        queue.drain(..).collect()
    }

    #[allow(unsafe_code)]
    fn cstr_to_string_and_free(ptr: *mut c_char) -> Option<String> {
        if ptr.is_null() {
            return None;
        }
        let s = unsafe { CStr::from_ptr(ptr) }.to_string_lossy().into_owned();
        unsafe { ergonote_ios_free_mem(ptr.cast::<c_void>()) };
        Some(s)
    }

    #[allow(unsafe_code)]
    #[unsafe(no_mangle)]
    pub extern "C" fn ergonote_ios_on_file_picked(path_or_null: *const c_char) {
        let picked = if path_or_null.is_null() {
            None
        } else {
            let s = unsafe { CStr::from_ptr(path_or_null) }.to_string_lossy().into_owned();
            (!s.is_empty()).then(|| PathBuf::from(s))
        };
        push_event(BridgeEvent::FilePicked(picked));
    }

    #[allow(unsafe_code)]
    #[unsafe(no_mangle)]
    pub extern "C" fn ergonote_ios_on_file_saved(ok: bool, name: *const c_char) {
        let label = if name.is_null() { String::new() } else { unsafe { CStr::from_ptr(name) }.to_string_lossy().into_owned() };
        push_event(BridgeEvent::FileSaved { ok, name: label });
    }

    #[allow(unsafe_code)]
    #[unsafe(no_mangle)]
    pub extern "C" fn ergonote_ios_on_tts_done() {
        push_event(BridgeEvent::TtsDone);
    }

    #[allow(unsafe_code)]
    #[unsafe(no_mangle)]
    pub extern "C" fn ergonote_ios_on_hardware_key(key_code: u16, modifiers: u8, pressed: bool) {
        push_event(BridgeEvent::HardwareKey { key_code, modifiers, pressed });
    }

    #[allow(unsafe_code)]
    #[unsafe(no_mangle)]
    pub extern "C" fn ergonote_ios_request_repaint() {
        request_repaint();
    }

    #[allow(unsafe_code)]
    pub fn init_bridge() {
        unsafe { ergonote_ios_init_bridge() };
    }

    #[allow(unsafe_code)]
    pub fn safe_area_insets() -> (f32, f32, f32, f32) {
        let (mut l, mut t, mut r, mut b) = (0.0f32, 0.0f32, 0.0f32, 0.0f32);
        unsafe { ergonote_ios_get_insets(&mut l, &mut t, &mut r, &mut b) };
        (l.max(0.0), t.max(0.0), r.max(0.0), b.max(0.0))
    }

    #[allow(unsafe_code)]
    pub fn open_external_url(url: &str) {
        if let Ok(c) = CString::new(url) {
            unsafe { ergonote_ios_open_url(c.as_ptr()) };
        }
    }

    #[allow(unsafe_code)]
    pub fn open_file_picker(mime: &str) {
        if let Ok(c) = CString::new(mime) {
            unsafe { ergonote_ios_pick_file(c.as_ptr()) };
        }
    }

    #[allow(unsafe_code)]
    pub fn print_html(title: &str, path: &Path) {
        if let (Ok(t), Ok(p)) = (CString::new(title), CString::new(path.to_string_lossy().as_ref())) {
            unsafe { ergonote_ios_print_html(t.as_ptr(), p.as_ptr()) };
        }
    }

    #[allow(unsafe_code)]
    pub fn share_or_save_file(path: &Path, name: &str) {
        if let (Ok(p), Ok(n)) = (CString::new(path.to_string_lossy().as_ref()), CString::new(name)) {
            unsafe { ergonote_ios_share_or_save_file(p.as_ptr(), n.as_ptr()) };
        }
    }

    #[allow(unsafe_code)]
    pub fn speak_tts(text: &str, locale: &str, rate: f32) {
        if let (Ok(t), Ok(l)) = (CString::new(text), CString::new(locale)) {
            unsafe { ergonote_ios_tts_speak(t.as_ptr(), l.as_ptr(), rate) };
        }
    }

    #[allow(unsafe_code)]
    pub fn stop_tts() {
        unsafe { ergonote_ios_tts_stop() };
    }

    #[allow(unsafe_code)]
    pub fn run_vision_ocr(bytes: &[u8]) -> Result<OcrDocument, String> {
        let ptr = unsafe { ergonote_ios_ocr_image(bytes.as_ptr(), bytes.len()) };
        let Some(tsv) = cstr_to_string_and_free(ptr) else {
            return Err("Apple Vision n'a detecte aucun texte sur cette image.".to_string());
        };
        let Some((w, h, lines)) = parse_vision_ocr_tsv(&tsv) else {
            return Err("Resultat Apple Vision vide ou invalide.".to_string());
        };
        document_from_lines("Apple Vision", w, h, lines)
    }

    /// System clipboard backed by `UIPasteboard.generalPasteboard`.
    pub struct IosClipboard;

    impl Board for IosClipboard {
        #[allow(unsafe_code)]
        fn text(&mut self) -> Option<String> {
            cstr_to_string_and_free(unsafe { ergonote_ios_clipboard_get_text() })
        }

        #[allow(unsafe_code)]
        fn html(&mut self) -> Option<String> {
            cstr_to_string_and_free(unsafe { ergonote_ios_clipboard_get_html() })
        }

        #[allow(unsafe_code)]
        fn picture(&mut self) -> Option<Picture> {
            let mut len = 0usize;
            let ptr = unsafe { ergonote_ios_clipboard_get_png(&mut len) };
            if ptr.is_null() || len == 0 {
                return None;
            }
            let png = unsafe { std::slice::from_raw_parts(ptr, len) }.to_vec();
            unsafe { ergonote_ios_free_mem(ptr.cast::<c_void>()) };
            let (width, height) = png_dimensions(&png)?;
            Some(Picture { png, width, height })
        }

        #[allow(unsafe_code)]
        fn has_picture(&mut self) -> bool {
            unsafe { ergonote_ios_clipboard_has_image() }
        }

        #[allow(unsafe_code)]
        fn set_text(&mut self, text: &str) -> Result<(), String> {
            let c = CString::new(text).map_err(|e| e.to_string())?;
            unsafe { ergonote_ios_clipboard_set_text(c.as_ptr()) };
            Ok(())
        }

        #[allow(unsafe_code)]
        fn set_html(&mut self, html: &str, text: &str) -> Result<(), String> {
            let h = CString::new(html).map_err(|e| e.to_string())?;
            let t = CString::new(text).map_err(|e| e.to_string())?;
            unsafe { ergonote_ios_clipboard_set_html(h.as_ptr(), t.as_ptr()) };
            Ok(())
        }
    }
}

#[cfg(target_os = "ios")]
pub use ios_native::*;
