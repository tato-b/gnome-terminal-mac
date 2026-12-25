#!/usr/bin/env python3
"""Tests the built app from the outside and the inside.

Usage: macos/tests/run.sh [NAME...]

Runs a separate instance with its own settings, see env.sh. Its windows stay
behind all others. Links that get "opened" are only recorded, and the clipboard
is a private one.
"""
import json
import os
import plistlib
import re
import shlex
import shutil
import socket
import struct
import subprocess
import sys
import time
import traceback
import zlib

APP = os.environ['APP']
T = os.environ['T']
RUN = os.environ['GNOME_TERMINAL_MACOS_RUNTIME_DIR']
CONFIG = os.path.join(os.environ['XDG_CONFIG_HOME'], 'glib-2.0/settings/keyfile')
CLIENT = f'{APP}/Contents/MacOS/gnome-terminal'
HOME = os.path.expanduser('~')

KEYS = {c: i for i, c in enumerate("asdfhgzxcv\0bqweryt123465=97-80]ou[ip\rlj'k;\\,/nm.\t `") if c != '\0'}
KEYS |= {'Return': 36, 'Tab': 48, 'space': 49, 'BackSpace': 51, 'Escape': 53, 'F11': 103, 'F10': 109,
         'F1': 122, 'PageUp': 116, 'PageDown': 121, 'Home': 115, 'End': 119, 'Left': 123, 'Right': 124,
         'Down': 125, 'Up': 126, 'plus': 24, 'minus': 27, 'Menu': 110}

results = []


class Failed(Exception):
    pass


def ctl(*args, program='gnome-terminal-server'):
    with socket.socket(socket.AF_UNIX) as s:
        s.settimeout(20)
        s.connect(f'{RUN}/{program}.sock')
        s.sendall((shlex.join(map(str, args)) + '\n').encode())
        reply = b''
        while data := s.recv(65536):
            reply += data
    return reply.decode('utf8', 'replace')


def prefs(*args):
    return ctl(*args, program='gnome-terminal-preferences')


def running(program='gnome-terminal-server'):
    try:
        ctl('windows', program=program)
        return True
    except OSError:
        return False


def wait(func, what, timeout=8):
    end = time.time() + timeout
    while True:
        try:
            value = func()
        except OSError:
            value = None
        if value:
            return value
        if time.time() > end:
            raise Failed(f'timeout: {what}')
        time.sleep(0.1)


def check(cond, what):
    if not cond:
        raise Failed(what)


def windows(program='gnome-terminal-server'):
    res = []
    for line in ctl('windows', program=program).splitlines():
        m = re.match(r'(\d+) (\S+) title="(.*)" frame=(\S+?),(\S+) (\d+)x(\d+) style=(\S+) active=(\d) '
                     r'gtkfocus=(\d) fullscreen=(\d) zoomed=(\d) nr=(\d+) mini=(\d)', line)
        if m:
            res.append(dict(n=int(m[13]), type=m[2], title=m[3], x=float(m[4]), y=float(m[5]), w=int(m[6]),
                            h=int(m[7]), style=int(m[8], 16), active=m[9] == '1', fullscreen=m[11] == '1',
                            zoomed=m[12] == '1', mini=m[14] == '1'))
    return res


def terms():
    return [w for w in windows() if w['type'] == 'TerminalWindow']


def menus(program='gnome-terminal-server'):
    """Shown context and combo box menus, but not tooltips"""
    return [w for w in windows(program) if w['type'] == 'GtkWindow' and
            'Menu id=' in ctl('dump', w['n'], program=program)]


def pick(item, program='gnome-terminal-server'):
    """Clicks on an item in a context menu"""
    popup = wait(lambda: menus(program), 'menu')[0]
    time.sleep(0.5)  # so that it isn't taken for the end of the click that opened the menu
    items = widgets(popup['n'], prefs if program != 'gnome-terminal-server' else ctl)
    w = next((w for w in items if w.text == item), None)
    check(w, f'{item} in the menu: {[w.text for w in items if w.text]}')
    w.click()


def gt(*args, cwd=HOME, ok=True, **kw):
    # System programs, like python3, don't pass this on
    kw.setdefault('env', os.environ | {'DYLD_INSERT_LIBRARIES': os.environ['GT_TEST_LAYOUT_LIB']})
    # Not pipes: the server inherits them in test instances
    with open(f'{T}/out', 'w+') as out, open(f'{T}/err', 'w+') as err:
        r = subprocess.run([CLIENT, *args], cwd=cwd, stdout=out, stderr=err, timeout=30, **kw)
        out.seek(0)
        err.seek(0)
        r.stdout, r.stderr = out.read(), err.read()
    if ok:
        check(r.returncode == 0, f'gnome-terminal {args}: {r.returncode} {r.stderr}')
    return r


class Picture:
    """A PNG with 8 bits per channel"""
    def __init__(self, path):
        with open(path, 'rb') as f:
            data = f.read()
        pos, idat = 8, b''
        while pos < len(data):
            size, kind = struct.unpack('>I4s', data[pos:pos + 8])
            body = data[pos + 8:pos + 8 + size]
            if kind == b'IHDR':
                self.w, self.h, depth, color = struct.unpack('>IIBB', body[:10])
            elif kind == b'IDAT':
                idat += body
            pos += size + 12
        self.bpp = {2: 3, 6: 4}[color]
        check(depth == 8, 'PNG with 8 bits')
        raw, stride = zlib.decompress(idat), self.w * self.bpp
        self.rows, last = [], bytearray(stride)
        for y in range(self.h):
            kind = raw[y * (stride + 1)]
            row = bytearray(raw[y * (stride + 1) + 1:(y + 1) * (stride + 1)])
            for i in range(stride if kind else 0):
                a = row[i - self.bpp] if i >= self.bpp else 0
                b = last[i]
                c = last[i - self.bpp] if i >= self.bpp else 0
                if kind == 4:
                    pa, pb, pc = abs(b - c), abs(a - c), abs(a + b - 2 * c)
                    add = a if pa <= pb and pa <= pc else b if pb <= pc else c
                else:
                    add = (0, a, b, (a + b) // 2)[kind]
                row[i] = (row[i] + add) & 255
            self.rows.append(row)
            last = row

    def __getitem__(self, xy):
        x, y = xy
        p = tuple(self.rows[y][x * self.bpp:(x + 1) * self.bpp])
        return p if self.bpp == 4 else (*p, 255)


def film(name, ms, action):
    """What the window server shows while something moves: number of the window,
    then (time, x, y, width, height, opacity) for each change"""
    d = f'{T}/{name}'
    shutil.rmtree(d, ignore_errors=True)
    os.makedirs(d)
    ctl('film', d, ms)
    time.sleep(0.05)
    action()
    wait(lambda: os.path.exists(f'{d}/film.txt'), 'film', ms / 1000 + 10)
    res = {}
    with open(f'{d}/film.txt') as f:
        for line in f:
            t, n, *rest = line.split()
            rest = tuple(map(float, rest))
            frames = res.setdefault(int(n), [])
            if not frames or frames[-1][1:] != rest:
                frames.append((float(t), *rest))
    # Without the invisible borders for resizing
    return {n: frames for n, frames in res.items() if not all(0 < f[5] < 0.01 for f in frames)}


def trace(n, ms, action):
    """The rounded tabs of a window while they move: (time in ms, {title: (x, width)}) for each frame"""
    path = f'{T}/trace.txt'
    if os.path.exists(path):
        os.remove(path)
    ctl('trace', n, path, ms)
    action()
    wait(lambda: os.path.exists(path), 'trace', ms / 1000 + 10)
    time.sleep(0.1)
    res = []
    with open(path) as f:
        for line in f:
            t, *items = line.rstrip('\n').split('\t')
            res.append((float(t), {i[2]: (int(i[0]), int(i[1])) for i in (x.split(' ', 2) for x in items)}))
    return res


def key(spec, n=None, p=ctl):
    """key('ctrl+shift+t')"""
    *mods, name = spec.split('+') if spec != '+' else ['+']
    p('key', active() if n is None else n, '+'.join(mods) or '-', KEYS[name])
    time.sleep(0.08)


def letter_key(spec, n=None, p=ctl):
    """Like key(), but with the key that has the letter in the current layout"""
    mods, _, char = spec.rpartition('+')
    p('key', active() if n is None else n, mods or '-', p('keyof', char))
    time.sleep(0.08)


def layout(name, p=ctl):
    """Another keyboard layout, only for the test instance"""
    check(p('layout', name) == 'OK\n', f'keyboard layout {name}')


def active():
    for w in terms():
        if w['active']:
            return w['n']
    raise Failed('no active window')


def text(n=None):
    return ctl('text', active() if n is None else n)


def run(command, expect=None, n=None):
    """Types a command into the shell"""
    n = active() if n is None else n
    ctl('type', n, command)
    ctl('key', n, '-', 36)
    if expect is not None:
        wait(lambda: re.search(expect, text(n), re.M), f'{expect!r} after {command!r}')


def feed(data, n=None):
    ctl('feed', active() if n is None else n, data)


class Widget:
    def __init__(self, line, top, p):
        m = re.match(r'( *)(\S+) id=(.*?) (-?\d+),(-?\d+) (\d+)x(\d+)(.*)', line)
        self.depth, self.type, self.id = len(m[1]) // 2, m[2], m[3]
        self.x, self.y, self.w, self.h = map(int, m.group(4, 5, 6, 7))
        self.sensitive = 'insensitive' not in m[8]
        t = re.search(r'text="(.*)"', m[8], re.S)
        self.text = t[1] if t else None
        t = re.search(r' tip="(.*?)"', m[8], re.S)
        self.tip = t[1] if t else None
        self.focus = ' FOCUS' in m[8]
        a = re.search(r'active=(-?\d+)', m[8])
        self.active = int(a[1]) if a else None
        self.top, self.p = top, p

    def click(self, button=1, clicks=1, mods='-', dx=None, dy=None):
        x = self.x + (self.w // 2 if dx is None else dx)
        y = self.y + (self.h // 2 if dy is None else dy)
        self.p('mouse', self.top, 'move', 1, x, y)
        time.sleep(0.35)
        for c in range(1, clicks + 1):
            self.p('mouse', self.top, 'down', button, x, y, mods, c)
            self.p('mouse', self.top, 'up', button, x, y, mods, c)
        time.sleep(0.3)


def menu(*path):
    reply = ctl('menu', *path)
    check(reply == 'OK\n', f'menu item {path}: {reply}')
    time.sleep(0.2)


def widgets(n=None, p=ctl):
    n = active() if n is None else n
    lines = []
    for line in p('dump', n).split('\n'):
        if re.match(r' *\S+ id=.* -?\d+,-?\d+ \d+x\d+', line):
            lines.append(line)
        elif lines:
            lines[-1] += '\n' + line
    return [Widget(line, n, p) for line in lines]


def find(n=None, p=ctl, **attrs):
    for w in widgets(n, p):
        if all(getattr(w, k) == v for k, v in attrs.items()):
            return w
    return None


def terminal(n=None):
    return find(n, type='TerminalScreen')


def tabs(n=None):
    """The tabs of any style, from left to right"""
    return sorted((w for w in widgets(n) if w.type in ('TerminalTab', 'TerminalTabLabel')), key=lambda w: w.x)


def ntabs(n=None):
    """The number of tabs, 1 if there is no tab bar"""
    return len(tabs(n)) or 1


def settings():
    try:
        with open(CONFIG) as f:
            return f.read()
    except FileNotFoundError:
        return ''


def gsettings(*args):
    env = dict(os.environ, GSETTINGS_BACKEND='keyfile',
               GSETTINGS_SCHEMA_DIR=f'{APP}/Contents/Resources/share/glib-2.0/schemas')
    return subprocess.run(['gsettings', *args], env=env, capture_output=True, text=True, check=True).stdout.strip()


DEFAULT_NAME = "Unnamed"
SCHEMA = 'org.gnome.Terminal.Legacy.Settings'
SPATH = 'org.gnome.Terminal.Legacy.Settings:/org/gnome/terminal/legacy/'


def set_global(k, v):
    gsettings('set', SCHEMA, k, v)
    time.sleep(0.3)


def close_all():
    if not running():
        return
    for _ in range(20):
        ws = windows()
        if not ws:
            break
        dialogs = [w for w in ws if w['type'] == 'GtkMessageDialog']
        if dialogs:
            b = find(dialogs[0]['n'], type='GtkLabel', text='Close Terminal') or \
                find(dialogs[0]['n'], type='GtkLabel', text='Close Window')
            if b:
                b.click()
        else:
            w = next((w for w in ws if w['type'] == 'TerminalWindow'), None)
            if ws[0]['type'] == 'GtkWindow' or not w:  # menus, dialogs and dragged tabs
                ctl('key', ws[0]['n'] if menus() or not w else w['n'], '-', KEYS['Escape'])
            else:
                ctl('action', w['n'], 'win.close::window')
        time.sleep(0.4)


def close_prefs():
    ctl('key', 0, '-', KEYS['Escape'], program='gnome-terminal-preferences')  # popups
    time.sleep(0.3)
    ctl('key', 0, 'cmd', KEYS['w'], program='gnome-terminal-preferences')
    wait(lambda: not running('gnome-terminal-preferences'), 'preferences process ends')


def stop():
    """Closes everything and waits for the exit"""
    for func in close_prefs, close_all:
        try:
            func()
        except OSError:
            pass
    wait(lambda: not running(), 'server exit', 15)


def frame(n):
    return next((w['x'], w['y'], w['w'], w['h']) for w in windows() if w['n'] == n)


def screens():
    """(frame, visible frame, work area, notch) of each display"""
    res = []
    for line in ctl('screens').splitlines():
        v = [float(x) for x in line.split()]
        res.append((tuple(v[0:4]), tuple(v[4:8]), tuple(v[8:12]), v[12]))
    return res


def set_rectangle(**settings):
    """Settings of Rectangle, but not the real ones"""
    with open(f'{T}/rectangle.plist', 'wb') as f:
        plistlib.dump(settings, f)
    time.sleep(0.6)


def needs_pointer():
    """Before a window comes to the front for it"""
    if os.environ.get('GT_TEST_POINTER') == '0':
        raise Skipped('without the pointer')


def pointer(n, *commands):
    """Uses the real pointer or accessibility, see pointer.m. Only if the user doesn't."""
    needs_pointer()
    r = subprocess.run([f'{T}/pointer', str(n), *commands], capture_output=True, text=True)
    if r.returncode in (2, 3):
        raise Skipped('no permission to move the pointer' if r.returncode == 2 else r.stdout.splitlines()[-1])
    check(r.returncode == 0, f'pointer {commands}: {r.stdout}')
    res = []
    for line in r.stdout.splitlines():
        v = line.split()
        if len(v) == 6:
            res.append(dict(command=v[0], under=v[1], cursor=v[2], live=int(v[5]),
                            old=tuple(float(x) for x in v[3].split(',')), new=tuple(float(x) for x in v[4].split(','))))
        else:
            res.append((v[0], tuple(float(x) for x in v[1].split(','))))
    return res


def reset(**kw):
    """One new window with default settings"""
    stop()
    for f in CONFIG, f'{T}/rectangle.plist':
        if os.path.exists(f):
            os.unlink(f)
    gsettings('set', SCHEMA, 'always-check-default-terminal', 'false')
    gt(**kw)
    wait(lambda: len(terms()) == 1 and re.search(r'\$ $', text(0).rstrip('\n')), 'prompt')


tests = []


class Skipped(Exception):
    pass


def test(func):
    tests.append(func)
    return func


def main():
    names = sys.argv[1:]
    failed = 0
    for func in tests:
        name = func.__name__
        if names and name not in names:
            continue
        start = time.time()
        try:
            if not running():
                reset()
            func()
            print(f'PASS {name}: {func.__doc__} ({time.time() - start:.1f} s)', flush=True)
        except Skipped as e:
            print(f'SKIP {name}: {func.__doc__}\n     {e}', flush=True)
        except Exception as e:
            failed += 1
            print(f'FAIL {name}: {func.__doc__}\n     {type(e).__name__}: {e}', flush=True)
            if not isinstance(e, Failed):
                traceback.print_exc()
            try:
                for w in windows():
                    ctl('winshot', w['n'], f'{T}/shots/fail-{name}-{w["n"]}.png')
            except OSError:
                print('     the server is not running')
    if not names or 'keep' not in names:
        stop()
    print(f'{failed} failed')
    return 1 if failed else 0
