# Look and behavior compared with Ubuntu 24.04

The goal is a window that can't be told from the terminal of a stock Ubuntu 24.04
session (GNOME 46, Wayland, GNOME Terminal 3.52.0). The code here is 3.60.0; its
header bar, tab, menu and dialog files are the same as in 3.52.0, except where noted.

**Sources**

| | |
| --- | --- |
| Theme | `yaru-theme-gtk`, `-icon`, `-sound`, `-gnome-shell` 24.04.2-0ubuntu1. The app has the GTK theme of that package itself, unchanged |
| Fonts | `fonts-ubuntu` 0.869+git20240321-0ubuntu1 |
| Settings | `10_ubuntu-settings.gschema.override` in `ubuntu-settings` 24.04.3 |
| Window manager | Sources of `gnome-shell` 46.0-0ubuntu5 (`js/ui/windowManager.js`, `windowMenu.js`) and `mutter` 46.0-1ubuntu9 (`src/core/place.c`, `constraints.c`) |
| Terminal | Sources of `gnome-terminal` 3.52.0-1ubuntu2 with Ubuntu's patches |
| Screenshots | [A] <https://askubuntu.com/q/1520952> (terminal), [B] <https://askubuntu.com/q/1511736> (Preferences, light), [C] <https://bugs.launchpad.net/bugs/2064695> (24.04 with the Cinnamon desktop), [D] <https://askubuntu.com/q/1531120> (another GTK 3 app), [E] <https://itsfoss.com/ubuntu-app-icon-missing/> (the dock with a running terminal) |

There was no screenshot of a 24.04 terminal with several tabs. The values for tabs
are from the theme. B shows the tabs of Preferences, which have the same style;
shape, active tab and label were compared with those.

**Tabs are the exception.** By default they are rounded and slide, which is
deliberately different from 24.04. They look like those of newer Ubuntu releases, see
[Rounded tabs](#rounded-tabs). For the tabs of 24.04, set Preferences › General ›
Tab style to Flat. The table of tabs below is about that style.

**States**

| | |
| --- | --- |
| same | Compared with a screenshot of Ubuntu 24.04, and equal |
| as in source | The value or rule is from Ubuntu's source, and was measured or tested here. No screenshot shows it |
| same code | Ubuntu's own theme file or upstream's code does it. It was looked at here, but not measured, and no screenshot shows it |
| differs, not tested | With the reason |

## Flat tabs, and corners

Sizes are in logical pixels.

| | Ubuntu 24.04 | Here | |
| --- | --- | --- | --- |
| Shape of tabs | Rectangles without a background. **Not rounded** | Same | same |
| Corner radius of tabs | 0 | 0 | as in source |
| Active tab | Line of 3 px at the bottom, `#E95420` | 3 px, `#E95420` | same |
| Tab under the pointer | Line of 3 px, `#181818` (dark), `#C7C7C7` (light) | Same, seen in dark | same code |
| Tab in a window without focus | No line below other tabs, gray label | Same | same code |
| Height of the tab bar | 41 (30 + 3 + 4 padding, borders) | 41 | as in source |
| Width | All equal, filling the bar | 3 tabs in 814: 244 each | as in source |
| Space between tabs | 4 + 4 margin, 1 + 1 border | 10 | as in source |
| Padding | 3 / 12 / 4 / 12 | Same | same code |
| Close button | 20 × 20 icon, flat, 30% gray until the pointer is on it, at the right | Same | same code |
| Label | Ubuntu Sans 11, regular, centered | Same | same |
| Tab while dragged | Follows the pointer, others move aside at once | Same | same code |
| Window corners at the top | 12 | 12 | as in source |
| Window corners at the bottom | **0, they are square** | 0 | as in source |
| Corners when maximized or tiled | 0 | 0 | as in source |
| Height of the header bar | 47 with its border | 47 | as in source |
| Default size | 80 × 24 characters | 80 × 24. 814 × 577 with Ubuntu Mono 14 | as in source |

## Rounded tabs

The default, and **not what Ubuntu 24.04 has**. The model is `AdwTabBar`, as in Ptyxis,
the terminal of Ubuntu since 25.10. That needs GTK 4, so `src/terminal-tab-bar.cc` has
its calculations and behavior in GTK 3.

**Sources:** libadwaita 1.9.0 (`adw-tab-box.c`, `adw-tab.c`, `_tab-view.scss`), libhandy
1.8.3 for what GTK 3 needs, Ptyxis 50.1, and the colors of the Yaru theme in the app.
**Picture:** Ptyxis 50 on Ubuntu 26.04, from
<https://ubuntuhandbook.org/index.php/2026/02/ubuntus-default-terminal-ptyxis-50-adds-per-tab-profile-support/>.

| | AdwTabBar in Ptyxis | Here | |
| --- | --- | --- | --- |
| Height of a tab | 34, with 3 above and below | Same | Same in the picture |
| Corner radius | 9 | 9 | as in source |
| Space between tabs, and at the ends | 5, and 6 | Same | Same in the picture |
| Width | All equal, at least 118 + 8. Then the bar scrolls, with faded ends | Same | as in source |
| Current tab | Text color with 10% | Same | Same in the picture |
| Pointer on a tab, pressed, current with pointer, current pressed | 7%, 16%, 13%, 19% | Same | as in source |
| Window without focus | Tabs with half the opacity | Same | as in source |
| Dragged outside of a bar | Header bar color and 19%, with a shadow | Same | as in source |
| Separators | 1 px, 15%, 3 px shorter at both ends. Not next to a tab with a background | Same | as in source |
| Close button | 24 × 24, round, at the end. Only on the current tab and the one with the pointer | Same | Same in the picture |
| Label | Regular, centered. If it is too long the end fades | Same | Same in the picture |
| Only one tab, if the bar is always visible | No background | Same | as in source |
| Header bar and tab bar | One area without a line between them | Same | Same in the picture |
| Move with keys or the menu, or let go | 250 ms, ease | Same | Measured, within 2.5 px in each frame |
| Open, close | 200 ms, ease. The width grows or shrinks and the others slide | Same | Measured, within 2.5 px |
| Drag | The tab follows the pointer, the others slide aside in 250 ms | Same | Measured |
| Scroll to the current tab, or with the wheel | 200 ms, ease | Same | as in source. Tested where it ends, not the time |
| Drag to the end of the bar | It scrolls, faster near the end | Same | as in source |
| Close with the pointer | The others keep their width until it leaves | Same | as in source |
| Drag out of the window | After 32 px. Then to another bar, or to a new window | Same | Tested with the real pointer |

What is different, and why:

| | AdwTabBar | Here |
| --- | --- | --- |
| Colors of the bar | Yaru for GTK 4. Ptyxis takes them from the palette | Yaru for GTK 3, so that it fits the header bar |
| Line below the bar | Black with 12% (light) or 36% (dark) | The border color of the theme |
| Focus after a click | On the tab | In the terminal, as with flat tabs. It also takes the Tab key, in both styles. If the tabs do have the focus, arrow keys, Home and End select, and with Shift they move the tab. Tested by setting the focus |
| Tab that is dragged out | Leaves its window at once, and is a drag of the system | Stays in its window until it is let go, so that Escape or a closed window can't lose it. It can only be dropped in this app |
| Tab dropped on a terminal | Ptyxis doesn't accept it there, so by its source it opens a new window | It becomes the last tab there, as upstream does it with flat tabs |
| Pinned tabs, loading and attention marks | Yes | No, the terminal has none of them |
| High contrast | Outlines | No |
| Middle click | Closes the tab, by default in Ptyxis | Same, while flat tabs ignore it |

With *Reduce motion* tabs don't slide. That setting itself was not switched in tests,
only what it changes in GTK.

## Window

| | State | Notes |
| --- | --- | --- |
| Header bar: buttons, order, icons, colors | same | Compared with A pixel by pixel: the right end, 200 × 39 pixels, differs by 0.04 of 255 on average |
| Minimize, maximize, close at the right, no traffic lights | same | |
| Title font | same | Ubuntu Sans 11 bold |
| Shadow | same | Drawn by macOS with other parameters. Within 2% of what the theme results in, and of B within 4% |
| Outline of 1 px | same code | On a display with a scale of 1 it was not tried |
| Without focus | same code | Smaller shadow, gray buttons and title |
| Tiled | as in source | Square, only the outline. Windows that fill a half or a quarter of the screen count as tiled, whatever moved them there |
| Maximized | as in source | Square, no shadow |
| Native frame instead of a header bar | same code | With `headerbar` turned off GTK draws the title bar, as on Wayland |
| Area for resizing | as in source | 10 pixels outside of the window, and 20 along the edges for the corners. macOS adds 3 pixels inside, where it shows its resize pointers in any case, even if the window is maximized and can't be resized. Setting the pointer again afterwards didn't help |
| Resizing | as in source | Live, in steps of character cells, and from any size if the window fills a part of the screen. Ubuntu 24.04 doesn't show the size meanwhile, so this doesn't either |
| Pointer shapes at the edges | differs | Those of macOS. The pointer theme belongs to the desktop, not to the app |

## Content

| | State | Notes |
| --- | --- | --- |
| Terminal colors | differs | On purpose: Adwaita dark. Ubuntu's purple is in Preferences › Colors |
| Terminal font | differs | On purpose: Ubuntu Mono 14, as set for this port. Ubuntu Sans Mono 13, Ubuntu's default, is in the app and can be selected |
| Padding around the text, scroll bar | same | Always visible at the right, not an overlay. That is so in 24.04 |
| Menu bar in the window | as in source | Off |
| "Set as default terminal" bar | as in source | It does not appear on a stock Ubuntu |
| Menu of the header bar | same code | |
| Context menus | same code | |
| Menu bar, find, close confirmation, About | same code | |
| Preferences | same | Compared with B. Light or dark with the system, while terminal windows are always dark, as Ubuntu sets it. B also has a minimize button: its version is older than January 2024, when the window became modal |
| Preferences: Option key as Alt, more color schemes | differs | Has no counterpart on Linux, or is from 3.60 |
| Names of keys | same code | `Shift+Ctrl+T`. The command key is `⌘` |
| Switches, tooltips, focus rings, accent color | same code | A tooltip could not be captured, as they are hidden while another app is active |
| App icon | same | Yaru's `org.gnome.Terminal`, the `Icon=` of Ubuntu's desktop file, without the gray plate that macOS puts behind icons of other shapes. Compared with E, and by a test: what macOS returns for the app, running or not, is the same as Yaru's file at 48, 64, 256 and 512 pixels, and almost at 16 and 32. At 96 pixels, macOS takes the drawing for larger sizes instead of the one for 48 points. At 1024 pixels it has a wider margin, since AltTab cuts off the one that icons usually have. See [limitations](PORTING.md#known-limitations) |
| Icon of the Preferences process | same | GNOME's, since Yaru has none |
| Save and print | differs | Saving uses GTK's dialog. Printing uses the dialog of macOS, since that has the printers |
| Menu bar at the top of the screen | differs | macOS always has one |

## Behavior

| | State | Notes |
| --- | --- | --- |
| Double click on the header bar | as in source | Maximizes and restores |
| Switching to a window | same | The cursor blinks, and programs that asked for it are told. Tested with real activation, but without a real mouse: with clicks, and with what window switchers send. Clicks at the edges were only tested in the background. The first click also does what it is for, once. A context menu that is open stays open |
| Middle click | not tested | Lowers the window and gives the focus to the next one. The tests keep their windows behind all others, so the order of windows is not the real one there |
| Right click: window menu | same code | Items, order, look, and light or dark with the system from GNOME Shell. No picture to compare it with |
| Window menu: Move, Resize | same code | With the arrow keys or the pointer, Return, Escape. Tested with the keys |
| Window menu: Always on Visible Workspace, Move to Monitor | not tested | They would have moved windows on the screen in use |
| Window menu: Move to Workspace | differs | Missing. macOS lets only its own apps move windows between spaces |
| Window menu: Take Screenshot | not tested | It would have replaced the clipboard. Goes to the clipboard and to Pictures/Screenshots |
| Place of new windows | as in source | First free place, else in steps of 50 px, on the display with the pointer. Tested only that a second window is not on top of the first |
| Dialogs | as in source | Attached dialogs are centered and the window behind is 30% darker |
| Dragging an attached dialog moves its window | not tested | |
| Maximize | as in source | Fills the work area, that is the screen without panels. For panels of other apps, that is what Rectangle is set to keep free. Full screen covers everything |
| Dragging a window to an edge of the screen | differs | Done by macOS or by an app like Rectangle |
| Bell | not tested | Yaru's sound with the volume for alerts. It loads, but nobody listened |
| Reorder and detach flat tabs | same code | Reordering is tested, dragging a flat tab out of a window is not |

## Animations

Durations and curves are set to the values in GNOME Shell. Recordings from the
window server show the course, start and end of each (`window_animations` in the
tests); the durations themselves are not measured by a test. All of them are off with *Reduce
motion* in System Settings, which was not switched to try that.

| | GNOME Shell 46 | State | Notes |
| --- | --- | --- | --- |
| Open | 150 ms, ease-out-expo, grows from the bottom center, fades in | as in source | |
| Close | 150 ms, ease-out-quad, shrinks to 80%, fades out | as in source | |
| Maximize, restore | 250 ms, ease-out-quad, old and new contents blend | as in source | |
| Tile | Like maximize | differs | Other apps move the window, in their own way |
| Minimize, unminimize | 400 ms, ease-out-expo, to the icon in the dock | differs | To the middle of the Dock, which doesn't tell where icons are. The effect of macOS is hidden. Clicking on the window in the Dock was not tried |
| Dialog open, close | 100 ms, ease-out-quad, height from or to 0 | same code | |
| Darker window behind a dialog | 500 ms, back in 250 ms | same code | Start and end are tested, not the time |
| Full screen | 250 ms like maximize | differs | macOS animates the change of the space |
| Tabs | None in 24.04 | differs | Rounded tabs slide, see [above](#rounded-tabs). Flat ones don't |
| Popovers, buttons, switches, scroll bars | | same code | GTK and the theme |

## Newer versions

Only the tabs were compared with Ubuntu releases after 24.04. In GNOME Terminal 3.60 the mark of
the default profile is another icon; here it is the one of 24.04.
