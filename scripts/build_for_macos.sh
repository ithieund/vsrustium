#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

usage() {
    cat <<'EOF'
Usage: scripts/build_for_macos.sh [--install] [app arguments...]

Without --install, builds and launches the debug app for a quick preview.
With --install, builds the optimized release app, installs it, and launches it.
EOF
}

INSTALL=0
if [[ "${1:-}" == "--help" || "${1:-}" == "-h" ]]; then
    usage
    exit 0
elif [[ "${1:-}" == "--install" ]]; then
    INSTALL=1
    shift
fi

if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "build_for_macos.sh runs on macOS." >&2
    exit 1
fi

if command -v cargo >/dev/null 2>&1; then
    CARGO_BIN="$(command -v cargo)"
elif command -v rustup >/dev/null 2>&1; then
    CARGO_BIN="$(rustup which cargo 2>/dev/null || true)"
else
    CARGO_BIN=""
fi

if [[ -z "$CARGO_BIN" || ! -x "$CARGO_BIN" ]]; then
    echo "Cargo was not found. Install Rust with rustup and make rustup or cargo available on PATH." >&2
    exit 127
fi

PATH="$(dirname "$CARGO_BIN"):$PATH"
export PATH

if ! command -v bun >/dev/null 2>&1; then
    echo "Bun was not found. Install Bun 1.4.5 as described in README.md." >&2
    exit 127
fi

if ! command -v pgrep >/dev/null 2>&1 || ! command -v killall >/dev/null 2>&1; then
    echo "pgrep and killall are required to restart VSRustium cleanly." >&2
    exit 127
fi

source "$ROOT_DIR/port/tools/vscode-src.sh"
if [[ ! -d "$VSCODE_SRC/src" || ! -d "$VSCODE_SRC/node_modules" ]]; then
    echo "The VS Code source and dependencies are missing from $VSCODE_SRC. Complete the one-time setup in README.md." >&2
    exit 1
fi

EXTHOST_BUNDLE="$ROOT_DIR/out-exthost/bootstrap-exthost.js"
REBUILD_EXTHOST=0
if [[ ! -f "$EXTHOST_BUNDLE" ]]; then
    REBUILD_EXTHOST=1
else
    for input in "$ROOT_DIR/port/tools/build-exthost" "$ROOT_DIR/port/product.json" "$ROOT_DIR"/port/patches/src-*.patch; do
        if [[ -f "$input" && "$input" -nt "$EXTHOST_BUNDLE" ]]; then
            REBUILD_EXTHOST=1
            break
        fi
    done
fi

if ((REBUILD_EXTHOST)); then
    echo "Building the extension host..."
    "$ROOT_DIR/port/tools/build-exthost"
fi

TARGET_DIR="${CARGO_TARGET_DIR:-$ROOT_DIR/native/target}"
if [[ "$TARGET_DIR" != /* ]]; then
    TARGET_DIR="$ROOT_DIR/native/$TARGET_DIR"
fi

close_vsrustium_processes() {
    local attempt

    if ! pgrep -x vsrustium >/dev/null 2>&1; then
        return 0
    fi

    echo "Closing all running vsrustium processes..."
    killall -TERM vsrustium >/dev/null 2>&1 || true
    for attempt in {1..50}; do
        if ! pgrep -x vsrustium >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.1
    done

    killall -KILL vsrustium >/dev/null 2>&1 || true
    for attempt in {1..20}; do
        if ! pgrep -x vsrustium >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.1
    done

    echo "Could not stop every vsrustium process." >&2
    return 1
}

if ((INSTALL)); then
    OUT="${OUT:-$TARGET_DIR/VSRustium.app}"
    echo "Building VSRustium (release)..."
    (cd "$ROOT_DIR/native" && "$CARGO_BIN" gc build --release -p app)
    APP_BIN="$TARGET_DIR/release/vsrustium"
    if [[ ! -x "$APP_BIN" ]]; then
        echo "Release app was not produced at: $APP_BIN" >&2
        exit 1
    fi

    REFERENCE_INFO=".build/electron/Code - OSS.app/Contents/Info.plist"
    REFERENCE_TMP=""
    cleanup_reference() {
        if [[ -n "$REFERENCE_TMP" ]]; then
            rm -rf "$REFERENCE_TMP"
        fi
    }
    trap cleanup_reference EXIT

    if [[ -z "${REF:-}" ]]; then
        DEFAULT_REF="$HOME/Developer/vscode-ref-1.148.0"
        if [[ -f "$DEFAULT_REF/$REFERENCE_INFO" ]]; then
            REF="$DEFAULT_REF"
        elif [[ -f "$VSCODE_SRC/$REFERENCE_INFO" ]]; then
            REF="$VSCODE_SRC"
        else
            REFERENCE_APP="${VSRUSTIUM_REFERENCE_APP:-/Applications/Visual Studio Code.app}"
            if [[ ! -f "$REFERENCE_APP/Contents/Info.plist" ]]; then
                echo "Could not find the reference app Info.plist. Set REF to a reference checkout or VSRUSTIUM_REFERENCE_APP to an installed VS Code app." >&2
                exit 1
            fi
            REFERENCE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/vsrustium-reference.XXXXXX")"
            REF="$REFERENCE_TMP"
            mkdir -p "$REF/$(dirname "$REFERENCE_INFO")"
            cp "$REFERENCE_APP/Contents/Info.plist" "$REF/$REFERENCE_INFO"
            export VSCODE_GPUI_EXTENSIONS="${VSCODE_GPUI_EXTENSIONS:-$VSCODE_SRC/extensions}"
        fi
    fi

    if [[ ! -f "$REF/$REFERENCE_INFO" ]]; then
        echo "REF=$REF does not contain $REFERENCE_INFO. Point REF to a compiled VS Code reference checkout." >&2
        exit 1
    fi
    export REF
    export OUT
    export IDENTITY="${IDENTITY:--}"

    INSTALL_DIR="${VSRUSTIUM_APPLICATIONS_DIR:-/Applications}"
    DEST="$INSTALL_DIR/VSRustium.app"
    INCOMING="$INSTALL_DIR/.VSRustium.app.incoming.$$"
    BACKUP="$INSTALL_DIR/.VSRustium.app.previous.$$"

    echo "Packaging the macOS app..."
    set +e
    "$ROOT_DIR/port/tools/package-app"
    PACKAGE_STATUS=$?
    set -e
    if ((PACKAGE_STATUS != 0)); then
        if ((PACKAGE_STATUS != 3)) || [[ ! -d "$OUT" ]] || ! codesign --verify --deep --strict "$OUT"; then
            echo "App packaging failed with status $PACKAGE_STATUS." >&2
            exit "$PACKAGE_STATUS"
        fi
        echo "Gatekeeper did not accept the local signature; the bundle signature is valid, so continuing with the local install."
    fi

    if [[ -e "$INSTALL_DIR" ]]; then
        PARENT_DIR="$INSTALL_DIR"
    else
        PARENT_DIR="$(dirname "$INSTALL_DIR")"
    fi
    NEEDS_SUDO=0
    if [[ ! -w "$PARENT_DIR" ]]; then
        NEEDS_SUDO=1
    fi

    if ((NEEDS_SUDO)); then
        if ! command -v sudo >/dev/null 2>&1; then
            echo "Write access to $INSTALL_DIR is required (sudo is unavailable)." >&2
            exit 1
        fi
        sudo -v
    fi

    run_priv() {
        if ((NEEDS_SUDO)); then
            sudo "$@"
        else
            "$@"
        fi
    }

    cleanup_install() {
        local status=$?
        if [[ -e "$INCOMING" ]]; then
            run_priv rm -rf "$INCOMING" || true
        fi
        if [[ -e "$BACKUP" && ! -e "$DEST" ]]; then
            run_priv mv "$BACKUP" "$DEST" || true
        fi
        cleanup_reference
        exit "$status"
    }
    trap cleanup_install EXIT

    run_priv mkdir -p "$INSTALL_DIR"
    run_priv ditto "$OUT" "$INCOMING"
    codesign --verify --deep --strict "$INCOMING"

    close_vsrustium_processes
    if [[ -e "$DEST" ]]; then
        run_priv mv "$DEST" "$BACKUP"
    fi
    if ! run_priv mv "$INCOMING" "$DEST"; then
        if [[ -e "$BACKUP" ]]; then
            run_priv mv "$BACKUP" "$DEST"
        fi
        echo "Could not install VSRustium.app into $INSTALL_DIR." >&2
        exit 1
    fi
    if [[ -e "$BACKUP" ]]; then
        run_priv rm -rf "$BACKUP"
    fi

    if run_priv xattr -r "$DEST" 2>/dev/null | grep 'com.apple.quarantine' >/dev/null; then
        run_priv xattr -dr com.apple.quarantine "$DEST"
    fi

    printf 'Installed VSRustium at %s\n' "$DEST"
    printf 'Packaged bundle: %s\n' "$OUT"
    if (($#)); then
        open -n "$DEST" --args "$@"
    else
        open -n "$DEST"
    fi
else
    echo "Building VSRustium (debug)..."
    (cd "$ROOT_DIR/native" && "$CARGO_BIN" gc build -p app)
    APP_BIN="$TARGET_DIR/debug/vsrustium"
    if [[ ! -x "$APP_BIN" ]]; then
        echo "Debug app was not produced at: $APP_BIN" >&2
        exit 1
    fi

    close_vsrustium_processes
    exec "$APP_BIN" "$@"
fi
