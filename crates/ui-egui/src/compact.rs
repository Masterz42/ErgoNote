//! Phone-width windows (issue #12).
//!
//! The desktop layout puts the notebooks, the ribbon and the page side by side, which needs a
//! window several hundred points wide. On a phone held upright, or any window narrower than
//! [`COMPACT_BELOW`], the window instead shows one thing at a time, as phone note apps do:
//!
//! - the notebooks list fills the window until a page is opened;
//! - an opened page then fills the window, and the page's Full page button, or Android's Back
//!   button, brings the list back;
//! - the ribbon stays folded to its tab names, and a tab shows its commands over the page;
//! - on a touch screen a finger drag scrolls the panes, and two fingers scroll the page (one
//!   finger still writes, selects and moves boxes on it).
//!
//! The same rules apply on every platform, so a narrow desktop window or the browser build
//! on a phone get the same layout as the Android app.

/// The width, in points, below which the window uses the one-thing-at-a-time layout. Narrow
/// tablets in portrait (600 points and up) keep the desktop layout.
pub const COMPACT_BELOW: f32 = 600.0;

/// The height, in points, below which a phone in landscape still uses the compact layout.
/// Tablets in landscape (750+ points tall) keep the desktop layout.
pub const COMPACT_HEIGHT_BELOW: f32 = 520.0;

/// Whether a window this many points wide uses the compact layout.
pub fn is_compact(width: f32) -> bool {
    width < COMPACT_BELOW
}

/// Whether a window of `width` x `height` points uses the compact phone layout (portrait OR
/// landscape smartphone).
pub fn is_compact_size(width: f32, height: f32) -> bool {
    width < COMPACT_BELOW || height < COMPACT_HEIGHT_BELOW
}

/// Whether the window is a compact smartphone held in landscape orientation.
pub fn is_compact_landscape(width: f32, height: f32) -> bool {
    height < COMPACT_HEIGHT_BELOW && width > height
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn phones_are_compact_and_tablets_are_not() {
        // A typical phone in portrait, a small phone, and a phone in landscape width check.
        assert!(is_compact(360.0));
        assert!(is_compact(412.0));
        assert!(is_compact(599.0));
        // A small tablet in portrait and the desktop window's smallest width.
        assert!(!is_compact(600.0));
        assert!(!is_compact(820.0));
    }

    #[test]
    fn phone_landscape_is_compact_while_tablets_and_desktop_are_not() {
        // Pixel 10 Pro portrait and landscape.
        assert!(is_compact_size(412.0, 915.0));
        assert!(!is_compact_landscape(412.0, 915.0));
        assert!(is_compact_size(915.0, 412.0));
        assert!(is_compact_landscape(915.0, 412.0));
        // Tablets in portrait and landscape, plus desktop.
        assert!(!is_compact_size(600.0, 800.0));
        assert!(!is_compact_size(820.0, 1180.0));
        assert!(!is_compact_size(1180.0, 820.0));
        assert!(!is_compact_size(1200.0, 750.0));
        assert!(!is_compact_size(1280.0, 720.0));
        assert!(!is_compact_landscape(1280.0, 720.0));
    }
}
