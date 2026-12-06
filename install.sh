#!/bin/bash
# Installs MenuDots on this Mac and starts it.
#
#   curl -fsSL https://raw.githubusercontent.com/RahimjonovBoburjon/MenuDots/main/install.sh | bash
#
# Downloads the latest release into /Applications (or ~/Applications when /Applications is
# not writable). If there is no release to download, it builds from source instead.
#
# Options:
#   --source      build from source (needs the Xcode Command Line Tools). Run from a clone,
#                 it builds that clone; otherwise it downloads the latest source first.
#   --app <path>  install an already built MenuDots.app (used by ./build.sh install)
#
# Pass options through the pipe like this: ... | bash -s -- --source

set -euo pipefail

REPO="RahimjonovBoburjon/MenuDots"
NAME="MenuDots"
BUNDLE_ID="local.menudots"

say() { printf '\033[1;34m==>\033[0m \033[1m%s\033[0m\n' "$*"; }
die() { printf '\033[1;31mError:\033[0m %s\n' "$*" >&2; exit 1; }

# The folder of this script when it runs from a clone; empty when piped from curl.
checkout_dir() {
  local src="${BASH_SOURCE[0]:-}"
  [[ -n "$src" && -f "$src" ]] || return 0
  local dir
  dir=$(cd "$(dirname "$src")" && pwd)
  if [[ -f "$dir/build.sh" && -d "$dir/Sources" ]]; then echo "$dir"; fi
}

download_release() {
  say "Downloading the latest release…"
  if ! curl -fsSL "https://github.com/$REPO/releases/latest/download/$NAME.zip" -o "$TMP/$NAME.zip" 2>/dev/null; then
    # A private repository: a signed-in GitHub CLI can still download it.
    command -v gh >/dev/null 2>&1 &&
      gh release download --repo "$REPO" --pattern "$NAME.zip" --dir "$TMP" --clobber </dev/null >/dev/null 2>&1 ||
      return 1
  fi
  ditto -x -k "$TMP/$NAME.zip" "$TMP/release" || return 1
  [[ -d "$TMP/release/$NAME.app" ]] || return 1
  APP="$TMP/release/$NAME.app"
}

build_from_source() {
  xcode-select -p >/dev/null 2>&1 ||
    die "Building needs the Xcode Command Line Tools. Install them with: xcode-select --install  and then run this again."
  local dir
  dir=$(checkout_dir)
  if [[ -z "$dir" ]]; then
    say "Downloading the source code…"
    GIT_TERMINAL_PROMPT=0 git clone --quiet --depth 1 "https://github.com/$REPO.git" "$TMP/src" </dev/null 2>/dev/null ||
      { command -v gh >/dev/null 2>&1 && gh repo clone "$REPO" "$TMP/src" -- --quiet --depth 1 </dev/null; } ||
      die "Could not download the source code."
    dir="$TMP/src"
  fi
  say "Building (this takes a minute)…"
  "$dir/build.sh" </dev/null
  APP="$dir/build/$NAME.app"
}

main() {
  [[ "$(uname -s)" == Darwin ]] || die "MenuDots runs on macOS only."
  local major
  major=$(sw_vers -productVersion | cut -d. -f1)
  (( major >= 14 )) || die "MenuDots needs macOS 14 (Sonoma) or later."

  APP=""
  local from_source=0
  while (( $# )); do
    case "$1" in
      --source) from_source=1 ;;
      --app) [[ $# -ge 2 ]] || die "--app needs a path"; APP="$2"; shift ;;
      *) die "Unknown option: $1 (see the top of install.sh)" ;;
    esac
    shift
  done

  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT

  if [[ -z "$APP" ]]; then
    if (( from_source )); then
      build_from_source
    elif ! download_release; then
      say "No release to download; building from source instead."
      build_from_source
    fi
  fi
  [[ -d "$APP" ]] || die "Not an app: $APP"

  local dest=/Applications
  if [[ ! -w "$dest" ]]; then dest="$HOME/Applications"; mkdir -p "$dest"; fi

  if pgrep -x "$NAME" >/dev/null; then
    say "Quitting the running ${NAME}…"
    pkill -x "$NAME" || true
    for _ in {1..25}; do pgrep -x "$NAME" >/dev/null || break; sleep 0.2; done
  fi

  say "Installing to ${dest}…"
  rm -rf "${dest:?}/$NAME.app"
  ditto "$APP" "$dest/$NAME.app"
  xattr -dr com.apple.quarantine "$dest/$NAME.app" 2>/dev/null || true

  # Every build has its own ad-hoc signature, so permissions granted to an earlier copy no
  # longer apply. Clearing them makes macOS ask again instead of showing a stale switch.
  tccutil reset Accessibility "$BUNDLE_ID" >/dev/null 2>&1 || true
  tccutil reset ScreenCapture "$BUNDLE_ID" >/dev/null 2>&1 || true

  open "$dest/$NAME.app"
  say "Done. Look for ••• in your menu bar."
  echo "    - Allow Accessibility when macOS asks (required)."
  echo "    - Optional: right-click ••• > Show Real Icons, to see real menu bar icons."
}

# Everything runs from main, so bash has read the whole script before anything runs,
# even when it arrives through a pipe.
main "$@"
