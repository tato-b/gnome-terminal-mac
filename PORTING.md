# GNOME Terminal on macOS

This is the source of GNOME Terminal 3.60.0 (tag `3.60.0`, GTK 3 and VTE) with
changes that make it a macOS app. It is not a rewrite: windows, menus,
Preferences, profiles and the command line are upstream's code. The upstream
history is kept, and the macOS changes are separate commits on top of the tag.
Changes in shared files are inside `#ifdef __APPLE__`, or don't matter on Linux.

- [How it works on macOS](#how-it-works-on-macos)
- [Feature inventory](#feature-inventory)
- [Dropped](#dropped)
- [Ubuntu's patches](#ubuntus-patches)
- [Patches to GTK and VTE](#patches-to-gtk-and-vte)
- [Known limitations](#known-limitations)
- [Tests](#tests)
- [Updating](#updating)

How it looks compared with Ubuntu is in [UI-PARITY.md](UI-PARITY.md).

## How it works on macOS

On Linux, GNOME Terminal is a server that the session bus starts, a small client
(`gnome-terminal`) and a process for Preferences. That design is kept:

| Linux | Here |
| --- | --- |
| Session bus, D-Bus activation | A private `dbus-daemon` inside the app, started by the server and stopped with it. The client launches the app if it isn't running (`src/terminal-macos.mm`) |
| Desktop file, icon | `GNOME Terminal.app`, bundle ID `io.github.tato-b.GnomeTerminal` |
| Preferences process | `GNOME Terminal Preferences.app` inside the app, no icon in the Dock |
| dconf | A readable file, `~/.config/glib-2.0/settings/keyfile` |
| Wayland/X11, client side decorations | GTK's Quartz backend with patches, and the theme, icons and font of Ubuntu 24.04. `src/terminal-macos-window.mm` does what the window manager does there: shadows, animations, window menu, placement. See [UI-PARITY.md](UI-PARITY.md) |
| systemd scopes, xdg-terminals, X11 startup IDs | Not needed, see [Dropped](#dropped) |

The app has all libraries inside and does not need Homebrew at run time. Building
does. It needs the macOS version that the Homebrew libraries were built for, or
later; the build prints which one that is.

Defaults that differ from upstream are in `macos/defaults.gschema.override`:
login shells (macOS sets up `PATH` in those), the Adwaita dark colors, the font
Ubuntu Mono 14, or Ubuntu Sans Mono if that isn't installed, and Ubuntu's own
overrides, like dark terminal windows.

## Feature inventory

Status:

- **works**: the same as on Linux
- **adapted**: does the same with what macOS has for it
- **off upstream**: not in upstream's stable releases either
- **dropped**: see [Dropped](#dropped)

Tested:

- **auto**: covered by `macos/tests`, which passes. These tests run the real app and
  send it synthetic key and mouse events, see [Tests](#tests)
- **manual**: tried by hand or looked at in a screenshot
- **no**: not tried. It is unchanged code that should work, nothing more

### Windows and tabs

| Feature | Status | Tested | Notes |
| --- | --- | --- | --- |
| Several windows, one process | works | auto | |
| Tabs: new, close, switch, move | works | auto | Keyboard, menu and mouse |
| Tab style: rounded and sliding, or flat | new | auto | Rounded is the default. Flat is upstream's, without changes. See [UI-PARITY.md](UI-PARITY.md#rounded-tabs) |
| Reorder tabs by dragging | works | auto | |
| Drag a tab to another window or out of the window | works | auto | Rounded tabs, also with the real pointer. Not tested with flat ones |
| Detach tab | works | auto | |
| Tab menu (right click), close button, tab list button | works | auto | The list button only in a screenshot |
| New tabs and windows start in the same directory | works | auto | From the shell's OSC 7, else from the process |
| Tab bar: automatic, always, never; position | works | auto | |
| Tab icons and progress set by programs | works | no | Progress was looked at in a rounded tab |
| New terminal in a window or tab | works | auto | |
| Sizes 80×24, 80×43, 132×24, 132×43 | works | auto | |
| Maximize, minimize, full screen | adapted | auto | Full screen is a macOS full screen space |
| Header bar, or a plain title bar (`headerbar` setting) | works | auto | Plain title bar not tried. GTK draws it, too |
| Menu bar in the window | works | auto | In addition to the one at the top of the screen. Off at first |
| Menu bar at the top of the screen | adapted | auto | All upstream menus, plus Application and Window |
| Confirmation when closing with running programs | works | auto | Also for Quit |
| Info bars: exited, could not start, relaunch | works | auto | |
| Light, dark, or system theme | adapted | auto | For terminal windows; Preferences always follow the system, as on Ubuntu 24.04. "System" follows the macOS appearance; the switch itself was not tried |
| Window menu (right click on the header bar) | adapted | auto | The one of GNOME Shell |
| Dock icon menu, reopening from the Dock | adapted | auto | New Window, Preferences |

### Terminal

| Feature | Status | Tested | Notes |
| --- | --- | --- | --- |
| Shell, job control, `TERM`, `COLORTERM`, `VTE_VERSION` | works | auto | `LANG` is set from the macOS language if it is missing |
| 16, 256 and 24-bit colors, all attributes | works | auto | |
| Unicode, wide characters, emoji | works | auto | |
| Right-to-left text, Arabic shaping | works | no | VTE is built with FriBidi |
| Scrollback, with keys and the mouse wheel | works | auto | Smooth scrolling with a trackpad was not tried |
| Rewrap on resize | works | auto | |
| Maximize next to a panel of another app | works | auto | macOS only knows about the menu bar and the Dock. If [Rectangle](https://rectangleapp.com) is installed, its gaps at the edges of the screen are left free, on each display and without a restart, so the result is the same as with Maximize in Rectangle. It counts as maximized whichever did it. Not taken over: the space for Stage Manager and "todo" windows, and gaps between windows |
| Resizing at the edges and corners | works | auto | With the real pointer, see `resize_edges`. macOS only does it from the inside of windows like these, and its way needs events that GTK handles itself, so GTK does the resizing |
| Copy, Copy as HTML, Paste, Paste as Filenames | works | auto | HTML needed a VTE patch. Paste as Filenames was not tried |
| Bracketed paste | works | auto | |
| Selection with double and triple click | works | auto | |
| Primary selection (middle button paste) | adapted | auto | Works inside the app; macOS has no such thing between apps |
| Drop files, links, text | works | auto | File names are quoted |
| Find: next, previous, case, whole word, regular expression, wrap | works | auto | Case, word and wrap options not tried |
| Links found in the text, explicit ones (OSC 8) | adapted | auto | Ctrl+click opens the default browser |
| Numbers in the context menu (hexadecimal and so on) | works | no | |
| Read-only, reset, reset and clear | works | auto | |
| Zoom | works | auto | |
| Bell | adapted | no | The macOS alert sound |
| Input methods, dead keys, emoji picker | adapted | no | Through macOS |
| Option key as Alt | adapted | auto | New setting: both, left, right or none. With "none", Option types special characters |
| Shortcuts and control keys with all keyboard layouts | works | auto | All layouts that come with macOS. The letter counts that the layout has; if it has no Latin letters, it is the one of the key on the last Latin layout, like on Ubuntu. As there, Alt with a non-Latin letter sends Escape and that letter. Different: a shortcut that is set with a non-Latin layout is saved with the Latin letter, so that it works with all of them. Not tried with input methods |
| Proxy environment variables | adapted | no | From the macOS network settings |
| SIXEL images | off upstream | – | VTE 0.84 no longer contains it; upstream hides the option |
| Save contents, Export, Print | off upstream | – | Only compiled into development versions |
| Set Title | off upstream | – | No longer in 3.60. Programs, and `--title`, can set it |

### Shortcuts

All of upstream's shortcuts have upstream's defaults, and can be changed in
Preferences (auto): Ctrl+Shift+T/N/W/Q, Ctrl+Shift+C/V, Ctrl+Shift+F/G/H/J,
Ctrl+Page Up/Down, Ctrl+Shift+Page Up/Down, Alt+1…9, 0, F11, Ctrl+Plus/Minus/0,
Shift+F10 for the context menu, and F10 for the menu if that is enabled. Those
that are disabled at first are the same as well: Copy as HTML, Select All,
Preferences, Show Menubar, Read-Only, Reset, Reset and Clear, Detach Tab,
Switch to Tab 11 to 35, Switch to the Last Tab, Help, and the header bar menu.

The usual macOS ones work **in addition**: Cmd+C, V, A, T, N, W, F, G, Shift+G,
Plus, Minus, 0, M, Comma, H, Q and Ctrl+Cmd+F. They can't collide with anything,
as terminals have no use for Cmd.

### Preferences

| Page | Settings | Status | Tested |
| --- | --- | --- | --- |
| General | Show menubar by default, mnemonics, menu accelerator key, theme variant, open new terminals in, new tab position | works | auto: theme variant, new terminals in. Others not |
| General | Use Option key as Alt | new | auto |
| General | Tab style | new | auto |
| General | Always check if default terminal, Set as default terminal | adapted | manual. Default for opening scripts and programs in Finder; actually setting it was not tried |
| Shortcuts | Enable shortcuts, list of shortcuts | works | auto; editing one by hand |
| Profiles | New, clone, rename, delete, set as default | works | auto, except set as default |
| Text | Initial size, custom font, cell spacing, blinking text, cursor shape and blinking, bell, profile ID | works | auto: size, font, cell spacing, cursor shape. Others not |
| Colors | System theme, built-in schemes, default/bold/cursor/highlight colors, transparency, palettes, bold in bright colors | works | auto: background color, transparency. Others not |
| Scrolling | Scroll bar, scroll on output/keystroke/paste, limit | works | auto: scroll bar, limit |
| Command | Login shell, custom command, preserve directory, when the command exits | works | auto, except preserve directory |
| Compatibility | Backspace, Delete, encoding, ambiguous-width characters, reset | works | auto: Backspace, encoding |

There is one more color scheme and palette, **Adwaita dark**, which is also the
default. All of upstream's are still there. Settings without a place in
Preferences (`confirm-close`, `tab-policy`, `tab-position`, `headerbar`,
`unified-menu`, `shell-integration-enabled`, `context-info`, `word-char-exceptions`,
`enable-bidi`, `enable-shaping`, `rewrap-on-resize`) work too; the
[README](README.md) shows how to change them.

### Command line

| Option | Status | Tested | Notes |
| --- | --- | --- | --- |
| `--window`, `--tab`, `--window-with-profile`, `--tab-with-profile` | works | auto | As upstream: outside of GNOME Terminal, `--tab` opens a window |
| `--geometry`, `--maximize`, `--full-screen` | works | auto | |
| `--show-menubar`, `--hide-menubar`, `--active` | works | auto | Only that they are accepted |
| `--profile`, `--title`, `--working-directory`, `--zoom` | works | auto | |
| `-- COMMAND`, `-e`, `--wait` with the exit status | works | auto | |
| `--fd`, `--no-environment`, `--print-environment` | works | no | |
| `--load-config` | works | auto | `--save-config` is off upstream |
| `--preferences`, `--version`, `--help…`, `--quiet`, `--verbose` | works | auto | Quiet and verbose not tried |
| `--role`, `--class`, `--name` | dropped | – | Accepted, but without effect |
| `--display`, `--sm-client-…` | dropped | – | |
| Manual page, help in all languages | adapted | auto | Help is converted to HTML and opens in the browser |

### Desktop integration

| Feature | Status | Tested | Notes |
| --- | --- | --- | --- |
| "Open in Terminal" in the file manager (Nautilus extension) | adapted | auto | Finder: Services › Open in GNOME Terminal, or … Tab. Also "Open With" for folders, and dropping them on the Dock icon. Tested by calling the service, not in Finder |
| Search provider: find open terminals | adapted | auto | Spotlight. It knows title, directory and program of each terminal. As the index is on disk, it leaves out arguments of commands and text from the terminal, which upstream has. Tested through its API, not in Spotlight's window |
| Default terminal (xdg-terminal-exec) | adapted | manual | See Preferences › General |
| Launcher actions: New Window, Preferences | adapted | auto | Dock menu |
| Translations | works | manual | German tried. Includes GTK's own texts and the help |
| Accessibility | works | no | The keyboard works; screen readers don't, see limitations |

## Dropped

| Feature | Reason |
| --- | --- |
| A systemd scope for each tab | Separates resource limits and out-of-memory kills by tab. There is no systemd, nor anything a program could use the same way |
| `--display`, `--role`, `--class`, `--name`, X11 session management, startup notification | About X11 and its window managers. macOS doesn't have window roles or classes; apps are known by their bundle ID |
| Installing an entry into `xdg-terminals` | Read by Linux desktops only. Replaced by the macOS default handler |
| `OnlyShowIn`, `apt:` links, a different font for Arabic (Ubuntu patches) | See below |

## Ubuntu's patches

From the packaging of gnome-terminal in Ubuntu. The commits keep their authors.

| Patch | |
| --- | --- |
| Restore transparency | included |
| Extra padding around transparent terminals | included |
| Style classes and CSS names for some widgets | included |
| Background under the scroll bar | included |
| Links to Launchpad bugs (`lp: #123`) | included |
| Fallback for the current directory without OSC 7 | included, with `libproc` instead of `/proc` |
| `apt:` links | not included: there is no apt to open them |
| `OnlyShowIn` in the desktop file | not included: there is no desktop file |
| DejaVu as the system font for Arabic | not included: about a font of Ubuntu's |

## Patches to GTK and VTE

In `macos/patches`, applied to the released tarballs (GTK 3.24.52, VTE 0.84.3),
whose checksums are in `macos/deps.sh`.

| Patch | |
| --- | --- |
| gtk 0001, 0002 | Backports from GTK's own repository: focus of dialogs, and of the main window after them |
| gtk 0003 | Option as Alt for each side; Ctrl and Alt shortcuts with non-Latin layouts |
| gtk 0004 | Windows with client side decorations: native shadow, frame without invisible margins, seen as normal windows by window managers |
| gtk 0005 | Maximize, full screen and minimize requested before a window is shown; restoring minimized windows |
| gtk 0006 | Theme, icons and font from the GNOME settings, animations from "Reduce motion" |
| gtk 0007 | Hooks for the window menu and the bell; tiled windows; states of windows that stay above or below; menus with the shadow of the theme |
| gtk 0008 | Names of keys as text |
| gtk 0009 | Resizing at the edges, from an invisible border around the window that is as wide as on Ubuntu, in steps of character cells |
| gtk 0010 | Work area from the application; windows that something else maximized count as maximized |
| gtk 0011 | Focus for the window that the user clicks or picks in a window switcher. It could be in front without the focus, with a hollow cursor |
| gtk 0012 | Shortcuts and control keys with all keyboard layouts. Those with Shift did nothing on keys that have the same character with and without it, and some control keys sent the wrong character |
| vte 0001 | Stack overflow with a high limit of open files |
| vte 0002 | HTML on the clipboard as UTF-8, so that other apps can read it |
| vte 0003 | Fast programs lost output that they wrote within milliseconds, and saw a wrong size of the terminal |

## Known limitations

- Panels of other apps that stay on top in full screen cover a part of the terminal
  there. Full screen always uses the whole screen.
- **Screen readers.** GTK 3 has no accessibility support on macOS, so VoiceOver
  can't read what is in the windows. This is true for all GTK 3 apps.
- **Privacy permissions.** Programs in the terminal ask for access to folders,
  the camera and so on as "GNOME Terminal". macOS remembers that by the signature
  of the app, so sign it with your own certificate, see the [README](README.md#signing).
- **Not notarized.** Fine on the Mac it was built on. A copy that was downloaded
  to another one is blocked by Gatekeeper at first.
- **F11** is Show Desktop in macOS. Turn that off in System Settings › Keyboard ›
  Keyboard Shortcuts › Mission Control, or use Ctrl+Cmd+F.
- **Transparent terminals** show a faint shadow around text, since macOS derives
  the shadow of the window from what is drawn.
- **Settings changed outside** of an open Preferences window (with `gsettings`)
  apply to terminals at once, but the window shows them only when opened again.
  That is so on Linux, too.
- **Private functions.** Scaling windows for the animations, and the parameters
  of the shadow, use functions of macOS that are not documented. If they go away,
  windows have the normal shadow and appear without animations.
- **The app icon** has its own shape because of a key in `Info.plist` that is not
  documented either (`_ISIconRecipe`, see `macos/bundle.py`). A macOS that doesn't
  have that recipe anymore puts the icon on a gray plate again. If it only names
  things inside the recipe differently, the icon could be empty; the test `app_icon`
  finds both.
- **Two copies of the app** with the same ID, like an installed one and the one in
  the build directory: Spotlight then accepts terminals from neither. The build
  and the tests unregister theirs. If you start it by hand, `macos/build.sh --install`
  or a test run cleans up.
- **Apple silicon** is the only architecture that this was built and tried on.

## Tests

`macos/tests/run.sh` tests the built app, or only some tests with
`macos/tests/run.sh NAME...`. The names are in `macos/tests/test_app.py`.
`GT_TEST_APP` is the path of another app to test. `spotlight` needs that if the app
is installed, and is skipped otherwise, see [limitations](#known-limitations). A GTK
module is loaded into a separate instance of the app, with its own settings,
clipboard and bus. It posts key and mouse events, and reads widgets, text and
pixels. Its windows stay behind all others, so that one can go on working, and
links are recorded instead of opened.

`resize_edges` and `tabs_real_pointer` are different. Events that are sent to the app
skip how the system finds the window under the pointer and what it does at the edges, so
these tests move the real pointer, with `macos/tests/pointer.m`. That takes about a
minute, with the window in front, and then the pointer and the focus go back. They never
click on windows of other apps. They are skipped if somebody used the mouse or the keyboard in the last 20 seconds,
if the terminal that runs it may not control the computer (System Settings > Privacy &
Security > Accessibility), or with `GT_TEST_POINTER=0`.

The tests don't depend on the current keyboard layout, and don't change it. The app gets
another one from `macos/tests/layout.m`: U.S., or the one in `GT_TEST_LAYOUT`, like
`Greek`. Text then doesn't go through the text input of macOS, unless `GT_TEST_LAYOUT` is
empty. `macos/tests/keys.m` is for `keyboard_layouts_table`: it presses all keys with all layouts,
without a window.

`fullscreen` only runs when asked for, because the screen switches to another space.

What this can't show: real keyboards and input methods, drags between apps, other apps such as Finder and Spotlight, and sound.

To see what the app does, build with `GT_DEBUG=1`, and start
`GNOME_TERMINAL_DEBUG=all "build/macos/GNOME Terminal.app/Contents/MacOS/gnome-terminal-server"`.

## Updating

Rebase the commits after the tag onto a newer 3.x tag, and set the versions and
checksums in `macos/deps.sh`. VTE must be new enough for GNOME Terminal
(`vte_req_version` in `meson.build`) and still support GTK 3.
