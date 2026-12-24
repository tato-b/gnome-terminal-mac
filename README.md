GNOME Terminal for macOS
========================

This is [GNOME Terminal](https://gitlab.gnome.org/GNOME/gnome-terminal) 3.60, the
terminal of Ubuntu, built as a macOS app from upstream's source. It has the same
windows, tabs, profiles, Preferences, shortcuts and command line options, and the
look of Ubuntu 24.04 ([UI-PARITY.md](UI-PARITY.md)).
[PORTING.md](PORTING.md) lists every feature with its state and explains how the
port works. Upstream's own README starts [below](#gnome-terminal).

Build
-----

You need an Apple silicon Mac, the command line tools (`xcode-select --install`)
and [Homebrew](https://brew.sh). Then:

```
git clone https://github.com/tato-b/gnome-terminal-mac
cd gnome-terminal-mac
macos/build.sh --install
```

This installs missing Homebrew packages (`macos/Brewfile`), downloads the
sources of GTK and VTE and Ubuntu's theme and fonts, checks them, builds everything, and installs

- `~/Applications/GNOME Terminal.app`
- `~/.local/bin/gnome-terminal`, a link to the command in the app
- its manual page in `~/.local/share/man`

Without `--install` the app stays in `build/macos`. `macos/build.sh --help` shows
how to choose other places, or to sign with your own certificate. The app has all
libraries inside, so Homebrew isn't needed to run it.

### Signing

macOS remembers privacy permissions (access to folders, the camera and so on) by
the signature of the app. An ad-hoc signature changes with every build, so they are
forgotten each time. To keep them, create a certificate of your own once. The build
uses it if it is in the keychain; `SIGN_IDENTITY` chooses another one, or `-` for ad-hoc.

```sh
cd "$(mktemp -d)" && umask 077
cat > cert.cnf <<'CNF'
[req]
distinguished_name = dn
x509_extensions = ext
prompt = no
[dn]
CN = GNOME Terminal Local Signing
[ext]
basicConstraints = critical,CA:false
keyUsage = critical,digitalSignature
extendedKeyUsage = critical,codeSigning
CNF
/usr/bin/openssl req -x509 -newkey rsa:2048 -nodes -keyout key.pem -out cert.pem -days 3650 -config cert.cnf
P=$(/usr/bin/openssl rand -hex 24)
/usr/bin/openssl pkcs12 -export -inkey key.pem -in cert.pem -out id.p12 -passout "pass:$P" -name "GNOME Terminal Local Signing"
security import id.p12 -k ~/Library/Keychains/login.keychain-db -P "$P" -x -T /usr/bin/codesign
rm -P key.pem id.p12; rm cert.pem cert.cnf
```

Only `codesign` may use the key, it can't be exported, and the certificate doesn't
need to be trusted. It shows as `CSSMERR_TP_NOT_TRUSTED` in
`security find-identity -p codesigning`; that is fine.

### Uninstall

To uninstall, delete those three files, and the settings in
`~/.config/glib-2.0/settings/keyfile`.

Use
---

Open it like any other app, or run `gnome-terminal` in a shell:

```
gnome-terminal --working-directory=/usr/share --geometry=100x30
gnome-terminal --window --tab --tab
gnome-terminal --wait -- vim notes.txt
```

- **Tabs** are rounded and slide, like in newer Ubuntu releases. Drag one out of the
  window for a new one, or into another window. For the flat tabs of Ubuntu 24.04, set
  Preferences › General › Tab style.
- **Shortcuts** are those of GNOME Terminal: Ctrl+Shift+T for a tab, Ctrl+Shift+C
  and V to copy and paste, Alt+1 for the first tab, and so on. Preferences ›
  Shortcuts has all of them. The macOS ones, such as Cmd+C, work as well.
- **Option** is Alt. If you need it for special characters, turn that off for one
  or both keys in Preferences › General.
- **F11** is taken by macOS for Show Desktop. Change that in System Settings ›
  Keyboard › Keyboard Shortcuts › Mission Control, or use Ctrl+Cmd+F.
- **Finder**: right click on a folder, Services › Open in GNOME Terminal.
- **Shell integration**: to let the shell report its directory and title, add this
  to `~/.bashrc` or `~/.zshrc`. New tabs open in the right directory without it, too.

  ```
  vte="$HOME/Applications/GNOME Terminal.app/Contents/Resources/share/gnome-terminal/vte.sh"
  [ -n "$VTE_VERSION" ] && [ -r "$vte" ] && . "$vte"
  ```
- **Tools that remap keys**, like Karabiner-Elements, may need an exception for
  terminals. The bundle ID is `io.github.tato-b.GnomeTerminal`.

Settings that are not in Preferences can be changed with `gsettings`, which comes
with Homebrew's glib. For example, to always show the tab bar:

```
export GSETTINGS_BACKEND=keyfile
export GSETTINGS_SCHEMA_DIR="$HOME/Applications/GNOME Terminal.app/Contents/Resources/share/glib-2.0/schemas"
gsettings set org.gnome.Terminal.Legacy.Settings tab-policy always
```

Test
----

`macos/tests/run.sh` tests the app in `build/macos` in a separate instance, without
touching your settings, clipboard or open terminals. One of the tests moves the
pointer for a minute, `GT_TEST_POINTER=0` leaves it out.

License
-------

GNU GPL version 3 or later, like GNOME Terminal itself, see [COPYING](COPYING). The
app contains GTK, VTE and other libraries under their own licenses, which are
listed in `Contents/Resources/licenses`. The Yaru theme, icons and sound (GPL,
LGPL and CC BY-SA) and the Ubuntu fonts (Ubuntu Font Licence) come from the packages
of Ubuntu 24.04. They are only in the app, not in this repository. The bell and the
app icon are converted to the formats of macOS, the other files are unchanged.

The app icon is "terminal-app" by the [Yaru](https://github.com/ubuntu/yaru)
contributors, under [CC BY-SA 4.0](https://creativecommons.org/licenses/by-sa/4.0/).
Its largest size is rendered from their SVG file, with a wider margin.

The rounded tabs (`src/terminal-tab-bar.cc`) are based on libadwaita and libhandy,
© Purism SPC, under the LGPL 2.1 or later.

---

GNOME Terminal
==============

CI status
---------

[![pipeline status](https://gitlab.gnome.org/GNOME/gnome-terminal/badges/master/pipeline.svg)](https://gitlab.gnome.org/GNOME/gnome-terminal/-/commits/master)

[![coverage report](https://gitlab.gnome.org/GNOME/gnome-terminal/badges/master/coverage.svg)](https://gitlab.gnome.org/GNOME/gnome-terminal/-/commits/master)

Releases
--------

[![Latest Release](https://gitlab.gnome.org/GNOME/gnome-terminal/-/badges/release.svg)](https://gitlab.gnome.org/GNOME/gnome-terminal/-/releases)

Tarballs for newer releases are available from the
[package registry](https://gitlab.gnome.org/GNOME/gnome-terminal/-/packages)
and new and old release are also available on
[download.gnome.org](https://download.gnome.org/sources/gnome-terminal/).

Source code
-----------

To get the source code, use
```
$ git clone https://gitlab.gnome.org/GNOME/gnome-terminal
```

Building from source
--------------------

You will most likely need to also build `vte` from source; see https://gitlab.gnome.org/GNOME/vte/-/blob/master/README.md .

Start by installing the build dependencies, and a C++ compiler.

For fedora and related distributions, use
```
sudo dnf build-dep vte291 gnome-terminal
sudo dnf install g++
```
while for debian and related distributions, use
```
sudo apt-get build-dep libvte-2.91-0 gnome-terminal
sudo apt-get install g++
```

First build `vte` according to its own instructions. Then:
```
$ # Get the source code
$ git clone https://gitlab.gnome.org/GNOME/gnome-terminal
$
$ # Change to the toplevel directory
$ cd gnome-terminal
$
$ # Run the configure script (choose an appropriate path instead of "/some/where"!)
$ # Don't forget to make sure that pkg-config can find your self-build vte!
$ # e.g. by doing:
$ # export PKG_CONFIG_PATH=/some/where/lib64/pkg-config:$PKG_CONFIG_PATH
$ #
$ # If you compiled gnome-shell into the same prefix, you can omit disabling
$ # the search provider.
$ #
$ meson _build --prefix=/some/where -Dsearch_provider=false
$
$ # Build
$ ninja -C _build
$
$ # Install
$ ninja -C _build install
```

* By default, GNOME Terminal will install under `/usr/local`, which is not usually
the right choice. You can customize the prefix directory by `--prefix` option, e.g.
if you want to install GNOME-TERMINAL under `~/foobar`, you should run
`meson _build --prefix=$HOME/foobar`. If you already run the configure script before,
you should also pass `--reconfigure` option to it.

* You may need to execute `ninja -C _build install` as root
(i.e. `sudo ninja -C _build install`) if installing to system directories. Use a
user-writable directory as `--prefix` instead to avoid that.

* Since GNOME Terminal uses a D-Bus activated server, you cannot simply run
the self-built gnome-terminal directly. Instead, you need to start the new `gnome-terminal-server` directly using
```
$ ./_build/src/gnome-terminal-server --app-id test.Terminal &
```
and then you have 10s time to open a window in that server using
```
$ ./_build/src/gnome-terminal --app-id test.Terminal
```

Also see https://wiki.gnome.org/Apps/Terminal/Debugging for more information.

Debugging
---------

After installing GNOME-TERMINAL with `-Ddbg=true` flag, you can use `GNOME_TERMINAL_DEBUG` variable to control
GNOME-TERMINAL to print out the debug information

```
$ GNOME_TERMINAL_DEBUG=selection ./_build/src/gnome-terminal-server [...]

# Or, you can mixup with multiple logging level
$ GNOME_TERMINAL_DEBUG=selection,draw,cell ./_build/src/gnome-terminal-server [...]

$ Or, you can use `all` to print out all logging message
$ GNOME_TERMINAL_DEBUG=all ./_build/src/gnome-terminal-server [...]
```

For logging level information, please refer to enum [TerminalDebugFlags](src/terminal-debug.hh).

Contributing
------------

Bugs should be filed here: https://gitlab.gnome.org/GNOME/gnome-terminal/issues/
Please note that this is a bug tracker to be used for developers of GNOME Terminal,
and contributors of code, documentation, and translations to GNOME Terminal,
and *not a support forum*.

If you are an end user, always file bugs in your distribution's bug tracker, or use their
support forums.

If you want to provide a patch, please attach them to an issue in GNOME
GitLab, in the format output by the `git format-patch` command.
