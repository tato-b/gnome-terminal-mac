# Runs the built app as a separate instance, for the tests: own bus, own
# settings, and with a module inside that inspects and controls it.
# Usage: source macos/tests/env.sh
#
#   gtt [gnome-terminal options]   like gnome-terminal
#   ctl COMMAND...                 talks to the module, see gt-test-module.m
#   P=preferences ctl COMMAND...   same, for the preferences process

here=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
source "$here/common.sh"
APP=${GT_TEST_APP:-$WORK/$APP_NAME.app}
T=${GT_TEST_DIR:-$WORK/test}
mkdir -p "$T/run" "$T/config" "$T/shots"

module=$T/libgttest.dylib
if [ ! -f "$module" ] || [ "$here/tests/gt-test-module.m" -nt "$module" ]; then
  cc -dynamiclib -o "$module" "$here/tests/gt-test-module.m" -fno-objc-arc -Wall \
    $(pkg-config --cflags --libs gtk+-3.0 vte-2.91 gmodule-2.0) -framework Cocoa -framework Carbon -framework CoreSpotlight \
    -install_name @rpath/libgttest.dylib || return 1
  for lib in $(otool -L "$module" | awk '$1 ~ "^/" && $1 !~ "^/(usr/lib|System)/" {print $1}'); do
    install_name_tool -change "$lib" "@rpath/${lib##*/}" "$module" 2>/dev/null
  done
  codesign -f -s - "$module" 2>/dev/null
fi

pointer=$T/pointer
if [ ! -f "$pointer" ] || [ "$here/tests/pointer.m" -nt "$pointer" ]; then
  cc -o "$pointer" "$here/tests/pointer.m" -fobjc-arc -Wall -framework Cocoa || return 1
fi

# The tests have a keyboard layout of their own. An empty GT_TEST_LAYOUT is the
# one that is in use.
export GT_TEST_LAYOUT=${GT_TEST_LAYOUT-US}
[ -n "$GT_TEST_LAYOUT" ] || unset GT_TEST_LAYOUT
export GT_TEST_LAYOUT_LIB=$T/layout.dylib
if [ ! -f "$GT_TEST_LAYOUT_LIB" ] || [ "$here/tests/layout.m" -nt "$GT_TEST_LAYOUT_LIB" ]; then
  cc -dynamiclib -o "$GT_TEST_LAYOUT_LIB" "$here/tests/layout.m" -fobjc-arc -Wall \
    -framework Foundation -framework Carbon || return 1
fi

keys=$T/keys
if [ ! -f "$keys" ] || [ "$here/tests/keys.m" -nt "$keys" ]; then
  cc -o "$keys" "$here/tests/keys.m" -Wall -Wno-deprecated-declarations \
    $(pkg-config --cflags --libs gtk+-3.0 vte-2.91) -framework Cocoa -framework Carbon || return 1
fi

# The socket path must be short
export GNOME_TERMINAL_MACOS_RUNTIME_DIR=${GT_TEST_RUN:-$T/run}
export GT_TEST_SOCKET_DIR=$GNOME_TERMINAL_MACOS_RUNTIME_DIR
export XDG_CONFIG_HOME=$T/config
export GTK_MODULES=$module
# Instead of the settings of the real Rectangle. If the file doesn't exist, there are none
export GNOME_TERMINAL_MACOS_RECTANGLE_SETTINGS=${GT_TEST_RECTANGLE-$T/rectangle.plist}
[ -n "$GNOME_TERMINAL_MACOS_RECTANGLE_SETTINGS" ] || unset GNOME_TERMINAL_MACOS_RECTANGLE_SETTINGS
# The shells in the tests are the real ones, keep their history clean
export HISTFILE=/dev/null

gtt() { DYLD_INSERT_LIBRARIES=$GT_TEST_LAYOUT_LIB "$APP/Contents/MacOS/gnome-terminal" "$@"; }
ctl() { python3 "$here/tests/ctl.py" "$@"; }
unset XDG_DATA_DIRS
