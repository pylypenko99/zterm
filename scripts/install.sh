#!/bin/sh
# One-command installer for zterm on Linux x86_64 (Wayland).
# Usage:
#   curl -fsSL https://raw.githubusercontent.com/pylypenko99/zterm/main/scripts/install.sh | sh
# Optional environment variables:
#   ZTERM_VERSION=0.1.3   Install a specific release version (defaults to latest)
#   PREFIX=$HOME/.local   Target installation prefix

set -eu

REPO="pylypenko99/zterm"
PREFIX="${PREFIX:-$HOME/.local}"

OS="$(uname -s)"
if [ "$OS" != "Linux" ]; then
    echo "error: unsupported OS '$OS' (this script is for Linux; on Windows use scripts/install.ps1)." >&2
    exit 1
fi

ARCH="$(uname -m)"
case "$ARCH" in
    x86_64|amd64) ARCH="x86_64" ;;
    *)
        echo "error: prebuilt Linux archives are currently published for x86_64 (got '$ARCH')." >&2
        echo "Build from source with Zig 0.17.1: zig build -Doptimize=fast" >&2
        exit 1
        ;;
esac

for cmd in curl tar; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        echo "error: required command '$cmd' not found." >&2
        exit 1
    fi
done

if [ -n "${ZTERM_VERSION:-}" ]; then
    VERSION="${ZTERM_VERSION#v}"
else
    EFFECTIVE_URL="$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/$REPO/releases/latest")"
    VERSION="${EFFECTIVE_URL##*/tag/}"
    VERSION="${VERSION#v}"
    if [ -z "$VERSION" ] || [ "$VERSION" = "$EFFECTIVE_URL" ]; then
        echo "error: could not determine latest zterm version from $EFFECTIVE_URL" >&2
        exit 1
    fi
fi

PKG="zterm-${VERSION}-linux-${ARCH}"
TARBALL="${PKG}.tar.gz"
SHAFILE="${TARBALL}.sha256"
BASE_URL="https://github.com/${REPO}/releases/download/v${VERSION}"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

echo "Downloading zterm v${VERSION} (${TARBALL})..."
curl -fsSL "${BASE_URL}/${TARBALL}" -o "${TMP}/${TARBALL}"
curl -fsSL "${BASE_URL}/${SHAFILE}" -o "${TMP}/${SHAFILE}"

if command -v sha256sum >/dev/null 2>&1; then
    (cd "$TMP" && sha256sum -c "$SHAFILE")
else
    echo "warning: sha256sum not found, skipping checksum verification." >&2
fi

tar xzf "${TMP}/${TARBALL}" -C "$TMP"

if [ -f "${TMP}/${PKG}/install.sh" ]; then
    PREFIX="$PREFIX" sh "${TMP}/${PKG}/install.sh"
else
    echo "error: archive missing install.sh at ${TMP}/${PKG}/install.sh" >&2
    exit 1
fi

case ":$PATH:" in
    *":${PREFIX}/bin:"*) ;;
    *)
        echo "Note: add '${PREFIX}/bin' to your PATH to run 'zterm' directly."
        ;;
esac
