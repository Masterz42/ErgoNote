#!/usr/bin/env bash
set -euo pipefail

# Single orchestration script to build ErgoNote's shared Rust FFI core (`ergonote-ffi`)
# and generate Apple XCFramework + Swift Package (`dist/apple/ErgoNoteCore`) and optional
# Kotlin bindings (`dist/android-ffi/kotlin`).
#
# Usage:
#   On macOS:
#     bash scripts/build-apple-xcframework.sh [options]
#   From Linux (via SSH to a Mac):
#     MAC_SSH=user@mac-host bash scripts/build-apple-xcframework.sh [options]
#   On Linux (local verification of Swift/Kotlin bindings without Xcode):
#     bash scripts/build-apple-xcframework.sh --bindings-only [--kotlin]
#
# Options:
#   --debug           Build dev profile instead of release
#   --bindings-only   Compile host library and generate Swift (+ optional Kotlin) bindings only
#   --kotlin          Also generate Kotlin UniFFI bindings into dist/android-ffi/kotlin
#   --with-intel-sim  Also build x86_64-apple-ios simulator slice and merge via lipo
#   --with-macos      Also build aarch64-apple-darwin macOS slice in the XCFramework
#   --zip             Create dist/apple/ErgoNoteFFI.xcframework.zip and .sha256
#   -h, --help        Show this help message and exit

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT/target}"

PROFILE="release"
BINDINGS_ONLY=0
WITH_KOTLIN=0
WITH_INTEL_SIM=0
WITH_MACOS=0
CREATE_ZIP=0
FORWARD_ARGS=()

usage() {
    sed -n '4,23p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --debug)
            PROFILE="debug"
            FORWARD_ARGS+=("$1")
            shift
            ;;
        --bindings-only)
            BINDINGS_ONLY=1
            FORWARD_ARGS+=("$1")
            shift
            ;;
        --kotlin)
            WITH_KOTLIN=1
            FORWARD_ARGS+=("$1")
            shift
            ;;
        --with-intel-sim)
            WITH_INTEL_SIM=1
            FORWARD_ARGS+=("$1")
            shift
            ;;
        --with-macos)
            WITH_MACOS=1
            FORWARD_ARGS+=("$1")
            shift
            ;;
        --zip)
            CREATE_ZIP=1
            FORWARD_ARGS+=("$1")
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "Unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

HOST_OS="$(uname -s)"

write_swift_package() {
    local pkg_dir="$1"
    mkdir -p "$pkg_dir/Sources/ErgoNoteCore"
    cat > "$pkg_dir/Package.swift" <<'EOF'
// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ErgoNoteCore",
    platforms: [
        .iOS(.v16),
        .macOS(.v14),
    ],
    products: [
        .library(
            name: "ErgoNoteCore",
            targets: ["ErgoNoteCore"]
        ),
    ],
    targets: [
        .binaryTarget(
            name: "ErgoNoteFFI",
            path: "../ErgoNoteFFI.xcframework"
        ),
        .target(
            name: "ErgoNoteCore",
            dependencies: ["ErgoNoteFFI"],
            path: "Sources/ErgoNoteCore"
        ),
    ]
)
EOF
}

generate_bindings() {
    local apple_dir="$ROOT/dist/apple"
    local headers_dir="$apple_dir/Headers"
    local swift_pkg_dir="$apple_dir/ErgoNoteCore"
    local swift_sources_dir="$swift_pkg_dir/Sources/ErgoNoteCore"
    local bindgen_tmp="$apple_dir/.uniffi-swift-tmp"

    rm -rf "$headers_dir" "$bindgen_tmp" "$swift_sources_dir"
    mkdir -p "$headers_dir" "$bindgen_tmp" "$swift_sources_dir"

    echo "==> Generating Swift bindings, header, and XCFramework modulemap"
    CARGO_TARGET_DIR="$TARGET_DIR" cargo run --manifest-path "$ROOT/Cargo.toml" \
        -p ergonote-ffi --features cli --bin uniffi-bindgen-swift -- \
        --swift-sources --headers --modulemap --xcframework \
        --module-name ErgoNoteFFI \
        --modulemap-filename module.modulemap \
        "src:ergonote-ffi" \
        "$bindgen_tmp"

    local count_h=0
    local count_swift=0
    local f
    shopt -s nullglob
    for f in "$bindgen_tmp"/*.h; do
        cp "$f" "$headers_dir/"
        count_h=$((count_h + 1))
    done
    if [[ -f "$bindgen_tmp/module.modulemap" ]]; then
        cp "$bindgen_tmp/module.modulemap" "$headers_dir/module.modulemap"
    fi
    for f in "$bindgen_tmp"/*.swift; do
        cp "$f" "$swift_sources_dir/"
        count_swift=$((count_swift + 1))
    done
    shopt -u nullglob
    rm -rf "$bindgen_tmp"

    if [[ "$count_h" -eq 0 || "$count_swift" -eq 0 || ! -f "$headers_dir/module.modulemap" ]]; then
        echo "Failed to generate complete Swift/FFI artifacts into $apple_dir" >&2
        exit 1
    fi

    write_swift_package "$swift_pkg_dir"

    if [[ "$WITH_KOTLIN" -eq 1 ]]; then
        local kotlin_dir="$ROOT/dist/android-ffi/kotlin"
        rm -rf "$kotlin_dir"
        mkdir -p "$kotlin_dir"
        echo "==> Generating Kotlin UniFFI bindings into $kotlin_dir"
        CARGO_TARGET_DIR="$TARGET_DIR" cargo run --manifest-path "$ROOT/Cargo.toml" \
            -p ergonote-ffi --features cli --bin uniffi-bindgen -- \
            generate --language kotlin --no-format --out-dir "$kotlin_dir" "src:ergonote-ffi"
    fi
}

if [[ "$HOST_OS" != "Darwin" ]]; then
    if [[ "$BINDINGS_ONLY" -eq 1 ]]; then
        echo "==> Host OS is $HOST_OS: building host library for bindings-only verification ($PROFILE)"
        CARGO_ARGS=(build --manifest-path "$ROOT/Cargo.toml" -p ergonote-ffi)
        if [[ "$PROFILE" == "release" ]]; then
            CARGO_ARGS+=(--release)
        fi
        CARGO_TARGET_DIR="$TARGET_DIR" cargo "${CARGO_ARGS[@]}"

        HOST_SO="$TARGET_DIR/$PROFILE/libergonote_ffi.so"
        if [[ ! -f "$HOST_SO" ]]; then
            echo "Expected host library not found: $HOST_SO" >&2
            exit 1
        fi
        generate_bindings
        echo "==> Bindings generated successfully (Xcode XCFramework assembly skipped on $HOST_OS)."
        echo "    Headers : $ROOT/dist/apple/Headers"
        echo "    Package : $ROOT/dist/apple/ErgoNoteCore"
        if [[ "$WITH_KOTLIN" -eq 1 ]]; then
            echo "    Kotlin  : $ROOT/dist/android-ffi/kotlin"
        fi
        exit 0
    fi

    MAC_SSH="${MAC_SSH:-}"
    REMOTE_DIR="${REMOTE_DIR:-ErgoNote-ios-build}"
    if [[ -z "$MAC_SSH" ]]; then
        cat >&2 <<'EOF'
Running on non-macOS host without --bindings-only.
Choose one mode:
  1. Build full XCFramework via your network Mac:
       MAC_SSH=user@mac-host bash scripts/build-apple-xcframework.sh
  2. Verify Swift/Kotlin FFI bindings locally on Linux:
       bash scripts/build-apple-xcframework.sh --bindings-only --kotlin
EOF
        exit 2
    fi

    echo "==> Syncing repository to $MAC_SSH:~/$REMOTE_DIR"
    rsync -az --delete \
        --exclude='target/' \
        --exclude='dist/' \
        --exclude='.git/' \
        --exclude='*.apk' \
        --exclude='*.exe' \
        --exclude='*.dmg' \
        --exclude='ErgoNote-v*' \
        --exclude='mes-classeurs/' \
        --exclude='my-notebooks/' \
        --exclude='sauvegardes/' \
        --exclude='build-ios/' \
        "$ROOT/" "$MAC_SSH:$REMOTE_DIR/"

    REMOTE_CMD="export PATH=\"\$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:\$PATH\"; cd \"\$HOME/$REMOTE_DIR\"; bash scripts/build-apple-xcframework.sh"
    if [[ "${#FORWARD_ARGS[@]}" -gt 0 ]]; then
        for arg in "${FORWARD_ARGS[@]}"; do
            REMOTE_CMD+=" $(printf '%q' "$arg")"
        done
    fi

    echo "==> Executing XCFramework build remotely on $MAC_SSH"
    ssh -o BatchMode=yes "$MAC_SSH" "$REMOTE_CMD"

    echo "==> Fetching dist/apple back to $ROOT/dist/"
    mkdir -p "$ROOT/dist/apple"
    rsync -az --delete "$MAC_SSH:$REMOTE_DIR/dist/apple/" "$ROOT/dist/apple/"
    if [[ "$WITH_KOTLIN" -eq 1 ]]; then
        mkdir -p "$ROOT/dist/android-ffi"
        rsync -az --delete "$MAC_SSH:$REMOTE_DIR/dist/android-ffi/" "$ROOT/dist/android-ffi/"
    fi
    echo "==> Done: $ROOT/dist/apple"
    exit 0
fi

# ---------- macOS native execution ----------
export PATH="$HOME/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:$PATH"
if [[ -d "/Applications/Xcode.app/Contents/Developer" ]]; then
    export DEVELOPER_DIR="/Applications/Xcode.app/Contents/Developer"
fi
export IPHONEOS_DEPLOYMENT_TARGET="${IPHONEOS_DEPLOYMENT_TARGET:-16.0}"
export MACOSX_DEPLOYMENT_TARGET="${MACOSX_DEPLOYMENT_TARGET:-14.0}"

ensure_target() {
    local triple="$1"
    if ! rustup target list --installed | grep -qx "$triple"; then
        echo "==> Installing Rust target $triple"
        rustup target add "$triple"
    fi
}

build_target() {
    local triple="$1"
    ensure_target "$triple"
    local args=(build --manifest-path "$ROOT/Cargo.toml" -p ergonote-ffi --target "$triple")
    if [[ "$PROFILE" == "release" ]]; then
        args+=(--release)
    fi
    echo "==> Compiling ergonote-ffi for $triple ($PROFILE)"
    CARGO_TARGET_DIR="$TARGET_DIR" cargo "${args[@]}"
}

if [[ "$BINDINGS_ONLY" -eq 1 ]]; then
    build_target "aarch64-apple-ios"
    generate_bindings
    echo "==> Bindings generated on macOS (XCFramework skipped by --bindings-only)."
    exit 0
fi

command -v xcodebuild >/dev/null 2>&1 || { echo "xcodebuild is required on macOS" >&2; exit 1; }
command -v lipo >/dev/null 2>&1 || { echo "lipo is required on macOS" >&2; exit 1; }

build_target "aarch64-apple-ios"
build_target "aarch64-apple-ios-sim"
if [[ "$WITH_INTEL_SIM" -eq 1 ]]; then
    build_target "x86_64-apple-ios"
fi
if [[ "$WITH_MACOS" -eq 1 ]]; then
    build_target "aarch64-apple-darwin"
fi

IOS_DEVICE_LIB="$TARGET_DIR/aarch64-apple-ios/$PROFILE/libergonote_ffi.a"
IOS_SIM_ARM_LIB="$TARGET_DIR/aarch64-apple-ios-sim/$PROFILE/libergonote_ffi.a"
IOS_SIM_LIB="$IOS_SIM_ARM_LIB"

generate_bindings

APPLE_DIR="$ROOT/dist/apple"
HEADERS_DIR="$APPLE_DIR/Headers"
STAGE_DIR="$APPLE_DIR/.xcframework-stage"
XCFRAMEWORK_OUT="$APPLE_DIR/ErgoNoteFFI.xcframework"

rm -rf "$STAGE_DIR" "$XCFRAMEWORK_OUT"
mkdir -p "$STAGE_DIR"

if [[ "$WITH_INTEL_SIM" -eq 1 ]]; then
    IOS_SIM_X86_LIB="$TARGET_DIR/x86_64-apple-ios/$PROFILE/libergonote_ffi.a"
    IOS_SIM_LIB="$STAGE_DIR/libergonote_ffi-sim.a"
    echo "==> Merging arm64 + x86_64 iOS simulator static libraries with lipo"
    lipo -create "$IOS_SIM_ARM_LIB" "$IOS_SIM_X86_LIB" -output "$IOS_SIM_LIB"
fi

XCFW_ARGS=(
    -create-xcframework
    -library "$IOS_DEVICE_LIB" -headers "$HEADERS_DIR"
    -library "$IOS_SIM_LIB" -headers "$HEADERS_DIR"
)

if [[ "$WITH_MACOS" -eq 1 ]]; then
    MAC_LIB="$TARGET_DIR/aarch64-apple-darwin/$PROFILE/libergonote_ffi.a"
    XCFW_ARGS+=(-library "$MAC_LIB" -headers "$HEADERS_DIR")
fi

XCFW_ARGS+=(-output "$XCFRAMEWORK_OUT")

echo "==> Creating $XCFRAMEWORK_OUT"
xcodebuild "${XCFW_ARGS[@]}"
rm -rf "$STAGE_DIR"

if [[ "$CREATE_ZIP" -eq 1 ]]; then
    echo "==> Creating distributable XCFramework zip + SHA-256"
    (
        cd "$APPLE_DIR"
        rm -f ErgoNoteFFI.xcframework.zip ErgoNoteFFI.xcframework.zip.sha256
        ditto -c -k --sequesterRsrc --keepParent ErgoNoteFFI.xcframework ErgoNoteFFI.xcframework.zip
        shasum -a 256 ErgoNoteFFI.xcframework.zip > ErgoNoteFFI.xcframework.zip.sha256
    )
fi

echo "==> Done:"
echo "    XCFramework : $XCFRAMEWORK_OUT"
echo "    Swift Pkg   : $APPLE_DIR/ErgoNoteCore"
