#!/usr/bin/env bash
# Installs or updates personal-input-devices on this Mac from a GitHub release.
#
#   curl -fsSL https://raw.githubusercontent.com/allchanzi/personal-input-devices/main/scripts/install.sh | bash
#   gh api repos/allchanzi/personal-input-devices/contents/scripts/install.sh -H "Accept: application/vnd.github.raw" | bash
#   scripts/install.sh [--dir DIR] [--version vX.Y.Z | --from FILE.tar.gz] [--yes] [--dry-run]
#
# Safe to re-run for updates:
#   - The checkout (default ~/personal-input-devices) is cloned if missing and otherwise left alone:
#     no pull, no reset. Only the git-ignored build outputs are replaced.
#   - ~/Applications/PersonalInputService.app is replaced only when its bundle.sha differs, because a
#     new ad-hoc signed bundle loses Input Monitoring + Accessibility. Otherwise it is just restarted.
#   - The LaunchAgent is (re)loaded the same way as `make -C service install`.
set -euo pipefail

# The whole script is one { } block so bash reads all of it before running anything: with
# `curl ... | bash` the script is stdin, and a command reading stdin would otherwise eat the rest.
{
REPO=allchanzi/personal-input-devices
NAME=PersonalInputService
LABEL=dev.smallboss.personal-input-service
ASSET_RE='^personal-input-devices-.*-macos-arm64\.tar\.gz$'

DIR=""
VERSION=""
FROM=""
DRY=0
YES=0
APP_DIR="$HOME/Applications"
AGENT_DIR="$HOME/Library/LaunchAgents"

usage() {
  cat <<EOF
Usage: install.sh [options]
  --dir DIR         checkout to install into (default: ask, or ~/personal-input-devices)
  --version TAG     release to install, e.g. v0.2.0 (default: latest)
  --from FILE       install from a local tarball instead of downloading
  --app-dir DIR     where the app bundle goes (default: ~/Applications)
  --yes, -y         do not ask anything, use the defaults
  --dry-run, -n     print what would be done; only downloads/unpacks into a temp dir,
                    never clones, copies, or calls launchctl
EOF
}

while [ $# -gt 0 ]; do
  case "$1" in
    --dir) DIR=${2:?--dir needs a path}; shift 2 ;;
    --dir=*) DIR=${1#*=}; shift ;;
    --version) VERSION=${2:?--version needs a tag}; shift 2 ;;
    --version=*) VERSION=${1#*=}; shift ;;
    --from) FROM=${2:?--from needs a file}; shift 2 ;;
    --from=*) FROM=${1#*=}; shift ;;
    --app-dir) APP_DIR=${2:?--app-dir needs a path}; shift 2 ;;
    --app-dir=*) APP_DIR=${1#*=}; shift ;;
    --yes|-y) YES=1; shift ;;
    --dry-run|-n) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "install.sh: unknown option $1" >&2; usage >&2; exit 2 ;;
  esac
done

say() { printf '==> %s\n' "$*"; }
warn() { printf '!!  %s\n' "$*" >&2; }
die() { printf 'install.sh: %s\n' "$*" >&2; exit 1; }
# Runs a command that changes something; in --dry-run only prints it.
run() {
  if [ "$DRY" = 1 ]; then printf '[dry-run] %s\n' "$*"; else "$@"; fi
}
# Interactive questions go to the terminal, also when the script itself comes from `curl | bash`.
have_tty() { [ "$YES" = 0 ] && { : </dev/tty; } 2>/dev/null; }
ask() { # ask "question" default → answer
  local a=""
  if have_tty; then
    printf '%s [%s] ' "$1" "$2" >/dev/tty
    IFS= read -r a </dev/tty || a=""
  fi
  printf '%s' "${a:-$2}"
}

[ "$(uname -s)" = Darwin ] || die "this installs a macOS app"
[ "$(uname -m)" = arm64 ] || die "the release is built for Apple silicon (arm64), this Mac is $(uname -m)"

# --- checkout -----------------------------------------------------------------------------------

if [ -z "$DIR" ]; then
  DIR=$(ask "Checkout directory?" "$HOME/personal-input-devices")
fi
DIR=${DIR/#\~/$HOME}
case "$DIR" in /*) ;; *) DIR="$PWD/$DIR" ;; esac
DIR=${DIR%/}

clone() {
  local ssh="git@github.com:$REPO.git" https="https://github.com/$REPO.git"
  say "cloning $REPO into $DIR"
  if [ "$DRY" = 1 ]; then
    printf '[dry-run] git clone %s %s  (fallback: %s)\n' "$ssh" "$DIR" "$https"
    return
  fi
  mkdir -p "$(dirname "$DIR")"
  # BatchMode: no password/host-key prompt that would hang without a terminal; fall back to https,
  # which uses the git credential helper (e.g. `gh auth setup-git`) for a private repo.
  if GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh} -o BatchMode=yes -o StrictHostKeyChecking=accept-new" \
    git clone "$ssh" "$DIR" </dev/null; then
    return
  fi
  warn "ssh clone failed, trying https"
  if command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
    gh auth setup-git || true # so the web app can push keymap changes over https
    git clone "$https" "$DIR" </dev/null || die "could not clone $REPO"
  else
    git clone "$https" "$DIR" || die "could not clone $REPO (private repo: set up an ssh key or run 'gh auth login')"
  fi
}

if [ -d "$DIR/.git" ]; then
  say "using the existing checkout $DIR (git state left as it is)"
  CLONED=0
elif [ -e "$DIR" ] && [ -n "$(ls -A "$DIR" 2>/dev/null)" ]; then
  die "$DIR exists but is not a git checkout; pass --dir with another path"
else
  command -v git >/dev/null 2>&1 || die "git is missing: run 'xcode-select --install' first"
  clone
  CLONED=1
fi

# --- release tarball ----------------------------------------------------------------------------

TMP=$(mktemp -d "${TMPDIR:-/tmp}/personal-input-devices.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/dl" "$TMP/x"

download_gh() {
  local pattern='personal-input-devices-*-macos-arm64.tar.gz'
  # shellcheck disable=SC2086 # no tag = latest release
  gh release download ${VERSION:+"$VERSION"} -R "$REPO" -p "$pattern" -D "$TMP/dl"
}

download_curl() {
  local api="https://api.github.com/repos/$REPO/releases" auth=() i=0 name url
  local token=${GITHUB_TOKEN:-${GH_TOKEN:-}}
  [ -n "$token" ] && auth=(-H "Authorization: Bearer $token")
  if [ -n "$VERSION" ]; then api="$api/tags/$VERSION"; else api="$api/latest"; fi
  curl -fsSL ${auth[@]+"${auth[@]}"} -H "Accept: application/vnd.github+json" "$api" -o "$TMP/release.json" \
    || { warn "GitHub API request failed (private repo: install gh and run 'gh auth login', or set GITHUB_TOKEN)"; return 1; }
  # plutil reads JSON and ships with macOS (no jq/python needed).
  while name=$(plutil -extract "assets.$i.name" raw -o - "$TMP/release.json" 2>/dev/null); do
    if [[ "$name" =~ $ASSET_RE ]]; then
      url=$(plutil -extract "assets.$i.url" raw -o - "$TMP/release.json")
      curl -fSL --progress-bar ${auth[@]+"${auth[@]}"} -H "Accept: application/octet-stream" "$url" -o "$TMP/dl/$name"
      return
    fi
    i=$((i + 1))
  done
  warn "no macos-arm64 asset in the release"
  return 1
}

if [ -n "$FROM" ]; then
  FROM=${FROM/#\~/$HOME}
  [ -f "$FROM" ] || die "$FROM not found"
  cp "$FROM" "$TMP/dl/"
elif command -v gh >/dev/null 2>&1 && gh auth status >/dev/null 2>&1; then
  say "downloading ${VERSION:-the latest} release with gh"
  download_gh || die "gh release download failed"
else
  say "downloading ${VERSION:-the latest} release with curl"
  download_curl || die "download failed"
fi

TARBALL=$(find "$TMP/dl" -maxdepth 1 -name '*.tar.gz' | head -n 1)
[ -n "$TARBALL" ] || die "no tarball downloaded"
tar -xzf "$TARBALL" -C "$TMP/x"
# Downloaded files may carry the quarantine flag, which would make Gatekeeper block the ad-hoc
# signed binaries.
xattr -dr com.apple.quarantine "$TMP/x" 2>/dev/null || true
REL_VERSION=$(cat "$TMP/x/VERSION" 2>/dev/null || basename "$TARBALL")
say "release $REL_VERSION"

FILES=(
  app/target/release/devices
  driver/build/personalinputd
  driver/build/listen
  driver/build/razercmd
)
NEW_BUNDLE="$TMP/x/service/build/$NAME.app"
for f in "${FILES[@]}" "service/build/$NAME.app/Contents/Resources/bundle.sha"; do
  [ -e "$TMP/x/$f" ] || die "the tarball has no $f"
done

# --- binaries into the checkout -----------------------------------------------------------------

# Copy next to the target, then rename: replacing a running binary in place can crash it.
put() { # put <src> <dst>
  if [ "$DRY" = 1 ]; then printf '[dry-run] copy %s -> %s\n' "${1#"$TMP/x/"}" "$2"; return; fi
  run mkdir -p "$(dirname "$2")"
  run rm -rf "$2.new"
  run cp -R "$1" "$2.new"
  run rm -rf "$2"
  run mv "$2.new" "$2"
}

say "copying binaries into $DIR"
for f in "${FILES[@]}"; do put "$TMP/x/$f" "$DIR/$f"; done
# The bundle too, so `make -C service install` in this checkout installs the same one.
put "$NEW_BUNDLE" "$DIR/service/build/$NAME.app"
run mkdir -p "$DIR/service/logs"

# --- app bundle ---------------------------------------------------------------------------------

APP="$APP_DIR/$NAME.app"
NEW_SHA=$(cat "$NEW_BUNDLE/Contents/Resources/bundle.sha")
OLD_SHA=$(cat "$APP/Contents/Resources/bundle.sha" 2>/dev/null || true)
PERMS=0
if [ ! -d "$APP" ]; then
  say "installing $APP"
  put "$NEW_BUNDLE" "$APP"
  PERMS=1
elif [ "$NEW_SHA" != "$OLD_SHA" ]; then
  say "the app changed (bundle.sha ${OLD_SHA:-none} -> $NEW_SHA): replacing $APP"
  put "$NEW_BUNDLE" "$APP"
  PERMS=1
else
  say "the app is unchanged (bundle.sha $NEW_SHA): keeping $APP and its permissions"
fi

# --- LaunchAgent (same logic as `make -C service install`) --------------------------------------

DOMAIN="gui/$(id -u)"
AGENT="$AGENT_DIR/$LABEL.plist"
TEMPLATE="$DIR/service/launchagent.plist"
if [ "$DRY" = 1 ] && [ ! -f "$TEMPLATE" ]; then
  printf '[dry-run] write %s from %s\n' "$AGENT" "$TEMPLATE"
  printf '[dry-run] launchctl bootout %s/%s; launchctl bootstrap %s %s\n' "$DOMAIN" "$LABEL" "$DOMAIN" "$AGENT"
else
  [ -f "$TEMPLATE" ] || die "$TEMPLATE is missing (is $DIR a checkout of $REPO?)"
  run mkdir -p "$AGENT_DIR"
  if [ "$DRY" = 1 ]; then
    printf '[dry-run] sed @APP@=%s @ROOT@=%s %s > %s.new\n' "$APP" "$DIR" "$TEMPLATE" "$AGENT"
    printf '[dry-run] if %s/%s is loaded and its plist is unchanged: launchctl kickstart -k %s/%s\n' "$DOMAIN" "$LABEL" "$DOMAIN" "$LABEL"
    printf '[dry-run] else: mv %s.new %s; launchctl bootout %s/%s; launchctl bootstrap %s %s\n' "$AGENT" "$AGENT" "$DOMAIN" "$LABEL" "$DOMAIN" "$AGENT"
  else
    sed -e "s#@APP@#$APP#g" -e "s#@ROOT@#$DIR#g" "$TEMPLATE" > "$AGENT.new"
    if launchctl print "$DOMAIN/$LABEL" >/dev/null 2>&1 && cmp -s "$AGENT.new" "$AGENT"; then
      rm -f "$AGENT.new"
      say "restarting the agent"
      launchctl kickstart -k "$DOMAIN/$LABEL"
    else
      mv -f "$AGENT.new" "$AGENT"
      say "loading the agent"
      launchctl bootout "$DOMAIN/$LABEL" 2>/dev/null || true
      # bootout returns before the old job is fully gone; bootstrap fails (error 5) until it is.
      ok=0
      for _ in 1 2 3 4 5 6 7 8 9 10; do
        if launchctl bootstrap "$DOMAIN" "$AGENT" 2>/dev/null; then ok=1; break; fi
        sleep 1
      done
      [ "$ok" = 1 ] || die "launchctl bootstrap $DOMAIN $AGENT failed"
    fi
  fi
fi

# --- next steps ---------------------------------------------------------------------------------

echo
say "installed $REL_VERSION into $DIR"
if [ "$CLONED" = 0 ]; then
  echo "    Your checkout was not updated. To get the matching configs and sources:"
  echo "      git -C \"$DIR\" pull"
fi
echo
if [ "$PERMS" = 1 ]; then
  cat <<EOF
*** Permissions needed: this is a new $NAME.app, so macOS has to allow it (again). ***
    System Settings -> Privacy & Security -> Input Monitoring  : enable $NAME
    System Settings -> Privacy & Security -> Accessibility     : enable $NAME
    If an old $NAME entry is already listed and enabled, remove it with "-" and add
    $APP again with "+" (the old grant belongs to the previous build).
    Then restart it: launchctl kickstart -k $DOMAIN/$LABEL

      open "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent"
      open "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
EOF
  case "$( [ "$DRY" = 0 ] && ask "Open Input Monitoring settings now? (y/n)" y)" in
  y|Y|yes|YES)
    open "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent" || true ;;
  esac
else
  echo "    Permissions are kept (same app bundle). Nothing to grant."
fi
echo
echo "    Web app: http://localhost:7700   (logs: $DIR/service/logs/)"
exit 0
}
