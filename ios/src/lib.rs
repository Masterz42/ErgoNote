#![deny(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unimplemented, clippy::todo, clippy::unreachable)]
//! ErgoNote for iOS and iPadOS.
//!
//! `main.m` inside `ios/ErgoNote.xcodeproj` calls [`ergonote_ios_main`], which prepares the
//! iOS sandbox directories, initializes `ErgoNoteBridge.m`, configures local notebooks and
//! settings, and runs the same egui application through `eframe` + Metal (`wgpu`).

mod bridge;

use std::path::{Path, PathBuf};

/// Where ErgoNote keeps notebooks, settings, and caches inside the iOS app sandbox.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct Layout {
    /// Visible in the iPadOS Files app (`UIFileSharingEnabled = true`).
    pub notebooks: PathBuf,
    /// Persistent app settings inside `Library/Application Support`.
    pub settings: PathBuf,
    /// Cached OCR assets and temporary pages inside `Library/Caches`.
    pub ocr_cache: PathBuf,
    /// Temporary scratch directory for exports and picked documents.
    pub app_data: PathBuf,
}

/// Computes sandbox paths from `HOME` without touching the filesystem.
pub fn layout(home: &Path) -> Layout {
    Layout {
        notebooks: home.join("Documents").join("Notebooks"),
        settings: home.join("Library").join("Application Support").join("ErgoNote").join("settings.toml"),
        ocr_cache: home.join("Library").join("Caches").join("ErgoNote").join("ocr_cache"),
        app_data: home.join("Library").join("Caches").join("ErgoNote"),
    }
}

/// On iOS/iPadOS, `winit`'s `handle_insert_text` turns Return into `Event::Text("\n")` instead of
/// `Key::Enter`. Converts lone newline text events into newline/Enter triggers without dropping
/// multi-character pasted text. Returns how many single newlines were converted.
pub fn take_ios_newline_events(events: &mut Vec<egui::Event>) -> usize {
    let mut enters = 0usize;
    events.retain(|ev| {
        if let egui::Event::Text(text) = ev
            && (text == "\n" || text == "\r" || text == "\r\n")
        {
            enters += 1;
            return false;
        }
        true
    });
    enters
}

#[cfg(target_os = "ios")]
struct Shell {
    app: ergonote_ui_egui::ErgoNoteApp,
    app_data: PathBuf,
    focused: bool,
    export_seq: u64,
}

#[cfg(target_os = "ios")]
fn push_key(events: &mut Vec<egui::Event>, key: egui::Key) {
    for pressed in [true, false] {
        events.push(egui::Event::Key { key, physical_key: Some(key), pressed, repeat: false, modifiers: egui::Modifiers::NONE });
    }
}

#[cfg(target_os = "ios")]
impl eframe::App for Shell {
    fn raw_input_hook(&mut self, ctx: &egui::Context, raw_input: &mut egui::RawInput) {
        let (left, top, right, bottom) = bridge::safe_area_insets();
        if left > 0.0 || top > 0.0 || right > 0.0 || bottom > 0.0 {
            let margin = egui::epaint::MarginF32 { left, right, top, bottom };
            raw_input.safe_area_insets = Some(egui::SafeAreaInsets(margin));
        }

        for event in bridge::take_events() {
            match event {
                bridge::BridgeEvent::FilePicked(path) => self.app.complete_android_pick(path),
                bridge::BridgeEvent::FileSaved { ok, name } => self.app.notify_android_save_result(ok, &name),
                bridge::BridgeEvent::TtsDone => self.app.mark_tts_done(),
                bridge::BridgeEvent::HardwareKey { key_code, modifiers, pressed } => {
                    if key_code == 12 && modifiers == 0 {
                        if pressed && !self.app.apply_ime_enter(ctx) {
                            push_key(&mut raw_input.events, egui::Key::Enter);
                        }
                    } else if let Some(ev) = bridge::hardware_key_to_egui(key_code, modifiers, pressed) {
                        raw_input.events.push(ev);
                    }
                }
            }
        }

        let enters = take_ios_newline_events(&mut raw_input.events);
        for _ in 0..enters {
            if !self.app.apply_ime_enter(ctx) {
                push_key(&mut raw_input.events, egui::Key::Enter);
            }
        }
        raw_input.events.extend(self.app.take_events());
    }

    fn ui(&mut self, ui: &mut egui::Ui, _frame: &mut eframe::Frame) {
        let ctx = ui.ctx().clone();
        let focused = ctx.input(|i| i.focused);
        if self.focused && !focused {
            self.app.save_page_now();
        }
        self.focused = focused;

        self.app.show(ui);

        for download in self.app.take_file_downloads() {
            let tmp_dir = self.app_data.join("export_tmp");
            if let Err(err) = std::fs::create_dir_all(&tmp_dir) {
                log::error!("cannot create {}: {err}", tmp_dir.display());
                continue;
            }
            self.export_seq = self.export_seq.saturating_add(1);
            let safe_leaf: String =
                download.name.chars().map(|c| if c.is_ascii_alphanumeric() || matches!(c, '.' | '-' | '_') { c } else { '_' }).collect();
            let tmp_path = tmp_dir.join(format!("{}_{}", self.export_seq, safe_leaf));
            if let Err(err) = std::fs::write(&tmp_path, &download.bytes) {
                log::error!("cannot write {}: {err}", tmp_path.display());
                continue;
            }
            match download.mime {
                "application/x-ergonote-print-pdf" => bridge::print_html(&download.name, &tmp_path),
                _ => bridge::share_or_save_file(&tmp_path, &download.name),
            }
        }

        if let Some(mime) = self.app.take_android_pick_request() {
            bridge::open_file_picker(&mime);
        }
        if let Some(text) = self.app.take_speech_request() {
            let (locale, rate) = self.app.speech_locale_and_rate();
            bridge::speak_tts(&text, locale, rate);
        }
        if let Some(cmd) = self.app.take_speech_cmd()
            && matches!(cmd, "stop" | "pause")
        {
            bridge::stop_tts();
        }
    }

    fn on_exit(&mut self) {
        self.app.save_page_now();
    }
}

#[cfg(target_os = "ios")]
fn run() -> Result<(), String> {
    if let Ok(offset) = time::UtcOffset::current_local_offset() {
        ergonote_model::time::set_local_offset(offset.whole_seconds());
    }
    bridge::init_bridge();

    let home = std::env::var_os("HOME").map(PathBuf::from).ok_or_else(|| "HOME is not set in iOS sandbox".to_string())?;
    let paths = layout(&home);
    ergonote_ui_egui::ocr::set_cache_dir(paths.ocr_cache.clone());
    ergonote_ui_egui::ocr::set_native_ocr(bridge::run_vision_ocr);
    std::fs::create_dir_all(&paths.notebooks).map_err(|e| format!("cannot create {}: {e}", paths.notebooks.display()))?;
    std::fs::create_dir_all(&paths.app_data).map_err(|e| format!("cannot create {}: {e}", paths.app_data.display()))?;
    if let Some(parent) = paths.settings.parent() {
        std::fs::create_dir_all(parent).map_err(|e| format!("cannot create {}: {e}", parent.display()))?;
    }

    let settings = ergonote_store::Settings::at(&paths.settings);
    if settings.get("ui_language").is_none() {
        let _ = settings.set("ui_language", "fr");
    }
    if settings.get("privacy_welcome_seen").is_none() {
        let _ = settings.set("privacy_welcome_seen", "true");
    }

    let root = ergonote_store::settings::configured_notebooks_dir(&settings).filter(|p| p.is_dir()).unwrap_or_else(|| paths.notebooks.clone());
    let mut session = ergonote_engine::Session::new(&root, settings).map_err(|e| format!("cannot open {}: {e}", root.display()))?;
    let initial_page = if session.tree().is_empty() { ergonote_engine::sample::create_school_binder(&mut session).ok() } else { None };

    let app_data = paths.app_data.clone();
    let options = eframe::NativeOptions::default();
    eframe::run_native(
        "ErgoNote",
        options,
        Box::new(move |cc| {
            bridge::set_repaint_ctx(cc.egui_ctx.clone());
            let mut app = ergonote_ui_egui::ErgoNoteApp::new(session)
                .with_simple_mobile(false)
                .with_url_opener(bridge::open_external_url)
                .with_clipboard(Box::new(bridge::IosClipboard));
            app.enable_file_downloads();
            app.expand_all();
            if let Some(page) = initial_page.as_ref() {
                app.open_path(&page.to_string_lossy());
            }
            Ok(Box::new(Shell { app, app_data, focused: true, export_seq: 0 }))
        }),
    )
    .map_err(|e| format!("eframe failed: {e}"))
}

/// Entry point called by `ios/App/main.m`.
#[cfg(target_os = "ios")]
#[allow(unsafe_code)]
#[unsafe(no_mangle)]
pub extern "C" fn ergonote_ios_main() {
    if let Err(err) = run() {
        log::error!("ErgoNote iOS startup failed: {err}");
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::bridge::{hardware_key_to_egui, parse_vision_ocr_tsv, png_dimensions};

    #[test]
    fn layout_uses_ios_sandbox_directories() {
        let paths = layout(Path::new("/var/mobile/Containers/Data/Application/1234"));
        assert_eq!(paths.notebooks, PathBuf::from("/var/mobile/Containers/Data/Application/1234/Documents/Notebooks"));
        assert_eq!(paths.settings, PathBuf::from("/var/mobile/Containers/Data/Application/1234/Library/Application Support/ErgoNote/settings.toml"));
        assert_eq!(paths.ocr_cache, PathBuf::from("/var/mobile/Containers/Data/Application/1234/Library/Caches/ErgoNote/ocr_cache"));
        assert_eq!(paths.app_data, PathBuf::from("/var/mobile/Containers/Data/Application/1234/Library/Caches/ErgoNote"));
    }

    #[test]
    fn converts_single_ios_newlines_without_touching_regular_text() {
        let mut events = vec![
            egui::Event::Text("bonjour".into()),
            egui::Event::Text("\n".into()),
            egui::Event::Text("\r\n".into()),
            egui::Event::Text("ligne1\nligne2".into()),
        ];
        assert_eq!(take_ios_newline_events(&mut events), 2);
        assert_eq!(events.len(), 2);
    }

    #[test]
    fn extracts_png_ihdr_dimensions() {
        let mut buf = vec![0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a, 0, 0, 0, 13, b'I', b'H', b'D', b'R'];
        buf.extend_from_slice(&1024u32.to_be_bytes());
        buf.extend_from_slice(&768u32.to_be_bytes());
        assert_eq!(png_dimensions(&buf), Some((1024, 768)));
        assert_eq!(png_dimensions(b"not a png"), None);
    }

    #[test]
    fn parses_vision_ocr_tsv_rows() {
        let tsv = "800\t600\n10.0\t20.0\t200.0\t50.0\tLes fractions\n30.0\t80.0\t120.0\t95.0\t \n";
        let (w, h, lines) = parse_vision_ocr_tsv(tsv).expect("valid tsv");
        assert_eq!((w, h), (800.0, 600.0));
        assert_eq!(lines.len(), 1);
        assert_eq!(lines[0].4, "Les fractions");
    }

    #[test]
    fn maps_ios_hardware_keys_and_modifiers_to_egui_events() {
        let nav_cases = [
            (1, egui::Key::ArrowLeft),
            (2, egui::Key::ArrowRight),
            (3, egui::Key::ArrowUp),
            (4, egui::Key::ArrowDown),
            (5, egui::Key::Escape),
            (6, egui::Key::Tab),
            (7, egui::Key::Delete),
            (8, egui::Key::Home),
            (9, egui::Key::End),
            (10, egui::Key::PageUp),
            (11, egui::Key::PageDown),
            (12, egui::Key::Enter),
        ];
        for (code, expected) in nav_cases {
            let Some(egui::Event::Key { key, physical_key, pressed, repeat, modifiers }) = hardware_key_to_egui(code, 0, true) else {
                panic!("missing egui key for code {code}");
            };
            assert_eq!(key, expected);
            assert_eq!(physical_key, Some(expected));
            assert!(pressed);
            assert!(!repeat);
            assert_eq!(modifiers, egui::Modifiers::NONE);
        }

        let Some(egui::Event::Key { key: c_key, pressed: c_pressed, modifiers: c_mods, .. }) = hardware_key_to_egui(102, 1 << 3, true) else {
            panic!("missing Cmd+C");
        };
        assert_eq!(c_key, egui::Key::C);
        assert!(c_pressed);
        assert!(c_mods.mac_cmd && c_mods.command && !c_mods.ctrl && !c_mods.shift && !c_mods.alt);

        let Some(egui::Event::Key { key: z_key, pressed: z_pressed, modifiers: z_mods, .. }) = hardware_key_to_egui(105, (1 << 0) | (1 << 1), false)
        else {
            panic!("missing Ctrl+Shift+Z");
        };
        assert_eq!(z_key, egui::Key::Z);
        assert!(!z_pressed);
        assert!(z_mods.ctrl && z_mods.shift && z_mods.command && !z_mods.mac_cmd && !z_mods.alt);

        assert!(hardware_key_to_egui(0, 0, true).is_none());
        assert!(hardware_key_to_egui(999, 0, true).is_none());
    }
}
