#![deny(clippy::unwrap_used, clippy::expect_used, clippy::panic, clippy::unimplemented, clippy::todo, clippy::unreachable)]
//! ErgoNote FFI bridge (layer L5) powered by Mozilla UniFFI.
//!
//! Exposes a coarse-grained, thread-safe API over `ergonote-engine` and `ergonote-store`
//! for native UI shells (SwiftUI on iPadOS/iOS/macOS and Kotlin/Compose on Android)
//! without pulling any UI crate (`egui`, `eframe`, `winit`).

use ergonote_engine::{EngineError, Session, output_json, params_from_json, sample};
use ergonote_model::{NodeKind, time::iso_now};
use ergonote_store::{Settings, StoreError, page, tree::Node};
use serde_json::Value;
use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};

uniffi::setup_scaffolding!();

/// Error surface mapped across FFI to native Swift `throws` / Kotlin exceptions.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Error)]
pub enum FfiError {
    Io { message: String },
    NotFound { path: String },
    Invalid { message: String },
}

impl fmt::Display for FfiError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            FfiError::Io { message } | FfiError::Invalid { message } => f.write_str(message),
            FfiError::NotFound { path } => write!(f, "not found: {path}"),
        }
    }
}

impl std::error::Error for FfiError {}

impl From<StoreError> for FfiError {
    fn from(err: StoreError) -> Self {
        match err {
            StoreError::Io { action, path, source } => FfiError::Io { message: format!("cannot {action} {}: {source}", path.display()) },
            StoreError::NotFound(path) => FfiError::NotFound { path },
            StoreError::Invalid(message) => FfiError::Invalid { message },
        }
    }
}

impl From<EngineError> for FfiError {
    fn from(err: EngineError) -> Self {
        match err {
            EngineError::Store(store) => FfiError::from(store),
            EngineError::UnknownCommand(id) => FfiError::Invalid { message: format!("unknown command '{id}'") },
            EngineError::MissingParam(param) => FfiError::Invalid { message: format!("missing parameter '{param}'") },
            EngineError::BadParam(message) => FfiError::Invalid { message },
            EngineError::Panicked(message) => FfiError::Invalid { message: format!("internal error (stopped cleanly): {message}") },
        }
    }
}

/// Kind of folder node inside a notebook hierarchy.
#[derive(Debug, Clone, Copy, PartialEq, Eq, uniffi::Enum)]
pub enum FfiNodeKind {
    Notebook,
    SectionGroup,
    Section,
    Page,
}

impl From<NodeKind> for FfiNodeKind {
    fn from(kind: NodeKind) -> Self {
        match kind {
            NodeKind::Notebook => FfiNodeKind::Notebook,
            NodeKind::SectionGroup => FfiNodeKind::SectionGroup,
            NodeKind::Section => FfiNodeKind::Section,
            NodeKind::Page => FfiNodeKind::Page,
        }
    }
}

/// Flat record representing one node in the notebook tree (ordered in pre-order traversal).
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiNode {
    pub id: String,
    pub path: String,
    pub parent_path: Option<String>,
    pub title: String,
    pub kind: FfiNodeKind,
    pub color: Option<String>,
    pub format: Option<String>,
    pub order: u32,
    pub depth: u32,
    pub child_count: u32,
}

/// Page metadata and editable content returned to native UI shells.
#[derive(Debug, Clone, PartialEq, Eq, uniffi::Record)]
pub struct FfiPageSummary {
    pub path: String,
    pub title: String,
    pub has_title: bool,
    pub format: String,
    pub body: String,
}

/// Returns the version of the shared ErgoNote Rust core.
#[uniffi::export]
pub fn ergonote_core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// Thread-safe handle to an opened notebooks root and settings file.
#[derive(uniffi::Object)]
pub struct CoreSession {
    inner: Mutex<Session>,
}

#[uniffi::export]
impl CoreSession {
    /// Opens a notebooks folder and settings TOML path, optionally seeding a starter school binder if empty.
    #[uniffi::constructor]
    pub fn open(notebooks_dir: String, settings_file: String, seed_sample_if_empty: bool) -> Result<Arc<Self>, FfiError> {
        let settings_path = PathBuf::from(&settings_file);
        if let Some(parent) = settings_path.parent()
            && !parent.as_os_str().is_empty()
        {
            std::fs::create_dir_all(parent).map_err(|e| StoreError::io("create", parent, e))?;
        }
        let settings = Settings::at(&settings_path);
        let mut session = Session::new(Path::new(&notebooks_dir), settings)?;
        if seed_sample_if_empty && session.tree().is_empty() {
            let _ = sample::create_school_binder(&mut session)?;
        }
        Ok(Arc::new(Self { inner: Mutex::new(session) }))
    }

    /// Canonical root folder path of the open notebooks directory.
    pub fn root_dir(&self) -> Result<String, FfiError> {
        let session = self.inner.lock().map_err(|_| FfiError::Invalid { message: "session lock poisoned".into() })?;
        Ok(session.root().to_string_lossy().into_owned())
    }

    /// Refreshes from disk and returns the entire notebook hierarchy flattened in display order.
    pub fn tree(&self) -> Result<Vec<FfiNode>, FfiError> {
        let mut session = self.inner.lock().map_err(|_| FfiError::Invalid { message: "session lock poisoned".into() })?;
        session.refresh();
        let mut out = Vec::new();
        for root_node in session.tree() {
            flatten_node(root_node, None, 0, &mut out);
        }
        Ok(out)
    }

    /// Loads one page folder inside the active notebooks root.
    pub fn load_page(&self, page_path: String) -> Result<FfiPageSummary, FfiError> {
        let session = self.inner.lock().map_err(|_| FfiError::Invalid { message: "session lock poisoned".into() })?;
        let canonical = session.resolve(&page_path)?;
        let loaded = page::load_page(&canonical)?;
        Ok(FfiPageSummary {
            path: canonical.to_string_lossy().into_owned(),
            title: loaded.title,
            has_title: loaded.has_title,
            format: loaded.format.id().to_string(),
            body: loaded.body,
        })
    }

    /// Executes any registered `ergonote-engine` command using a JSON object string of parameters,
    /// returning the JSON-serialized `Output`.
    pub fn run_command_json(&self, command_id: String, params_json: String) -> Result<String, FfiError> {
        let parsed: Option<Value> = if params_json.trim().is_empty() {
            None
        } else {
            let val: Value = serde_json::from_str(&params_json).map_err(|e| FfiError::Invalid { message: format!("invalid JSON params: {e}") })?;
            Some(val)
        };
        let params = params_from_json(parsed.as_ref());
        let mut session = self.inner.lock().map_err(|_| FfiError::Invalid { message: "session lock poisoned".into() })?;
        let output = session.run(&command_id, &params)?;
        serde_json::to_string(&output_json(&output)).map_err(|e| FfiError::Invalid { message: format!("cannot serialize command output: {e}") })
    }

    /// Utility helper returning an ISO timestamp using the core clock configuration.
    pub fn current_iso_timestamp(&self) -> String {
        iso_now()
    }
}

fn flatten_node(node: &Node, parent_path: Option<String>, depth: u32, out: &mut Vec<FfiNode>) {
    let path_str = node.path.to_string_lossy().into_owned();
    let child_count = u32::try_from(node.children.len()).unwrap_or(u32::MAX);
    out.push(FfiNode {
        id: node.info.id.clone(),
        path: path_str.clone(),
        parent_path,
        title: node.info.title.clone(),
        kind: node.info.kind.into(),
        color: node.info.color.map(|c| c.id().to_string()),
        format: node.info.format.map(|f| f.id().to_string()),
        order: node.info.order,
        depth,
        child_count,
    });
    for child in &node.children {
        flatten_node(child, Some(path_str.clone()), depth.saturating_add(1), out);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn temp_workspace(name: &str) -> PathBuf {
        let base = std::env::temp_dir().join(format!("ergonote-ffi-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        base
    }

    #[test]
    fn opens_seeds_lists_tree_runs_commands_and_loads_page() {
        let base = temp_workspace("roundtrip");
        let notebooks = base.join("notebooks");
        let settings = base.join("config").join("settings.toml");

        let session = CoreSession::open(notebooks.to_string_lossy().into_owned(), settings.to_string_lossy().into_owned(), true)
            .expect("open and seed core session");

        assert!(!ergonote_core_version().is_empty());
        assert!(Path::new(&session.root_dir().expect("root_dir")).is_dir());

        let nodes = session.tree().expect("tree");
        assert!(!nodes.is_empty(), "seeded school binder must populate nodes");
        assert!(nodes.iter().any(|n| n.kind == FfiNodeKind::Notebook));
        let section = nodes.iter().find(|n| n.kind == FfiNodeKind::Section).expect("at least one section");

        let created_json = session
            .run_command_json(
                "node.create".into(),
                serde_json::json!({
                    "parent": section.path,
                    "kind": "page",
                    "title": "Fiche SwiftUI"
                })
                .to_string(),
            )
            .expect("create page via command");
        let created_path: String = serde_json::from_str(&created_json).expect("decode output path");

        let page = session.load_page(created_path).expect("load created page");
        assert_eq!(page.title, "Fiche SwiftUI");

        let unknown = session.run_command_json("command.does.not.exist".into(), "{}".into());
        assert!(matches!(unknown, Err(FfiError::Invalid { .. })));

        let outside = session.load_page("/etc/passwd".into());
        assert!(matches!(outside, Err(FfiError::NotFound { .. }) | Err(FfiError::Invalid { .. })));

        let _ = std::fs::remove_dir_all(&base);
    }
}
