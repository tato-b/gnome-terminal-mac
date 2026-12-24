#!/usr/bin/env python3
"""Puts "GNOME Terminal.app" together. Called by build.sh.

Copies the programs, all libraries they need that are not part of macOS, and
their data files into the app, and changes the libraries to find each other
there. The result does not need Homebrew or this source tree.
"""

import argparse
import os
import plistlib
import re
import shutil
import subprocess
import sys
from pathlib import Path

parser = argparse.ArgumentParser()
parser.add_argument('--app', type=Path, required=True)
parser.add_argument('--stage', type=Path, required=True, help='where gnome-terminal was installed')
parser.add_argument('--prefix', type=Path, required=True, help='where GTK and VTE were installed')
parser.add_argument('--brew', type=Path, required=True)
parser.add_argument('--source', type=Path, required=True)
parser.add_argument('--bundle-id', required=True)
parser.add_argument('--version', required=True)
parser.add_argument('--build', required=True)
parser.add_argument('--sign', default='-', help='signing identity, "-" for ad-hoc')
args = parser.parse_args()

contents = args.app / 'Contents'
macos = contents / 'MacOS'
frameworks = contents / 'Frameworks'
helpers = contents / 'Helpers'
resources = contents / 'Resources'
share = resources / 'share'
ubuntu = args.prefix.parent / 'ubuntu/usr/share'  # packages from there, see deps.sh
prefs = helpers / 'GNOME Terminal Preferences.app' / 'Contents'


def run(*cmd):
    r = subprocess.run([str(c) for c in cmd], text=True, capture_output=True)
    if r.returncode != 0:
        sys.exit(f'error: {" ".join(map(str, cmd))}\n{r.stdout}{r.stderr}')
    return r.stdout


def copy(src, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy(src, dest)
    os.chmod(dest, os.stat(dest).st_mode | 0o200)
    return dest


# Mach-O files

def load_commands(path):
    """Returns the install name, dependencies, rpaths and minimum macOS version"""
    name, deps, rpaths, minos = None, [], [], '0'
    cmd = None
    for line in run('otool', '-l', path).splitlines():
        words = line.split()
        if not words:
            continue
        value = re.match(r'\s*\w+ (.*) \(offset \d+\)$', line)
        if words[0] == 'cmd':
            cmd = words[1]
        elif words[0] == 'name' and cmd == 'LC_ID_DYLIB':
            name = value.group(1)
        elif words[0] == 'name' and cmd in ('LC_LOAD_DYLIB', 'LC_LOAD_WEAK_DYLIB', 'LC_REEXPORT_DYLIB'):
            deps.append(value.group(1))
        elif words[0] == 'path' and cmd == 'LC_RPATH':
            rpaths.append(value.group(1))
        elif words[0] == 'minos':
            minos = words[1]
    return name, deps, rpaths, minos


def is_system(name):
    return name.startswith(('/usr/lib/', '/System/'))


def resolve(name, origin, rpaths):
    """Finds the file for a dependency of the file that was at @origin"""
    base = os.path.basename(name)
    # Ours have the patches, so they win over the ones that Homebrew's libhandy uses
    if (args.prefix / 'lib' / base).exists():
        return args.prefix / 'lib' / base

    if name.startswith('@rpath/'):
        candidates = [os.path.join(r, name[len('@rpath/'):]) for r in rpaths]
        candidates.append(str(args.brew / 'lib' / base))
    else:
        candidates = [name]
    for c in candidates:
        c = c.replace('@loader_path', str(origin.parent))
        if os.path.exists(c):
            return Path(c)
    sys.exit(f'error: {origin}: cannot find {name}')


bundled = {}  # file name in Frameworks -> real path of the original
minimum = '0'


def version_key(v):
    return [int(x) for x in v.split('.')]


def relocate(dest, origin, rpath=None):
    """Makes @dest, which is a copy of @origin, use the libraries in the app"""
    global minimum
    origin = origin.resolve()
    name, deps, rpaths, minos = load_commands(dest)
    minimum = max(minimum, minos, key=version_key)
    run('strip', '-S', '-x', dest)

    cmd = ['install_name_tool']
    if name:
        cmd += ['-id', f'@rpath/{dest.name}']
    for r in dict.fromkeys(rpaths):
        cmd += ['-delete_rpath', r]
    if rpath:
        cmd += ['-add_rpath', rpath]

    for dep in deps:
        if is_system(dep) or dep == name:
            continue
        base = os.path.basename(dep)
        cmd += ['-change', dep, f'@rpath/{base}']

        real = resolve(dep, origin, rpaths).resolve()
        if base in bundled:
            if bundled[base] != real:
                sys.exit(f'error: two different versions of {base}: {bundled[base]} and {real}')
            continue
        bundled[base] = real
        relocate(copy(real, frameworks / base), real)

    if len(cmd) > 1:
        run(*cmd, dest)


def add_programs():
    programs = (
        (args.stage / 'libexec/gnome-terminal-server', macos, '@executable_path/../Frameworks'),
        (args.stage / 'bin/gnome-terminal', macos, '@executable_path/../Frameworks'),
        (args.stage / 'libexec/gnome-terminal-preferences', prefs / 'MacOS',
         '@executable_path/../../../../Frameworks'),
        ((args.brew / 'opt/dbus/bin/dbus-daemon').resolve(), helpers, '@executable_path/../Frameworks'),
        (args.prefix / 'libexec/vte-urlencode-cwd', helpers, None),
    )
    for origin, directory, rpath in programs:
        relocate(copy(origin, directory / origin.name), origin, rpath)

    # PNG and JPEG are built into gdk-pixbuf, the icons also need SVG
    loader = args.brew / 'lib/gdk-pixbuf-2.0/2.10.0/loaders/libpixbufloader_svg.so'
    relocate(copy(loader.resolve(), frameworks / loader.name), loader)
    cache = run(args.brew / 'bin/gdk-pixbuf-query-loaders', loader)
    cache = re.sub(r'^"/.*/([^/"]+)"$', r'"@rpath/\1"', cache, flags=re.M)
    cache = re.sub(r'^#.*\n', '', cache, flags=re.M)
    (share / 'gnome-terminal').mkdir(parents=True, exist_ok=True)
    (share / 'gnome-terminal/loaders.cache').write_text(cache)


# Data files

def add_schemas():
    dest = share / 'glib-2.0/schemas'
    for name in ('org.gnome.desktop.enums.xml',
                 'org.gnome.desktop.interface.gschema.xml',
                 'org.gnome.desktop.a11y.interface.gschema.xml',
                 'org.gnome.system.proxy.gschema.xml'):
        copy(args.brew / 'share/glib-2.0/schemas' / name, dest / name)
    for f in (args.prefix / 'share/glib-2.0/schemas').glob('org.gtk.Settings.*.xml'):
        copy(f, dest / f.name)
    copy(args.source / 'src/org.gnome.Terminal.gschema.xml', dest / 'org.gnome.Terminal.gschema.xml')
    copy(args.source / 'macos/defaults.gschema.override', dest / '50_macos.gschema.override')
    run(args.brew / 'bin/glib-compile-schemas', '--strict', dest)
    copy(args.stage / 'lib/gnome-terminal/gschemas.compiled', share / 'gnome-terminal/gschemas.compiled')


def add_theme():
    """The look of Ubuntu: GTK theme, fonts and the sound of the bell"""
    theme = share / 'themes/Yaru/gtk-3.0'
    for name in ('gtk.css', 'gtk-dark.css', 'gtk.gresource'):
        copy(ubuntu / 'themes/Yaru/gtk-3.0' / name, theme / name)
    # Command shortcuts for text fields, without turning off the ones with
    # Control. GTK adds all of Adwaita to the theme when this file is missing.
    keys = 'themes/Mac/gtk-3.0/gtk-keys.css'
    css = (args.prefix / 'share' / keys).read_text()
    css = re.sub(r'^ *(unbind|bind "(<shift>)?<ctrl>).*\n', '', css, flags=re.M)
    (share / keys).parent.mkdir(parents=True)
    (share / keys).write_text(css)
    # Ubuntu Mono is not here since it would replace the one that is installed
    for f in (ubuntu / 'fonts/truetype/ubuntu').glob('UbuntuSans*.ttf'):
        copy(f, share / 'fonts' / f.name)
    # There is no player for Ogg files on every supported system
    (share / 'sounds').mkdir()
    run('afconvert', '-f', 'caff', '-d', 'LEI16', ubuntu / 'sounds/Yaru/stereo/bell.oga',
        share / 'sounds/bell.caf')


def add_icons():
    # From Yaru all symbolic icons, and those with colors that dialogs show.
    # Adwaita has the ones that are missing, like Humanity does on Ubuntu.
    yaru = share / 'icons/Yaru'
    source = ubuntu / 'icons/Yaru'
    for f in source.glob('*/*/*'):
        if (f.name.endswith('-symbolic.svg') or
                re.fullmatch(r'(dialog-\w+|(org\.gnome|utilities)[.-][Tt]erminal)\.(png|svg)', f.name)):
            if f.exists():
                copy(f, yaru / f.relative_to(source))
    index = (source / 'index.theme').read_text()
    index, n = re.subn(r'^Inherits=.*$', 'Inherits=Adwaita,hicolor', index, flags=re.M)
    if n != 1:
        sys.exit('error: unexpected index.theme in Yaru')
    (yaru / 'index.theme').write_text(index)

    adwaita = share / 'icons/Adwaita'
    shutil.copytree(args.brew / 'share/icons/Adwaita', adwaita,
                    ignore=shutil.ignore_patterns('cursors', '*.cache'))
    hicolor = share / 'icons/hicolor'
    shutil.copytree(args.stage / 'share/icons/hicolor', hicolor,
                    ignore=shutil.ignore_patterns('*.cache'))
    copy(args.brew / 'share/icons/hicolor/index.theme', hicolor / 'index.theme')
    for d in (yaru, adwaita, hicolor):
        run('chmod', '-R', 'u+w', d)
        run(args.prefix / 'bin/gtk-update-icon-cache', '-q', '-f', '-t', d)


def add_translations():
    sources = (
        (args.stage / 'share/locale', ('gnome-terminal',)),
        (args.prefix / 'share/locale', ('gtk30', 'gtk30-properties', 'vte-2.91')),
        (args.brew / 'opt/glib/share/locale', ('glib20',)),
        (args.brew / 'opt/libhandy/share/locale', ('libhandy',)),
    )
    for base, domains in sources:
        for domain in domains:
            found = list(base.glob(f'*/LC_MESSAGES/{domain}.mo'))
            if not found:
                sys.exit(f'error: no translations for {domain} in {base}')
            for mo in found:
                copy(mo, share / 'locale' / mo.relative_to(base))


def add_help():
    pictures = args.stage / 'share/help/C/gnome-terminal/figures'
    for lang in sorted((args.stage / 'share/help').iterdir()):
        src = lang / 'gnome-terminal'
        if not (src / 'index.page').exists():
            continue
        dest = share / 'help' / lang.name / 'gnome-terminal'
        dest.mkdir(parents=True)
        r = subprocess.run([str(args.brew / 'bin/yelp-build'), 'html', '-o', str(dest), str(src)],
                           text=True, capture_output=True)
        if not (dest / 'index.html').exists():
            sys.exit(f'error: help for {lang.name} failed\n{r.stderr}')
        for f in [*(src / 'figures').glob('*'), *pictures.glob('*')]:
            target = dest / 'figures' / f.name
            if f.exists() and not target.exists():
                copy(f.resolve(), target)
    copy(args.stage / 'share/man/man1/gnome-terminal.1', share / 'man/man1/gnome-terminal.1')


def add_shell_integration():
    script = (args.prefix / 'etc/profile.d/vte.sh').read_text()
    script = script.replace(str(args.prefix / 'libexec/vte-urlencode-cwd'),
                            '"$__vte_helpers"/vte-urlencode-cwd')
    if str(args.prefix) in script:
        sys.exit('error: vte.sh still refers to the build directory')
    # Find the helper relative to the script, since the app can be anywhere
    script = script.replace(
        '__vte_osc7 () {',
        'if [ -n "${BASH_VERSION:-}" ]; then\n'
        '    __vte_helpers="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../../Helpers" && pwd)"\n'
        'else\n'
        '    __vte_helpers="${${(%):-%x}:A:h}/../../../Helpers"\n'
        'fi\n\n'
        '__vte_osc7 () {', 1)
    (share / 'gnome-terminal/vte.sh').write_text(script)


def make_terminal_icon(dest):
    """The one of the Yaru theme, which has its own drawing for each size"""
    iconset = dest.with_suffix('.iconset')
    iconset.mkdir(parents=True)
    for name, source in {'16x16': '16x16', '16x16@2x': '16x16@2x', '32x32': '32x32', '32x32@2x': '32x32@2x',
                         '128x128': '256x256', '128x128@2x': '256x256', '256x256': '256x256',
                         '256x256@2x': '256x256@2x', '512x512': '256x256@2x'}.items():
        png = iconset / f'icon_{name}.png'
        copy(ubuntu / f'icons/Yaru/{source}/apps/org.gnome.Terminal.png', png)
        if name == '128x128':
            run('sips', '-z', '128', '128', png)
    run('iconutil', '-c', 'icns', '-o', dest, iconset)
    shutil.rmtree(iconset)


def make_icon(svg, dest):
    """Rendered from the original artwork; .icns needs all these sizes"""
    iconset = dest.with_suffix('.iconset')
    iconset.mkdir(parents=True)
    for size in (16, 32, 128, 256, 512):
        for scale in (1, 2):
            suffix = '@2x' if scale == 2 else ''
            px = size * scale
            run(args.brew / 'bin/rsvg-convert', '-w', px, '-h', px,
                '-o', iconset / f'icon_{size}x{size}{suffix}.png', svg)
    run('iconutil', '-c', 'icns', '-o', dest, iconset)
    shutil.rmtree(iconset)


def add_app_files():
    icons = args.source / 'data/icons'
    make_terminal_icon(resources / 'org.gnome.Terminal.icns')
    make_icon(icons / 'hicolor_apps_scalable_org.gnome.Terminal.Preferences.svg',
              prefs / 'Resources/org.gnome.Terminal.Preferences.icns')

    common = {
        'CFBundleShortVersionString': args.version,
        'CFBundleVersion': args.build,
        'LSMinimumSystemVersion': minimum,
    }
    for template, dest, identifier in (
            ('Info.plist', contents, args.bundle_id),
            ('Preferences-Info.plist', prefs, args.bundle_id + '.Preferences')):
        info = plistlib.loads((args.source / 'macos/resources' / template).read_bytes())
        info |= common | {'CFBundleIdentifier': identifier}
        (dest / 'Info.plist').write_bytes(plistlib.dumps(info))
        (dest / 'PkgInfo').write_text('APPL????')


def add_licenses():
    dest = resources / 'licenses'
    dest.mkdir()
    for f in args.source.glob('COPYING*'):
        copy(f, dest / f'gnome-terminal-{f.name}')

    kegs = {}
    for real in bundled.values():
        m = re.match(re.escape(str(args.brew)) + r'/Cellar/([^/]+)/[^/]+', str(real))
        if m:
            kegs[m.group(1)] = Path(m.group(0))
    for name in ('dbus', 'adwaita-icon-theme', 'gsettings-desktop-schemas', 'librsvg'):
        kegs[name] = (args.brew / 'opt' / name).resolve()
    lines = []
    for name, keg in sorted(kegs.items()):
        lines.append(f'{name} {keg.name}')
        for f in keg.iterdir():
            if f.is_file() and re.match(r'(COPYING|LICEN[CS]E|COPYRIGHT|NOTICE)', f.name, re.I):
                copy(f, dest / f'{name}-{f.name}')
    for name in ('gtk', 'vte'):
        lines.append(f'{name} (built with the patches in macos/patches)')
        for f in (args.prefix.parent / 'src' / name).glob('COPYING*'):
            copy(f, dest / f'{name}-{f.name}')
    for f in sorted((ubuntu / 'doc').glob('*/copyright')):
        lines.append(f'{f.parent.name} (from Ubuntu 24.04)')
        copy(f, dest / f'{f.parent.name}-copyright')
    (dest / 'components.txt').write_text('\n'.join(lines) + '\n')


def check():
    """Nothing in the app may refer to files outside of it, apart from macOS itself"""
    bad = []
    for f in args.app.rglob('*'):
        if f.is_symlink() or not f.is_file():
            continue
        with f.open('rb') as fd:
            if fd.read(4) != b'\xcf\xfa\xed\xfe':
                continue
        _, deps, rpaths, _ = load_commands(f)
        for d in deps:
            if not is_system(d) and not (d.startswith('@rpath/') and
                                         (frameworks / os.path.basename(d)).exists()):
                bad.append(f'{f}: {d}')
        bad += [f'{f}: rpath {r}' for r in rpaths if not r.startswith('@executable_path/')]
    if bad:
        sys.exit('error: references to files outside of the app:\n' + '\n'.join(bad))


def sign():
    # From the inside to the outside
    base = ['codesign', '--force', '--timestamp=none', '-s', args.sign]
    for f in sorted(frameworks.iterdir()):
        run(*base, f)
    for name in ('dbus-daemon', 'vte-urlencode-cwd'):
        run(*base, '-i', f'{args.bundle_id}.{name}', helpers / name)
    run(*base, prefs.parent)
    run(*base, '-i', f'{args.bundle_id}.client', macos / 'gnome-terminal')
    run(*base, args.app)
    run('codesign', '--verify', '--deep', '--strict', args.app)


if args.app.exists():
    if args.app.suffix != '.app':
        sys.exit(f'error: {args.app} is not an app')
    shutil.rmtree(args.app)
add_programs()
add_schemas()
add_theme()
add_icons()
add_translations()
add_help()
add_shell_integration()
add_app_files()
add_licenses()
check()
sign()
print(f'    {len(bundled)} libraries, needs macOS {minimum} or later')
