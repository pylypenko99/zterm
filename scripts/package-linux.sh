#!/usr/bin/env bash
# Package zterm Linux release archive (.tar.gz + .sha256).
# Usage: ./scripts/package-linux.sh [--version=VER] [--outdir=dist] [--skip-build]
set -euo pipefail

VERSION=""
OUTDIR="dist"
SKIP_BUILD=0

for arg in "$@"; do
    case "$arg" in
        --version=*) VERSION="${arg#--version=}" ;;
        --outdir=*) OUTDIR="${arg#--outdir=}" ;;
        --skip-build) SKIP_BUILD=1 ;;
        --help|-h)
            echo "Usage: $0 [--version=VER] [--outdir=dist] [--skip-build]"
            exit 0
            ;;
        *)
            echo "Unknown option: $arg" >&2
            exit 1
            ;;
    esac
done

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
cd "$REPO_ROOT"

if [[ -z "$VERSION" ]]; then
    VERSION="$(sed -n 's/.*pub const version *= *"\([^"]*\)".*/\1/p' src/core/terminal.zig | head -n1)"
fi
VERSION="${VERSION#v}"
if [[ -z "$VERSION" ]]; then
    echo "Could not determine version from src/core/terminal.zig" >&2
    exit 1
fi

if (( ! SKIP_BUILD )); then
    echo "Building zterm ($VERSION) for Linux..."
    zig build -Doptimize=fast
fi

for req in zig-out/bin/zterm zig-out/bin/zterm-client; do
    if [[ ! -f "$req" ]]; then
        echo "Missing required binary: $req" >&2
        exit 1
    fi
done

ARCH="$(uname -m)"
PKG_NAME="zterm-${VERSION}-linux-${ARCH}"
mkdir -p "$OUTDIR"
OUT_ABS="$(cd "$OUTDIR" && pwd)"
STAGE="$OUT_ABS/$PKG_NAME"
TAR_PATH="$OUT_ABS/${PKG_NAME}.tar.gz"
SHA_PATH="${TAR_PATH}.sha256"

rm -rf "$STAGE" "$TAR_PATH" "$SHA_PATH"

mkdir -p \
    "$STAGE/bin" \
    "$STAGE/share/applications" \
    "$STAGE/share/icons/hicolor/scalable/apps" \
    "$STAGE/share/systemd/user" \
    "$STAGE/share/zterm/shell-integration" \
    "$STAGE/share/zterm/terminfo" \
    "$STAGE/share/bash-completion/completions" \
    "$STAGE/share/fish/vendor_completions.d" \
    "$STAGE/share/zsh/site-functions" \
    "$STAGE/share/man/man1" \
    "$STAGE/share/man/man5" \
    "$STAGE/share/doc/zterm"

install -m 755 zig-out/bin/zterm "$STAGE/bin/zterm"
install -m 755 zig-out/bin/zterm-client "$STAGE/bin/zterm-client"
install -m 644 extra/zterm.desktop "$STAGE/share/applications/zterm.desktop"
install -m 644 extra/zterm.svg "$STAGE/share/icons/hicolor/scalable/apps/zterm.svg"
install -m 644 extra/zterm-server.service "$STAGE/share/systemd/user/zterm-server.service"
cp -r extra/shell-integration/. "$STAGE/share/zterm/shell-integration/"
install -m 644 extra/terminfo/zterm.terminfo "$STAGE/share/zterm/terminfo/zterm.terminfo"
install -m 644 extra/completions/zterm.bash "$STAGE/share/bash-completion/completions/zterm"
install -m 644 extra/completions/zterm-client.bash "$STAGE/share/bash-completion/completions/zterm-client"
install -m 644 extra/completions/zterm.fish "$STAGE/share/fish/vendor_completions.d/zterm.fish"
install -m 644 extra/completions/zterm-client.fish "$STAGE/share/fish/vendor_completions.d/zterm-client.fish"
install -m 644 extra/completions/_zterm "$STAGE/share/zsh/site-functions/_zterm"
install -m 644 extra/completions/_zterm-client "$STAGE/share/zsh/site-functions/_zterm-client"
install -m 644 extra/man/zterm.1 "$STAGE/share/man/man1/zterm.1"
install -m 644 extra/man/zterm.toml.5 "$STAGE/share/man/man5/zterm.toml.5"
install -m 644 README.md "$STAGE/share/doc/zterm/README.md"
install -m 644 docs/zterm.example.toml "$STAGE/share/doc/zterm/zterm.example.toml"
install -m 644 LICENSE "$STAGE/share/doc/zterm/LICENSE"

cat > "$STAGE/install.sh" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

PREFIX="${PREFIX:-$HOME/.local}"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "Installing zterm into $PREFIX ..."
mkdir -p "$PREFIX/bin" "$PREFIX/share"
cp -a "$HERE/bin/." "$PREFIX/bin/"
cp -a "$HERE/share/." "$PREFIX/share/"

if [[ -f "$PREFIX/share/applications/zterm.desktop" ]]; then
    sed -i "s|^Exec=zterm|Exec=$PREFIX/bin/zterm|g" "$PREFIX/share/applications/zterm.desktop" 2>/dev/null || true
fi

if command -v tic >/dev/null 2>&1 && [[ -f "$PREFIX/share/zterm/terminfo/zterm.terminfo" ]]; then
    tic -x "$PREFIX/share/zterm/terminfo/zterm.terminfo" >/dev/null 2>&1 || true
fi

if command -v update-desktop-database >/dev/null 2>&1; then
    update-desktop-database "$PREFIX/share/applications" >/dev/null 2>&1 || true
fi

echo "Installed zterm and zterm-client to $PREFIX/bin"
echo "Make sure $PREFIX/bin is on your PATH."
EOF
chmod 755 "$STAGE/install.sh"

tar -C "$OUT_ABS" -czf "$TAR_PATH" "$PKG_NAME"
(cd "$OUT_ABS" && sha256sum "${PKG_NAME}.tar.gz" > "${PKG_NAME}.tar.gz.sha256")
rm -rf "$STAGE"

echo "Done: $TAR_PATH"
cat "$SHA_PATH"
