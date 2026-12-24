# Shared settings of the macOS build scripts. Sourced, not run.

ROOT=$(cd "$here/.." && pwd)
WORK=${GT_BUILD_DIR:-$ROOT/build/macos}
DOWNLOADS=$WORK/downloads
PREFIX=$WORK/prefix
BREW=${HOMEBREW_PREFIX:-$(/opt/homebrew/bin/brew --prefix 2>/dev/null || brew --prefix)}

# Where to install the Mac app, and what it is called
APP_NAME="GNOME Terminal"
BUNDLE_ID=io.github.tato-b.GnomeTerminal
SIGN_IDENTITY_NAME=${SIGN_IDENTITY_NAME:-GNOME Terminal Local Signing}
export MACOSX_DEPLOYMENT_TARGET=${MACOSX_DEPLOYMENT_TARGET:-$(sw_vers -productVersion | cut -d. -f1).0}

export PATH="$BREW/bin:$BREW/opt/gettext/bin:$BREW/opt/libxslt/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export PKG_CONFIG_PATH="$PREFIX/lib/pkgconfig:$BREW/lib/pkgconfig:$BREW/share/pkgconfig:$BREW/opt/icu4c/lib/pkgconfig:$BREW/opt/libxml2/lib/pkgconfig"
export CPATH="$BREW/include"
export LIBRARY_PATH="$BREW/lib"
export XML_CATALOG_FILES="$BREW/etc/xml/catalog"
unset CFLAGS CXXFLAGS LDFLAGS OBJCFLAGS OBJCXXFLAGS

lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# Starting an app registers it. While two apps with the same ID are registered,
# Spotlight rejects what both of them send, so the one in the build directory
# must not stay registered next to the installed one.
unregister_build() {
  "$lsregister" -u "$WORK/$APP_NAME.app/Contents/Helpers/GNOME Terminal Preferences.app" >/dev/null 2>&1 || true
  "$lsregister" -u "$WORK/$APP_NAME.app" >/dev/null 2>&1 || true
}

say() { printf '==> %s\n' "$*"; }
die() { printf 'error: %s\n' "$*" >&2; exit 1; }
