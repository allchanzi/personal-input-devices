#!/usr/bin/env bash
# Builds the release tarball for other Macs: used by .github/workflows/release.yml and by
# `make -C service package`.
#
#   scripts/package.sh [out-dir]          (default: <repo>/dist)
#   VERSION=v0.1.0 scripts/package.sh     (default: git describe)
#
# The tarball holds the built files at their repo-relative paths, so it can be unpacked over a
# checkout, plus install.sh and VERSION at the top:
#   app/target/release/devices
#   driver/build/{personalinputd,listen,razercmd}
#   service/build/PersonalInputService.app   (Contents/Resources/bundle.sha = hash of its sources)
set -euo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
OUT=${1:-$ROOT/dist}
VERSION=${VERSION:-$(git -C "$ROOT" describe --tags --always --dirty 2>/dev/null || echo dev)}
# Release builds must run on older macOS too: plain swiftc targets the macOS it runs on.
SWIFTFLAGS=${SWIFTFLAGS:--target arm64-apple-macos13.0}

[ "$(uname -s)" = Darwin ] || { echo "package.sh: needs macOS" >&2; exit 1; }
[ "$(uname -m)" = arm64 ] || { echo "package.sh: builds the arm64 release, run it on Apple silicon" >&2; exit 1; }

echo "==> building $VERSION"
make -C "$ROOT/service" services app SWIFTFLAGS="$SWIFTFLAGS"

FILES=(
  app/target/release/devices
  driver/build/personalinputd
  driver/build/listen
  driver/build/razercmd
  service/build/PersonalInputService.app
)

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
for f in "${FILES[@]}"; do
  [ -e "$ROOT/$f" ] || { echo "package.sh: $f was not built" >&2; exit 1; }
  mkdir -p "$STAGE/$(dirname "$f")"
  cp -R "$ROOT/$f" "$STAGE/$f"
done
[ -s "$STAGE/service/build/PersonalInputService.app/Contents/Resources/bundle.sha" ] \
  || { echo "package.sh: bundle.sha is missing from the app bundle" >&2; exit 1; }
codesign --verify --strict "$STAGE/service/build/PersonalInputService.app"
cp "$ROOT/scripts/install.sh" "$STAGE/install.sh"
chmod +x "$STAGE/install.sh"
echo "$VERSION" > "$STAGE/VERSION"

mkdir -p "$OUT"
TARBALL="$OUT/personal-input-devices-$VERSION-macos-arm64.tar.gz"
# No ._ AppleDouble files, no extended attributes: the tarball is unpacked over a checkout.
COPYFILE_DISABLE=1 tar --no-xattrs -czf "$TARBALL" -C "$STAGE" VERSION install.sh "${FILES[@]}"
echo "==> $TARBALL"
echo "    bundle.sha $(cat "$STAGE/service/build/PersonalInputService.app/Contents/Resources/bundle.sha")"
