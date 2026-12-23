#!/usr/bin/env sh
# Zero-Pixi POSIX installer for extracted Malphas release bundles (Linux/macOS).
set -eu

PREFIX="${PREFIX:-$HOME/.local}"
UNINSTALL=0
BUNDLE_DIR=""

usage() {
    cat <<'EOF'
Usage: install.sh [OPTIONS]

Install or uninstall an extracted Malphas release bundle without Pixi.

Options:
  --prefix DIR     Installation prefix (default: ${PREFIX:-$HOME/.local})
  --bundle DIR     Extracted bundle directory (default: directory containing install.sh)
  --uninstall      Remove installed Malphas bundle and bin symlinks from PREFIX
  -h, --help       Show this help message

Installed layout:
  $PREFIX/lib/malphas/      Relocatable engine bundle
  $PREFIX/bin/malphas              Symlink to unified CLI
  $PREFIX/bin/malphas-editor       Symlink to Workbench launcher
  $PREFIX/bin/malphas-player       Symlink to Player launcher
  $PREFIX/bin/malphas-baker        Symlink to asset baker CLI
  $PREFIX/bin/malphas-ctl          Symlink to IPC control CLI
EOF
}

while [ "$#" -gt 0 ]; do
    case "$1" in
        --prefix)
            [ "$#" -ge 2 ] || { echo "error: --prefix requires a directory" >&2; exit 2; }
            PREFIX="$2"
            shift 2
            ;;
        --prefix=*)
            PREFIX="${1#--prefix=}"
            shift
            ;;
        --bundle)
            [ "$#" -ge 2 ] || { echo "error: --bundle requires a directory" >&2; exit 2; }
            BUNDLE_DIR="$2"
            shift 2
            ;;
        --bundle=*)
            BUNDLE_DIR="${1#--bundle=}"
            shift
            ;;
        --uninstall)
            UNINSTALL=1
            shift
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            echo "error: unknown option: $1" >&2
            usage >&2
            exit 2
            ;;
    esac
done

SCRIPT_PATH="$0"
while [ -L "$SCRIPT_PATH" ]; do
    LINK_TARGET="$(readlink "$SCRIPT_PATH")"
    case "$LINK_TARGET" in
        /*) SCRIPT_PATH="$LINK_TARGET" ;;
        *) SCRIPT_PATH="$(dirname -- "$SCRIPT_PATH")/$LINK_TARGET" ;;
    esac
done
SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$SCRIPT_PATH")" && pwd)"

if [ -z "$BUNDLE_DIR" ]; then
    BUNDLE_DIR="$SCRIPT_DIR"
else
    BUNDLE_DIR="$(CDPATH= cd -- "$BUNDLE_DIR" && pwd)"
fi

if [ "$UNINSTALL" -eq 1 ]; then
    if [ -d "$PREFIX" ]; then
        PREFIX="$(CDPATH= cd -- "$PREFIX" && pwd)"
    fi
    INSTALL_DIR="$PREFIX/lib/malphas"
    BIN_DIR="$PREFIX/bin"
    TOOLS="malphas malphas-editor malphas-player malphas-baker malphas-ctl"
    for tool in $TOOLS; do
        target="$BIN_DIR/$tool"
        if [ -L "$target" ]; then
            rm -f "$target"
            echo "Removed symlink: $target"
        fi
    done
    if [ -d "$INSTALL_DIR" ]; then
        rm -rf "$INSTALL_DIR"
        echo "Removed bundle: $INSTALL_DIR"
    fi
    echo "Malphas uninstalled from $PREFIX."
    exit 0
fi

if [ ! -d "$BUNDLE_DIR/bin" ]; then
    echo "error: '$BUNDLE_DIR' does not look like an extracted Malphas release bundle (missing bin/)." >&2
    echo "Extract the release .tar.gz first, then run ./install.sh from inside the extracted folder." >&2
    exit 1
fi

if [ -f "$BUNDLE_DIR/SHA256SUMS" ]; then
    SHA256="sha256sum"
    command -v sha256sum >/dev/null 2>&1 || SHA256="shasum -a 256"
    if ! (cd "$BUNDLE_DIR" && $SHA256 -c SHA256SUMS >/dev/null); then
        echo "error: the bundle does not match its SHA256SUMS. Download and extract it again." >&2
        exit 1
    fi
fi

mkdir -p "$PREFIX"
PREFIX="$(CDPATH= cd -- "$PREFIX" && pwd)"
INSTALL_DIR="$PREFIX/lib/malphas"
BIN_DIR="$PREFIX/bin"
TOOLS="malphas malphas-editor malphas-player malphas-baker malphas-ctl"

mkdir -p "$BIN_DIR" "$PREFIX/lib"

# Stage into a sibling directory before swapping so partial copies never corrupt an existing install.
STAGE_DIR="$PREFIX/lib/.malphas-stage.$$"
rm -rf "$STAGE_DIR"
mkdir -p "$STAGE_DIR"
cp -R "$BUNDLE_DIR"/. "$STAGE_DIR"/

rm -rf "$INSTALL_DIR"
mv "$STAGE_DIR" "$INSTALL_DIR"

for tool in $TOOLS; do
    if [ -f "$INSTALL_DIR/bin/$tool" ]; then
        chmod +x "$INSTALL_DIR/bin/$tool"
        ln -snf "$INSTALL_DIR/bin/$tool" "$BIN_DIR/$tool"
        echo "Linked: $BIN_DIR/$tool -> $INSTALL_DIR/bin/$tool"
    fi
done
if [ -f "$INSTALL_DIR/libexec/malphas_pal" ]; then
    chmod +x "$INSTALL_DIR/libexec/malphas_pal"
fi

echo ""
echo "Malphas installed to $INSTALL_DIR"
case ":${PATH:-}:" in
    *":$BIN_DIR:"*)
        echo "Ready! Run: malphas doctor"
        ;;
    *)
        echo "Add $BIN_DIR to your PATH:"
        echo "  export PATH=\"$BIN_DIR:\$PATH\""
        echo "Then run: malphas doctor"
        ;;
esac
