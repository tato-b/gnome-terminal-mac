#!/bin/bash
# Builds "GNOME Terminal.app" from a clean checkout:
#
#   macos/build.sh             everything; the app ends up in build/macos
#   macos/build.sh --install   also copies it to ~/Applications and links the
#                              gnome-terminal command into ~/.local/bin, and
#                              its manual page into ~/.local/share/man
#
# Environment:
#   SIGN_IDENTITY   code signing identity from your keychain, "-" for ad-hoc
#                   (default: "GNOME Terminal Local Signing" if there is one)
#   INSTALL_DIR     where --install puts the app (default: ~/Applications)
#   BIN_DIR         where --install puts the command (default: ~/.local/bin)
#   GT_DEBUG=1      build with GNOME_TERMINAL_DEBUG support
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
source "$here/common.sh"

install=no
for arg; do
  case $arg in
    --install) install=yes ;;
    -h|--help) sed -n '2,14s/^# \{0,1\}//p' "$0"; exit 0 ;;
    *) die "Unknown argument: $arg" ;;
  esac
done

[ "$(uname -s)" = Darwin ] || die "This builds the macOS app"
xcode-select -p >/dev/null 2>&1 || die "Install the command line tools first: xcode-select --install"
[ -x "$BREW/bin/brew" ] || die "Homebrew is needed to build, see https://brew.sh"

say "Checking Homebrew packages"
missing=()
while read -r formula; do
  [ -d "$BREW/opt/$formula" ] || missing+=("$formula")
done < <(sed -n 's/^brew "\(.*\)"$/\1/p' "$here/Brewfile")
if [ ${#missing[@]} -gt 0 ]; then
  say "Installing ${missing[*]}"
  "$BREW/bin/brew" install "${missing[@]}"
fi

"$here/deps.sh"

OBJ=$WORK/obj/gnome-terminal
STAGE=$WORK/stage
options=(-Ddocs=true -Dnautilus_extension=false -Dsearch_provider=false
         -Ddbg="$([ "${GT_DEBUG:-}" = 1 ] && echo true || echo false)")
if [ -f "$OBJ/build.ninja" ]; then
  meson configure "$OBJ" "${options[@]}" >/dev/null
else
  say "Configuring gnome-terminal"
  meson setup "$OBJ" "$ROOT" --prefix="$STAGE" --libdir=lib --libexecdir=libexec \
    --buildtype=release "${options[@]}" > "$WORK/gnome-terminal.log" 2>&1 ||
    { tail -40 "$WORK/gnome-terminal.log"; die "configure failed"; }
fi
say "Building gnome-terminal"
rm -rf "${WORK:?}/stage"
ninja -C "$OBJ" install > "$WORK/gnome-terminal.log" 2>&1 ||
  { grep -A8 -E 'error:|FAILED' "$WORK/gnome-terminal.log" | head -60
    die "build failed, see $WORK/gnome-terminal.log"; }

APP="$WORK/$APP_NAME.app"
if [ -z "${SIGN_IDENTITY:-}" ]; then
  # By hash, and without -v: self-signed certificates don't count as valid there
  SIGN_IDENTITY=$(security find-identity -p codesigning 2>/dev/null |
    awk -v name="\"$SIGN_IDENTITY_NAME\"" 'index($0, name) { print $2; exit }')
  if [ -n "$SIGN_IDENTITY" ]; then
    say "Signing with \"$SIGN_IDENTITY_NAME\""
  else
    SIGN_IDENTITY=-
    say "Signing ad-hoc: there is no \"$SIGN_IDENTITY_NAME\" in the keychain."
    say "macOS will forget the app's privacy permissions after each build, see README.md"
  fi
fi
version=$(sed -n "s/^  version: '\(.*\)',$/\1/p" "$ROOT/meson.build" | head -1)
build=$(git -C "$ROOT" rev-list --count "$version..HEAD" 2>/dev/null || echo 0)
say "Creating the app"
"$BREW/bin/python3" "$here/bundle.py" --app "$APP" --stage "$STAGE" --prefix "$PREFIX" \
  --brew "$BREW" --source "$ROOT" --bundle-id "$BUNDLE_ID" \
  --version "$version" --build "$version.$build" --sign "$SIGN_IDENTITY"
say "Built $APP"

if [ "$install" = yes ]; then
  dir=${INSTALL_DIR:-$HOME/Applications}
  bin=${BIN_DIR:-$HOME/.local/bin}
  mkdir -p "$dir" "$bin"
  if pgrep -qf "^$dir/$APP_NAME.app/Contents/MacOS/gnome-terminal-server"; then
    die "GNOME Terminal is running. Close its windows, then run this again."
  fi
  rm -rf "${dir:?}/${APP_NAME:?}.app"
  ditto "$APP" "$dir/$APP_NAME.app"
  ln -sf "$dir/$APP_NAME.app/Contents/MacOS/gnome-terminal" "$bin/gnome-terminal"
  # man looks next to the directories in $PATH
  man=${bin%/*}/share/man/man1
  mkdir -p "$man"
  ln -sf "$dir/$APP_NAME.app/Contents/Resources/share/man/man1/gnome-terminal.1" "$man/gnome-terminal.1"
  # Makes Finder and the Services menu notice it, but not the one in the build directory
  lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
  "$lsregister" -u "$APP" "$APP/Contents/Helpers/GNOME Terminal Preferences.app" >/dev/null 2>&1 || true
  "$lsregister" -f "$dir/$APP_NAME.app"
  say "Installed $dir/$APP_NAME.app and $bin/gnome-terminal"
fi
