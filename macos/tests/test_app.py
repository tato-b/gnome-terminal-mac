#!/usr/bin/env python3
"""See gt.py"""
from gt import *


# Basics

@test
def shell():
    """The shell starts, gets input, and has the right environment"""
    reset()
    run('echo $((40+2)) $TERM $COLORTERM $(tput cols)x$(tput lines)', r'^42 xterm-256color truecolor 80x24$')
    run('echo ${LANG##*.} $VTE_VERSION ${GNOME_TERMINAL_SCREEN:0:5}', r'^UTF-8 8403 /org/$')
    run('echo x${GTK_PATH}x${XDG_DATA_DIRS}x${GSETTINGS_BACKEND}x${DBUS_SESSION_BUS_ADDRESS}x', r'^xxxxx$')
    run('sleep 100')
    time.sleep(0.5)
    key('ctrl+c')
    run('echo status $?', r'^status 130$')
    run('tty; ps -o tpgid= -p $$ | wc -l', r'^/dev/ttys\d+$')


@test
def unicode_and_colors():
    """Unicode, wide characters, attributes and all kinds of colors"""
    run('clear; printf "\\u10d2\\u10d0\\u10db\\u10d0 \\u65e5\\u672c \\u0416 \\U1f600 e\\u0301|\\n"', '^გამა 日本 Ж 😀 e\u0301[|]$')
    run("for i in {0..15}; do printf '\\e[48;5;%dm  ' $i; done; printf '\\e[0m\\n'")
    run("printf '\\e[1mbold\\e[0m \\e[3mitalic\\e[0m \\e[4:3munder\\e[0m \\e[9mstrike\\e[0m \\e[38;2;255;100;0mtrue\\e[0m\\n'",
        '^bold italic under strike true$')
    ctl('winshot', active(), f'{T}/shots/colors.png')


@test
def resize():
    """Resizing the window changes the size of the terminal"""
    n = active()
    ctl('resize', n, 1100, 760)
    run('clear; echo size $(tput cols)x$(tput lines)', r'^size 1\d\dx3\d$')
    menu('Terminal', '1. 80×24')
    time.sleep(0.6)
    run('clear; echo size $(tput cols)x$(tput lines)', r'^size 80x24$')
    check(ctl('action', n, 'win.size-to::132x43') != '', 'size action')
    menu('Terminal', '4. 132×43')
    time.sleep(0.6)
    run('clear; echo size $(tput cols)x$(tput lines)', r'^size 132x43$')
    menu('Terminal', '1. 80×24')


def drag_edges(n, frame, step, inner=(0, -1), outer=(1, 5, 10)):
    """Drags each edge and corner with the real pointer, from both sides of it"""
    x, y, w, h = frame
    cursors = dict(l='ew', r='ew', t='ns', b='ns', lt='nwse', rb='nwse', rt='nesw', lb='nesw')
    dx, dy = 40 // step[0] * step[0], 44 // step[1] * step[1]
    for edge, cursor in cursors.items():
        for out in (outer[1],) if len(edge) == 2 else inner + outer:
            mx = -dx if 'l' in edge else dx if 'r' in edge else 0
            my = -dy if 't' in edge else dy if 'b' in edge else 0
            along = 0 if len(edge) == 2 else 200
            r = pointer(n, f'ax,{x},{y},{w},{h}', f'{edge},{out},{along},{mx},{my}')[1]
            old = r['old']
            new = (old[0] + min(mx, 0), old[1] + min(my, 0), old[2] + abs(mx), old[3] + abs(my))
            check(r['new'] == new, f'{edge} {out}: {r}, not {new}')
            check(r['live'] > 1, f'{edge} {out}: not while dragging, {r}')
            check(r['under'] == ('border' if out > 0 else 'window') and r['cursor'] == cursor, f'{edge} {out}: {r}')


@test
def resize_edges():
    """The window can be resized at its edges and corners, with the real pointer"""
    # In the foreground, the background mode replaces the position of the pointer
    os.environ['GT_TEST_FOREGROUND'] = '1'
    try:
        reset()
        resize_edges_real()
    finally:
        del os.environ['GT_TEST_FOREGROUND']
        stop()


def resize_edges_real():
    n = active()
    # Right after the start
    r = pointer(n, 'r,2,200,30,0', 'axlist')
    check(r[0]['new'][2] == r[0]['old'][2] + 30, f'after the start: {r}')
    check([w[0] for w in r[1:]] == ['AXStandardWindow'], f'other apps see something else: {r}')

    # Columns and rows of the default font
    drag_edges(n, (300, 132, 814, 577), (10, 22))
    r = pointer(n, 'ax,300,132,814,577', 'l,11,200,-40,0', 'r,11,200', 'r,-5,200', 'r,2,200,27,0', 'b,2,200,0,25',
                'rb,2,0,-900,-900', 'ax,300,132,814,577', 't,2,200,0,-300')
    check(r[1]['under'] == r[2]['under'] == 'other', f'too wide: {r}')
    check(r[3]['under'] == 'window' and r[3]['cursor'] == 'arrow', f'scrollbar: {r[3]}')
    check(r[4]['new'][2] == r[4]['old'][2] + 20 and r[5]['new'][3] == r[5]['old'][3] + 22, f'character cells: {r}')
    check(r[6]['new'][2] < 400 and 50 < r[6]['new'][3] < 200, f'minimum size: {r[6]}')
    check(r[8]['new'][1] >= screens_top() and r[8]['new'][3] > r[8]['old'][3], f'below the menu bar: {r[8]}')

    # Not while maximized, but afterwards
    menu('Window', 'Maximize')
    wait(lambda: terms()[0]['zoomed'], 'maximize')
    time.sleep(1)
    r = pointer(n, 'l,-1,200,40,0')
    check(r[0]['new'] == r[0]['old'], f'maximized: {r}')
    menu('Window', 'Maximize')
    wait(lambda: not terms()[0]['zoomed'], 'restore')
    time.sleep(1)
    r = pointer(n, 'l,2,200,-20,0')
    check(r[0]['new'][2] == r[0]['old'][2] + 20, f'restored: {r}')

    # Like the halves and quarters of a window manager, which leave no gaps
    x, y, w, h = server_area()
    for part in ((x, y, w // 2, h), (x + w // 2, y, w // 2, h), (x, y, w // 2, h // 2)):
        r = pointer(n, 'ax,%d,%d,%d,%d' % part, 'r,2,200,-40,0' if part[0] == x else 'l,2,200,40,0')
        check(r[0][1] == part, f'arranged: {r}')
        check(20 <= part[2] - r[1]['new'][2] <= 60, f'part of the screen: {r}')

    # With tabs
    key('ctrl+shift+t')
    key('ctrl+shift+t')
    time.sleep(0.8)
    r = pointer(n, 'ax,300,132,814,577', 'r,3,300,-40,0', 't,3,300,0,44', 'l,0,300,-30,0')
    check([a['new'] != a['old'] for a in r[1:]] == [True] * 3, f'with tabs: {r}')

    # The preferences have a fixed size, and don't look like they could be resized
    gt('--preferences')
    w = wait(lambda: windows('gnome-terminal-preferences'), 'preferences', 15)[0]
    time.sleep(1)
    for r in pointer(w['n'], 'l,0,200,-40,0', 'b,2,200,0,40'):
        check(r['new'] == r['old'] and r['cursor'] == 'arrow', f'preferences: {r}')


def server_area():
    """What macOS leaves for windows on the main display, from its top left corner"""
    full, (x, y, w, h) = screens()[0][:2]
    return x, full[3] - y - h, w, h


def screens_top():
    return server_area()[1]


@test
def scrollback():
    """Scrollback, with the keyboard and the mouse wheel position kept"""
    run('clear; seq 1 500', r'^500$')
    check('\n450\n' not in text(), 'scrolled')
    key('shift+PageUp')
    key('shift+PageUp')
    wait(lambda: '\n450\n' in text(), 'page up')
    key('ctrl+shift+Up')
    key('shift+Home')
    time.sleep(0.2)
    check('\n500\n' not in text(), 'home')
    key('shift+End')
    wait(lambda: '\n500\n' in text(), 'end')


# Clipboard

@test
def clipboard():
    """Copy, copy as HTML, paste, select all, with GNOME and macOS shortcuts"""
    run('clear; echo "copy me"', '^copy me$')
    t = terminal()
    ctl('clipset', 'old')
    line = text().split('\n').index('copy me')
    Widget.click(t, clicks=2, dx=30, dy=20 * line + 10)
    check(ctl('clip') == 'old', 'selecting must not change the clipboard')
    key('ctrl+shift+c')
    wait(lambda: ctl('clip') == 'copy', 'copy with Ctrl+Shift+C')
    menu('Edit', 'Copy as HTML')
    wait(lambda: '<pre>' in ctl('clip', 'public.html') and 'utf-8' in ctl('clip', 'public.html'), 'HTML')
    ctl('clipset', 'echo pasted-1')
    key('ctrl+shift+v')
    key('Return')
    wait(lambda: re.search('^pasted-1$', text(), re.M), 'paste with Ctrl+Shift+V')
    ctl('clipset', 'echo pasted-2')
    key('cmd+v')
    key('Return')
    wait(lambda: re.search('^pasted-2$', text(), re.M), 'paste with Command-V')
    key('cmd+a')
    key('cmd+c')
    wait(lambda: 'pasted-2' in ctl('clip'), 'Command-A, Command-C')
    ctl('clipset', 'a\\tb  \\u10d2 "q"')
    run('cat -vet', None)
    key('ctrl+shift+v')
    key('Return')
    wait(lambda: 'a^Ib' in text(), 'special characters')
    key('ctrl+c')


@test
def bracketed_paste():
    """Multi-line pastes don't run by themselves"""
    run('clear')
    ctl('clipset', 'echo one-$((1+1))\\necho two\\n')
    key('ctrl+shift+v')
    time.sleep(0.6)
    check('one-2' not in text(), 'pasted commands have been run')
    key('ctrl+c')


@test
def primary_paste():
    """The middle button pastes the selection"""
    run('clear; echo prim-ary', '^prim-ary$')
    t = terminal()
    line = text().split('\n').index('prim-ary')
    t.click(clicks=2, dx=30, dy=20 * line + 10)
    t.click(button=2, dx=300, dy=200)
    wait(lambda: re.search(r'\$ prim(-ary)?$', text(), re.M), 'middle click')
    key('ctrl+c')


@test
def drop():
    """Files, links and text dropped on the terminal"""
    run('clear')
    n = active()
    ctl('drop', n, 200, 200, 'file', '/usr/share/man', "/private/tmp/it's a file")
    wait(lambda: "'/usr/share/man' '/private/tmp/it'\\''s a file'" in text(), 'files')
    key('ctrl+c')
    ctl('drop', n, 200, 200, 'text', 'some text')
    wait(lambda: '$ some text' in text(), 'text')
    key('ctrl+c')
    ctl('drop', n, 200, 200, 'url', 'https://example.org/x?y')
    wait(lambda: 'https://example.org/x?y' in text(), 'link')
    key('ctrl+c')


# Tabs and windows

@test
def tabs_basic():
    """New tabs, in the same directory; switching, moving and closing them"""
    reset()
    run('cd /usr/share; echo ok', '^ok$')
    key('ctrl+shift+t')
    wait(lambda: ntabs() == 2, 'new tab')
    run('pwd', '^/usr/share$')
    run('cd /usr/lib; echo tab2', '^tab2$')
    key('cmd+t')
    wait(lambda: ntabs() == 3, 'new tab with Command-T')
    run('pwd; echo tab3', '^/usr/lib$')
    key('ctrl+PageUp')
    wait(lambda: 'tab2' in text(), 'Ctrl+PgUp')
    key('ctrl+PageDown')
    wait(lambda: 'tab3' in text(), 'Ctrl+PgDn')
    key('alt+1')
    wait(lambda: 'tab2' not in text() and 'tab3' not in text(), 'Alt+1')
    key('alt+2')
    wait(lambda: 'tab2' in text(), 'Alt+2')
    key('ctrl+shift+PageUp')
    key('alt+1')
    wait(lambda: 'tab2' in text(), 'Ctrl+Shift+PgUp')
    key('ctrl+shift+PageDown')
    key('alt+2')
    wait(lambda: 'tab2' in text(), 'Ctrl+Shift+PgDn')
    key('ctrl+shift+w')
    wait(lambda: ntabs() == 2, 'close tab')


@test
def tabs_mouse():
    """Tabs with the mouse: select, reorder, menu, detach, close button"""
    reset()
    run('echo first', '^first$')
    key('ctrl+shift+t')
    wait(lambda: ntabs() == 2, 'new tab')
    run('echo second', '^second$')
    n = active()
    a, b = tabs()
    a.click()
    wait(lambda: 'first' in text(), 'click on a tab')
    x, y = a.x + a.w // 2, a.y + a.h // 2
    ctl('mouse', n, 'move', 1, x, y)
    ctl('mouse', n, 'down', 1, x, y)
    for i in range(20):
        ctl('mouse', n, 'drag', 1, x + (b.x - a.x + 40) * i // 19, y)
        time.sleep(0.04)
    ctl('winshot', n, f'{T}/shots/tab-drag.png')
    ctl('mouse', n, 'up', 1, b.x + b.w // 2 + 40, y)
    time.sleep(0.4)
    key('alt+2')
    wait(lambda: 'first' in text(), 'tab moved with the mouse')
    tabs()[1].click(button=3)
    pick('Detach Terminal')
    wait(lambda: len(terms()) == 2, 'tab detached')
    stop()


@test
def windows_and_cwd():
    """New windows, also from the command line; the directory is inherited"""
    reset()
    run('cd /usr/share; echo ok', '^ok$')
    key('ctrl+shift+n')
    wait(lambda: len(terms()) == 2, 'new window')
    wait(lambda: 'share$' in text(), 'cwd')
    key('cmd+n')
    wait(lambda: len(terms()) == 3, 'new window with Command-N')
    key('ctrl+shift+q')
    wait(lambda: len(terms()) == 2, 'close window')
    key('cmd+w')
    wait(lambda: len(terms()) == 1, 'close window with Command-W')
    gt(cwd='/private/tmp')
    wait(lambda: len(terms()) == 2 and '/private/tmp$' in text(), 'window of the command')


# Find, zoom, full screen

@test
def find_text():
    """Find, next, previous, regular expressions"""
    reset()
    run('clear; seq 1 300 | sed s/^/line/', '^line300$')
    key('ctrl+shift+f')
    entry = wait(lambda: next((w for t in windows() for w in widgets(t['n']) if w.type == 'GtkSearchEntry'), None),
                 'search popover')
    ctl('type', entry.top, 'line42')
    time.sleep(0.5)
    key('Return', entry.top)
    wait(lambda: any(re.search('^line42$', text(w['n']), re.M) for w in terms()), 'found and scrolled to the match')
    ctl('winshot', entry.top, f'{T}/shots/find.png')
    key('Escape', entry.top)
    time.sleep(0.4)
    check(not any(w.type == 'GtkSearchEntry' for t in windows() for w in widgets(t['n'])), 'popover closed')
    key('ctrl+shift+g')
    key('ctrl+shift+h')
    key('ctrl+shift+j')

    # Regular expression
    key('ctrl+shift+f')
    entry = wait(lambda: next((w for t in windows() for w in widgets(t['n']) if w.type == 'GtkSearchEntry'), None),
                 'search popover')
    find(entry.top, id='regex_checkbutton').click()
    key('cmd+a', entry.top)
    ctl('type', entry.top, 'e1[2-3]7$')
    time.sleep(0.5)
    key('Return', entry.top)
    wait(lambda: any(re.search('^line137$', text(w['n']), re.M) for w in terms()), 'regular expression')
    key('Escape', entry.top)


@test
def more_text():
    """Mouse wheel, rewrapping, triple click"""
    reset()
    run('clear; seq 1 500', '^500$')
    n = active()
    ctl('mouse', n, 'move', 1, 200, 200)
    for _ in range(5):
        ctl('wheel', n, 200, 200, 5)
    wait(lambda: '\n500\n' not in text(), 'wheel scrolls up')
    for _ in range(9):
        ctl('wheel', n, 200, 200, -5)
    wait(lambda: '\n500\n' in text(), 'and down')
    run('clear; printf "%0100d\\n" 7')
    # Wrapped lines are joined in the text, so it has less lines than the terminal
    wait(lambda: re.search('^0{99}7$', text(), re.M) and text().count('\n') == 23, 'wrapped')
    menu('Terminal', '3. 132×24')
    wait(lambda: re.search('^0{99}7$', text(), re.M) and text().count('\n') == 24, 'rewrapped')
    menu('Terminal', '1. 80×24')
    run('clear; echo three little words', '^three little words$')
    line = text().split('\n').index('three little words')
    terminal().click(clicks=3, dx=30, dy=20 * line + 10)
    key('ctrl+shift+c')
    wait(lambda: ctl('clip').strip() == 'three little words', 'triple click')
    gt('--window', '--hide-menubar', '--active', f'--profile={DEFAULT_NAME}', '--no-environment')
    wait(lambda: len(terms()) == 2, 'more options')


@test
def zoom():
    """Zoom in, out and normal"""
    run('clear')
    def scale():
        return float(ctl('get', active(), 'font-scale'))
    key('ctrl+shift+plus')
    key('ctrl+shift+plus')
    wait(lambda: scale() > 1.3, 'Ctrl++')
    key('ctrl+0')
    wait(lambda: scale() == 1, 'Ctrl+0')
    key('ctrl+minus')
    wait(lambda: scale() < 1, 'Ctrl+-')
    key('cmd+0')
    wait(lambda: scale() == 1, 'Command-0')
    key('cmd+=')
    wait(lambda: scale() > 1, 'Command-=')
    key('ctrl+0')


@test
def read_only_and_reset():
    """Read-only mode, reset, reset and clear"""
    menu('Terminal', 'Read-Only')
    ctl('type', active(), 'nothing')
    time.sleep(0.4)
    check('nothing' not in text(), 'input in read-only mode')
    menu('Terminal', 'Read-Only')
    run('echo; seq 1 100', '^100$')
    menu('Terminal', 'Reset and Clear')
    wait(lambda: '100' not in text(), 'reset and clear')
    key('Return')


# Preferences

def open_prefs():
    menu('Application', 'Settings…')
    menu('Application', 'Settings…')  # twice while it starts must be fine
    wait(lambda: running('gnome-terminal-preferences') and windows('gnome-terminal-preferences'), 'preferences', 15)
    time.sleep(0.5)


def pw():
    return windows('gnome-terminal-preferences')


def pfind(**attrs):
    for w in pw():
        r = find(w['n'], prefs, **attrs)
        if r:
            return r
    return None



@test
def preferences_global():
    """Preferences: general and shortcuts pages"""
    reset()
    open_prefs()
    prefs('winshot', 0, f'{T}/shots/prefs-general.png')
    pfind(id='new-terminal-mode-combobox').click()
    popup = wait(lambda: menus('gnome-terminal-preferences'), 'combo box menu')[0]
    items = [w for w in widgets(popup['n'], prefs) if w.type == 'GtkMenuItem']
    check(len(items) == 2, 'items')
    time.sleep(0.5)
    items[1].click()
    wait(lambda: "new-terminal-mode='tab'" in settings(), 'combo box saved')
    check(pfind(id='new-terminal-mode-combobox').active == 1, 'combo box')
    check(pfind(id='option-as-alt-combobox').active == 0, 'Option as Alt')
    pfind(type='GtkLabel', text='Shortcuts').click()
    b = wait(lambda: pfind(id='disable-shortcuts-checkbutton'), 'shortcuts page')
    prefs('winshot', 0, f'{T}/shots/prefs-shortcuts.png')
    b.click()
    wait(lambda: 'shortcuts-enabled=false' in settings(), 'saved')
    time.sleep(0.5)
    key('ctrl+shift+t')
    time.sleep(0.8)
    check(ntabs() == 1, 'shortcuts are disabled')
    pfind(id='disable-shortcuts-checkbutton').click()
    wait(lambda: 'shortcuts-enabled=false' not in settings(), 'saved')


@test
def preferences_profiles():
    """Preferences: create, edit, clone, rename and delete profiles"""
    def names():
        ids = json.loads(gsettings('get', 'org.gnome.Terminal.ProfilesList', 'list').replace("'", '"').replace('@as ', ''))
        res = {}
        for i in ids:
            res[gsettings('get', f'org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:{i}/',
                          'visible-name').strip("'")] = i
        return res

    def dialog(name):
        e = wait(lambda: pfind(id='popover-dialog-entry'), 'name entry')
        prefs('key', e.top, 'cmd', KEYS['a'])
        prefs('type', e.top, name)
        time.sleep(0.2)
        pfind(id='popover-dialog-ok').click()

    wait(lambda: pfind(id='add-profile-button') or pfind(type='GtkLabel', text='Profiles'), 'sidebar')
    add = [w for w in widgets(pw()[-1]['n'], prefs) if w.type == 'GtkButton' and w.id == '-' and w.x < 260]
    check(add, 'add button')
    add[0].click()
    dialog('testing')
    wait(lambda: 'testing' in names(), 'created')
    pid = names()['testing']
    path = f'org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:{pid}/'
    wait(lambda: pfind(type='GtkLabel', text='testing'), 'listed').click()
    prefs('winshot', 0, f'{T}/shots/prefs-text.png')
    pfind(type='GtkLabel', text='Colors').click()
    time.sleep(0.3)
    prefs('winshot', 0, f'{T}/shots/prefs-colors.png')
    pfind(type='GtkLabel', text='Scrolling').click()
    time.sleep(0.3)
    cb = pfind(type='GtkCheckButton', id='scrollback-limited-checkbutton') or \
        pfind(type='GtkCheckButton', id='scroll-on-output-checkbutton')
    cb.click()
    prefs('winshot', 0, f'{T}/shots/prefs-scrolling.png')
    wait(lambda: 'scrollback-unlimited=true' in settings() or 'scroll-on-output=true' in settings(), 'edited')
    pfind(type='GtkLabel', text='Command').click()
    time.sleep(0.3)
    prefs('winshot', 0, f'{T}/shots/prefs-command.png')
    pfind(type='GtkLabel', text='Compatibility').click()
    time.sleep(0.3)
    prefs('winshot', 0, f'{T}/shots/prefs-compat.png')

    def profile_menu(item):
        # Of the selected profile
        next(w for w in widgets(pw()[-1]['n'], prefs) if w.type == 'GtkMenuButton').click()
        (wait(lambda: pfind(type='GtkModelButton', text=item) or pfind(type='GtkLabel', text=item), item)).click()

    profile_menu('Clone…')
    dialog('cloned')
    wait(lambda: 'cloned' in names(), 'cloned')
    profile_menu('Rename…')
    dialog('renamed')
    wait(lambda: 'renamed' in names() and 'cloned' not in names(), 'renamed')
    path = path.replace(pid, names()['renamed'])
    gsettings('set', path, 'default-size-columns', '100')
    time.sleep(1)
    gt('--window-with-profile=renamed')
    wait(lambda: len(terms()) == 2, 'window with the profile')
    run('echo cols $(tput cols)', '^cols 100$')
    profile_menu('Delete…')
    wait(lambda: pfind(id='popover-dialog-ok'), 'confirmation').click()
    wait(lambda: 'renamed' not in names() and 'testing' in names(), 'deleted')
    close_prefs()


@test
def signals():
    """Ending the app with a signal also ends its message bus"""
    for sig in 'TERM', 'HUP':
        reset()
        pids = subprocess.run(['pgrep', '-f', f'{RUN}/bus.conf'], capture_output=True, text=True).stdout.split()
        check(len(pids) == 1, f'one bus: {pids}')
        server = subprocess.run(['ps', '-o', 'ppid=', '-p', terminal_pid()], capture_output=True, text=True).stdout.strip()
        os.kill(int(server), getattr(__import__('signal'), 'SIG' + sig))
        wait(lambda: not running(), 'server ends')
        wait(lambda: subprocess.run(['pgrep', '-f', f'{RUN}/bus.conf'], capture_output=True).returncode == 1, 'bus ends')


def terminal_pid():
    """The process ID of the shell"""
    run('echo pid=$$', r'^pid=\d+$')
    return re.search(r'^pid=(\d+)$', text(), re.M)[1]


@test
def launch():
    """Launching the app itself, like Finder does, opens one window"""
    stop()
    subprocess.Popen([f'{APP}/Contents/MacOS/gnome-terminal-server'], start_new_session=True,
                     stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    wait(lambda: len(terms()) == 1 and re.search(r'\$ $', text(0).rstrip('\n')), 'window')
    time.sleep(1)
    check(len(terms()) == 1, 'only one')


@test
def persistence():
    """Settings are kept after a restart"""
    default = gsettings('get', 'org.gnome.Terminal.ProfilesList', 'default').strip("'")
    path = f'org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:{default}/'
    gsettings('set', path, 'default-size-columns', '90')
    gsettings('set', path, 'background-color', '#ff0000')
    stop()
    gt()
    wait(lambda: re.search(r'\$ $', text(0).rstrip('\n')), 'prompt')
    run('echo cols $(tput cols)', '^cols 90$')
    check('default-size-columns=90' in settings(), 'file')


# Closing

@test
def close_confirmation():
    """Closing asks if something is still running"""
    reset()
    run('sleep 100')
    time.sleep(0.7)
    key('ctrl+shift+w')
    d = wait(lambda: [w for w in windows() if w['type'] == 'GtkMessageDialog'], 'dialog')[0]
    ctl('winshot', d['n'], f'{T}/shots/confirm.png')
    find(d['n'], type='GtkLabel', text='Cancel').click()
    time.sleep(0.5)
    check(len(windows()) == 1, 'canceled')
    key('ctrl+c')
    time.sleep(0.5)
    key('ctrl+shift+w')
    wait(lambda: not terms() if running() else True, 'closes without asking')


@test
def clean_exit():
    """Nothing stays behind"""
    reset()
    run('exit')
    wait(lambda: not running(), 'exits after the last window', 15)
    time.sleep(0.5)
    out = subprocess.run(['ps', '-axo', 'command'], capture_output=True, text=True).stdout
    check(f'{RUN}/bus.conf' not in out, 'dbus-daemon is gone')


# Links

@test
def links():
    """Links open with Ctrl+click; found in the text, and explicit ones"""
    reset()
    os.makedirs(f'{T}/links', exist_ok=True)
    with open(f'{T}/links/tool.command', 'w') as f:
        f.write('#!/bin/sh\n')
    os.chmod(f'{T}/links/tool.command', 0o755)
    host = socket.gethostname()
    with open(f'{T}/links/text', 'w') as f:
        f.write('https://example.org/a?b=c#d\n'
                'mail me@example.org\n'
                '\033]8;;https://example.org/explicit\033\\explicit\033]8;;\033\\\n'
                f'\033]8;;file://{host}{T}/links/tool.command\033\\dangerous\033]8;;\033\\\n'
                'man:ls(1)\n')
    run(f"clear; cat {shlex.quote(T + '/links/text')}", '^dangerous$')
    t = terminal()
    lines = text().split('\n')

    def click(what):
        i = next(i for i, l in enumerate(lines) if what in l)
        ctl('opened')
        t.click(mods='ctrl', dx=(lines[i].index(what) + 3) * 9, dy=i * 20 + 10)
        for _ in range(15):
            time.sleep(0.2)
            if r := ctl('opened').strip():
                return r
        return ''

    check(click('https://') == 'open https://example.org/a?b=c#d', 'URL')
    check(click('me@') == 'open mailto:me@example.org', 'mail address')
    check(click('explicit') == 'open https://example.org/explicit', 'explicit link')
    r = click('dangerous')
    check(r.startswith('reveal file:'), f'programs are only shown in Finder: {r!r}')
    check(click('man:ls') == '', 'man page')
    wait(lambda: ntabs() == 2 and 'LS(1)' in text().upper(), 'man page in a tab')
    key('q')


# Menus

@test
def context_menu():
    """The context menu, and copying a link with it"""
    reset()
    run('clear; echo https://example.org/menu', '^https')
    t = terminal()
    i = text().split('\n').index('https://example.org/menu')
    t.click(button=3, dx=40, dy=i * 20 + 10)
    popup = wait(lambda: menus(), 'menu')[0]
    ctl('winshot', popup['n'], f'{T}/shots/context-menu.png')
    labels = [w.text for w in widgets(popup['n']) if w.text]
    for l in ['Open Link', 'Copy Link', 'Copy', 'Copy as HTML', 'Paste', 'Read-Only', 'Preferences', 'New Terminal']:
        check(l in labels, f'{l} in {labels}')
    pick('Copy Link')
    wait(lambda: ctl('clip') == 'https://example.org/menu', 'copied')


@test
def header_menu():
    """The menu in the title bar"""
    reset()
    find(id='menubutton').click()
    time.sleep(0.6)
    ws = [(w, l) for w in windows() for l in widgets(w['n']) if l.text]
    labels = [l.text for w, l in ws]
    ctl('winshot', ws[0][0]['n'], f'{T}/shots/header-menu.png')
    for l in ['New Window', 'Full Screen', 'Read-Only', 'Preferences', 'Advanced', 'Help', 'About']:
        check(l in labels, f'{l} in {labels}')
    key('Escape')
    gsettings('set', 'org.gnome.Terminal.Legacy.Keybindings:/org/gnome/terminal/legacy/keybindings/', 'header-menu', 'F10')
    time.sleep(0.5)
    key('F10')
    time.sleep(0.4)
    check(any(l.text == 'New Window' for w in windows() for l in widgets(w['n'])), 'with a custom shortcut')
    key('Escape')


@test
def menubar():
    """The macOS menu bar has the GNOME Terminal menus, and they work"""
    out = ctl('menubar')
    for l in ['File', 'Edit', 'View', 'Search', 'Terminal', 'Help']:
        check(re.search(f'^{l} ', out, re.M), l)
    menu('View', 'Show Menubar')
    wait(lambda: find(type='GtkMenuBar'), 'menu bar in the window')
    ctl('winshot', active(), f'{T}/shots/menubar.png')
    menu('View', 'Show Menubar')
    wait(lambda: not find(type='GtkMenuBar'), 'no menu bar in the window')
    menu('Help', 'Contents')
    wait(lambda: 'gnome-terminal/index.html' in ctl('opened'), 'help')
    menu('Help', 'About')
    d = wait(lambda: [w for w in windows() if w['type'] == 'GtkAboutDialog'], 'about')[0]
    ctl('winshot', d['n'], f'{T}/shots/about.png')
    key('Escape', d['n'])


# macOS

@test
def cocoa():
    """Dock menu, reopening, opening files and folders, services, quitting"""
    reset()
    check('New Window' in ctl('dockmenu') and 'Preferences' in ctl('dockmenu'), 'Dock menu')
    ctl('reopen')
    time.sleep(0.8)
    check(len(terms()) == 1, 'reopen with a window')
    ctl('openfile', '/usr/share')
    wait(lambda: len(terms()) == 2 and 'share$' in text(), 'folder')
    script = f'{T}/a "b\'s" script.command'
    with open(script, 'w') as f:
        f.write('#!/bin/sh\necho "ran $0"\n')
    os.chmod(script, 0o755)
    ctl('openfile', script)
    wait(lambda: len(terms()) == 3 and 'ran ' + script in text().replace('\n', ''), 'script')
    run('echo still $((1+1))', '^still 2$')
    check(ctl('service', 'openTabHere', '/usr/lib') == 'OK\n', 'service')
    wait(lambda: any('lib$' in text(w['n']) for w in terms()), 'folder in a tab')
    ctl('service', 'openWindowHere', '/usr/lib')
    wait(lambda: len(terms()) == 4, 'folder in a window')
    ctl('quit')
    wait(lambda: not running(), 'quit', 15)


@test
def quit_confirmation():
    """Quitting asks for windows with running programs"""
    reset()
    run('sleep 100')
    time.sleep(0.7)
    ctl('quit')
    d = wait(lambda: [w for w in windows() if w['type'] == 'GtkMessageDialog'], 'dialog')[0]
    find(d['n'], type='GtkLabel', text='Cancel').click()
    time.sleep(0.5)
    check(len(windows()) == 1, 'canceled')
    key('ctrl+c')


@test
def option_key():
    """The Option keys as Alt, or for special characters"""
    reset()
    run('clear; cat -v')
    key('alt+f')
    key('ralt+b')
    key('Return')
    wait(lambda: '^[f^[b' in text(), 'both are Alt')
    set_global('macos-option-as-alt', 'left')
    key('alt+f')
    key('ralt+b')
    key('Return')
    wait(lambda: '^[fM-bM^HM-+' in text() or '^[f∫' in text(), 'right one types characters')
    set_global('macos-option-as-alt', 'none')
    key('ralt+b')
    key('Return')
    key('ctrl+c')
    set_global('macos-option-as-alt', 'both')


# Command line

@test
def command_line():
    """Options of the command"""
    reset()
    r = gt('--version')
    check('GNOME Terminal 3.60.0' in r.stdout, r.stdout)
    check('--wait' in gt('--help-all').stdout or '--wait' in gt('--help-terminal-options').stdout, 'help')
    # The variable is not passed to the shell, like all GNOME_TERMINAL_ ones
    run(f'GNOME_TERMINAL_MACOS_RUNTIME_DIR="{RUN}" "{CLIENT}" --tab --title=Named --working-directory=/usr/share -- '
        # Not a shell, which may set its own title
        "sh -c 'pwd; sleep 5'")
    wait(lambda: ntabs() == 2 and find(type='GtkLabel', text='Named') and '/usr/share\n' in text(), 'tab')
    gt('--window', '--geometry=100x30', '--', 'sh', '-c', 'tput cols; tput lines; echo "[$0]" ; sleep 5', 'a b')
    wait(lambda: len(terms()) == 2 and re.search(r'^100\n30\n\[a b\]$', text(), re.M), 'geometry and command')
    start = time.time()
    gt('--wait', '--', 'sleep', '2')
    check(time.time() - start > 1.9, '--wait')
    r = gt('--wait', '--', 'sh', '-c', 'exit 7', ok=False)
    check(r.returncode == 7, f'exit code {r.returncode}')
    gt('--maximize')
    wait(lambda: any(w['zoomed'] for w in terms()), 'maximize')
    gt('--window', '--tab', '--tab')
    wait(lambda: any(len(tabs(w['n'])) == 3 for w in terms()), 'window with tabs')
    r = gt('--nonsense', ok=False)
    check(r.returncode != 0, 'wrong option')
    gt('--window', '--zoom=1.5')
    wait(lambda: float(ctl('get', active(), 'font-scale')) == 1.5, 'zoom')
    gt('--preferences')
    wait(lambda: running('gnome-terminal-preferences') and pw(), 'preferences')
    close_prefs()
    gt('-e', 'sh -c "echo old-style; sleep 9"')
    wait(lambda: 'old-style' in text(), '-e')


@test
def early_output():
    """Nothing is lost of what a command writes right after its window opens"""
    reset()
    first, count = active(), int(os.environ.get('GT_TEST_REPEAT', 30))
    lost = []
    for i in range(count):
        gt('--', 'sh', '-c', f'echo early-{i}; exec cat')
        n = wait(lambda: next((w['n'] for w in terms() if w['n'] != first), None), 'window')
        end = time.time() + 1.5
        while f'early-{i}' not in text(n) and time.time() < end:
            time.sleep(0.05)
        if f'early-{i}' not in text(n):
            lost.append(i)
        key('ctrl+d', n)
        wait(lambda: len(terms()) == 1, 'closed')
    check(not lost, f'{len(lost)} of {count} windows lost it')
    # The settings have to be there as early
    for i in range(count):
        gt('--geometry=100x30', '--', 'sh', '-c', 'stty -a; echo done; exec cat')
        n = wait(lambda: next((w['n'] for w in terms() if w['n'] != first), None), 'window')
        wait(lambda: 'done' in text(n), 'settings')
        check('30 rows; 100 columns' in text(n), f'{i}: size: {text(n)}')
        check(re.search('[ \\n]iutf8', text(n)), f'{i}: UTF-8 mode: {text(n)}')
        key('ctrl+d', n)
        wait(lambda: len(terms()) == 1, 'closed')


@test
def config_files():
    """Loading the configuration of windows"""
    reset()
    f = f'{T}/saved.conf'
    with open(f, 'w') as out:
        out.write('''[GNOME Terminal Configuration]
Version=1
CompatVersion=1
Windows=Window0;

[Window0]
Geometry=90x20
Terminals=Terminal0;Terminal1;
ActiveTerminal=Terminal1

[Terminal0]
WorkingDirectory=/usr

[Terminal1]
WorkingDirectory=/usr/share
''')
    gt(f'--load-config={f}')
    wait(lambda: len(terms()) == 2 and ntabs() == 2 and 'share$' in text(), 'loaded')
    run('echo $(tput cols)x$(tput lines)', '^90x20$')


@test
def window_states():
    """Maximize with a double click on the header bar, minimize"""
    reset()
    n = active()
    old = windows()[0]
    header = find(n, type='TerminalHeaderbar')
    for zoomed in True, False:
        header.click(clicks=2, dx=header.w // 3)
        wait(lambda: windows()[0]['zoomed'] == zoomed, f'zoomed: {zoomed}')
        time.sleep(1)
    now = windows()[0]
    check((now['w'], now['h']) == (old['w'], old['h']), 'old size')
    menu('Window', 'Maximize')
    wait(lambda: windows()[0]['zoomed'], 'maximized from the menu')
    menu('Window', 'Maximize')
    # The first of the three buttons on the right
    button = [w for w in widgets() if w.type == 'GtkButton' and w.y < 47][-3]
    for minimize in button.click, lambda: key('cmd+m', n):
        time.sleep(1)
        minimize()
        wait(lambda: windows()[0]['mini'], 'minimized')
        time.sleep(1)
        ctl('reopen')
        wait(lambda: not windows()[0]['mini'], 'back')


@test
def exit_actions():
    """What happens when the command ends or can't start"""
    reset()
    default = gsettings('get', 'org.gnome.Terminal.ProfilesList', 'default').strip("'")
    path = f'org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:{default}/'
    gsettings('set', path, 'exit-action', 'hold')
    time.sleep(0.5)
    run('exit 3')
    label = 'The child process exited normally with status 3.'
    wait(lambda: any(w.text and label in w.text for w in widgets()), 'message')
    ctl('winshot', active(), f'{T}/shots/infobar.png')
    find(type='GtkLabel', text='Relaunch').click()
    wait(lambda: not any(w.text and label in w.text for w in widgets()), 'message is gone')
    time.sleep(1)
    run('echo again $((1+1))', '^again 2$')
    gsettings('set', path, 'use-custom-command', 'true')
    gsettings('set', path, 'custom-command', '/nonexistent/shell')
    time.sleep(0.5)
    key('ctrl+shift+n')
    wait(lambda: len(terms()) == 2, 'window')
    wait(lambda: any(w.text and '/nonexistent/shell' in w.text for w in widgets()), 'error message')
    gsettings('set', path, 'custom-command', "sh -c 'echo custom; exec cat'")
    time.sleep(0.5)
    key('ctrl+shift+n')
    wait(lambda: len(terms()) == 3 and 'custom' in text(), 'custom command')


@test
def appearance():
    """Colors, font, size, cursor and theme changes apply to open windows"""
    reset()
    default = gsettings('get', 'org.gnome.Terminal.ProfilesList', 'default').strip("'")
    path = f'org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:{default}/'

    def pixel(name):
        # Of an empty place in the terminal
        f = f'{T}/shots/{name}.png'
        time.sleep(0.8)
        ctl('shot', active(), f)
        subprocess.run(['sips', '-s', 'format', 'bmp', f, '--out', f'{T}/shots/{name}.bmp'],
                       capture_output=True, check=True)
        with open(f'{T}/shots/{name}.bmp', 'rb') as bmp:
            data = bmp.read()
        offset, w, h = (int.from_bytes(data[i:i + 4], 'little', signed=True) for i in (10, 18, 22))
        bpp = int.from_bytes(data[28:30], 'little') // 8
        stride = (w * bpp + 3) // 4 * 4
        p = offset + stride * (abs(h) // 3) + (w // 2) * bpp
        return tuple(data[p + 2 - i] for i in range(3))

    def near(a, b):
        return all(abs(x - y) < 14 for x, y in zip(a, b))

    c = pixel('adwaita')
    check(near(c, (0x1c, 0x1c, 0x1f)), f'Adwaita dark: {c}')
    gsettings('set', path, 'background-color', '#204060')
    c = pixel('blue')
    check(near(c, (0x20, 0x40, 0x60)), f'blue: {c}')
    width = windows()[0]['w']
    gsettings('set', path, 'use-system-font', 'false')
    gsettings('set', path, 'font', 'Menlo 20')
    wait(lambda: windows()[0]['w'] > width, 'bigger font, bigger window')
    for shape in 'ibeam', 'underline', 'block':
        gsettings('set', path, 'cursor-shape', shape)
    set_global('theme-variant', 'light')
    time.sleep(0.5)
    ctl('winshot', active(), f'{T}/shots/light.png')
    set_global('theme-variant', 'dark')
    time.sleep(0.5)
    ctl('winshot', active(), f'{T}/shots/dark.png')
    run('echo still $((1+1))', '^still 2$')


@test
def profile_options():
    """More profile settings: keys, encoding, spacing, scroll bar, transparency"""
    reset()
    default = gsettings('get', 'org.gnome.Terminal.ProfilesList', 'default').strip("'")
    path = f'org.gnome.Terminal.Legacy.Profile:/org/gnome/terminal/legacy/profiles:/:{default}/'

    def put(k, v):
        gsettings('set', path, k, v)
        time.sleep(0.4)

    def pixel(x, y):
        """RGBA of a pixel in the terminal"""
        f = f'{T}/shots/pixel'
        time.sleep(0.5)
        ctl('shot', active(), f + '.png')
        t = terminal()
        subprocess.run([sys.executable, '-c', PIXEL, f + '.png', str(t.x + x), str(t.y + y), str(windows()[0]['w'])],
                       stdout=open(f, 'w'), check=True)
        return tuple(map(int, open(f).read().split()))

    run('clear; cat -v')
    put('backspace-binding', 'ascii-backspace')
    key('ctrl+v')
    key('BackSpace')
    key('Return')
    wait(lambda: re.search(r'^\^H$', text(), re.M), 'Backspace sends Control-H')
    key('ctrl+c')
    run("clear; printf 'caf\\xe9\\n'")
    time.sleep(0.5)
    check('café' not in text(), 'UTF-8')
    put('encoding', 'ISO-8859-1')
    run("clear; printf 'caf\\xe9\\n'", '^café$')
    put('encoding', 'UTF-8')

    size = windows()[0]
    put('cell-height-scale', '1.5')
    wait(lambda: windows()[0]['h'] > size['h'] + 100, 'cell height')
    put('cell-width-scale', '1.5')
    wait(lambda: windows()[0]['w'] > size['w'] + 100, 'cell width')
    put('cell-height-scale', '1')
    put('cell-width-scale', '1')
    check(find(type='GtkScrollbar'), 'scroll bar')
    put('scrollbar-policy', 'never')
    wait(lambda: not find(type='GtkScrollbar'), 'no scroll bar')

    check(pixel(300, 300)[3] == 255, 'opaque')
    put('use-theme-transparency', 'false')
    put('use-transparent-background', 'true')
    put('background-transparency-percent', '40')
    ctl('winshot', active(), f'{T}/shots/transparent.png')
    a = pixel(300, 300)[3]
    check(140 < a < 165, f'alpha {a}')


# Reads a pixel with only what comes with macOS and the app's GTK
PIXEL = """
import struct, sys, zlib
f, x, y, points = sys.argv[1], *map(int, sys.argv[2:])
data = open(f, 'rb').read()
w, h, depth, color = struct.unpack('>IIBB', data[16:26])
assert depth == 8
bpp = {2: 3, 6: 4}[color]
pos, idat = 8, b''
while pos < len(data):
    n, kind = struct.unpack('>I4s', data[pos:pos + 8])
    if kind == b'IDAT':
        idat += data[pos + 8:pos + 8 + n]
    pos += n + 12
raw = zlib.decompress(idat)
scale = w // points
x, y = x * scale, y * scale
prev = bytearray(w * bpp)
for row in range(y + 1):
    start = row * (w * bpp + 1)
    kind, line = raw[start], bytearray(raw[start + 1:start + 1 + w * bpp])
    for i in range(len(line)):
        a = line[i - bpp] if i >= bpp else 0
        b = prev[i]
        c = prev[i - bpp] if i >= bpp else 0
        if kind == 1:
            line[i] = (line[i] + a) & 255
        elif kind == 2:
            line[i] = (line[i] + b) & 255
        elif kind == 3:
            line[i] = (line[i] + (a + b) // 2) & 255
        elif kind == 4:
            p = a + b - c
            pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
            line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
    prev = line
print(*prev[x * bpp:x * bpp + bpp], *([255] if bpp == 3 else []))
"""


@test
def global_options():
    """Tab bar, new terminals in tabs, menu bar in the window, title"""
    reset()
    check(not tabs(), 'no tab bar with one tab')
    set_global('tab-policy', 'always')
    wait(tabs, 'tab bar')
    set_global('tab-position', 'bottom')
    wait(lambda: tabs()[0].y > 300, 'at the bottom')
    set_global('new-terminal-mode', 'tab')
    menu('File', 'New Terminal')
    wait(lambda: ntabs() == 2, 'new terminal in a tab')
    menu('View', 'Show Menubar')
    wait(lambda: find(type='GtkMenuBar') and find(type='GtkAccelLabel', text='Terminal'), 'menu bar in the window')
    ctl('winshot', active(), f'{T}/shots/menubar.png')
    menu('View', 'Show Menubar')
    wait(lambda: not find(type='GtkMenuBar'), 'hidden again')
    run("printf '\\e]0;my title\\a'; sleep 3")
    wait(lambda: windows()[0]['title'] == 'my title', 'title')


@test
def shortcut_settings():
    """Changed shortcuts work right away"""
    reset()
    path = 'org.gnome.Terminal.Legacy.Keybindings:/org/gnome/terminal/legacy/keybindings/'
    gsettings('set', path, 'new-tab', '<Control><Alt>y')
    time.sleep(0.5)
    key('ctrl+shift+t')
    time.sleep(0.5)
    check(ntabs() == 1, 'the old one is gone')
    key('ctrl+alt+y')
    wait(lambda: ntabs() == 2, 'the new one works')


def registered_apps():
    """The apps with our ID that macOS knows"""
    out = subprocess.run(['/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework'
                          '/Support/lsregister', '-dump'], capture_output=True, text=True, errors='replace').stdout
    return re.findall(r'^path: +(/.*/GNOME Terminal\.app) \(', out, re.M)


@test
def spotlight():
    """Spotlight knows the open terminals, and can bring them up"""
    reset()
    if 'Code=4097' in ctl('spotlight', 'title == "*"') and len(registered_apps()) > 1:
        raise Skipped('Spotlight rejects apps with the same ID as another one: ' + ', '.join(registered_apps()) +
                      '. To test the installed one, set GT_TEST_APP')
    run('cd /usr/share')
    key('ctrl+shift+t')
    wait(lambda: ntabs() == 2, 'tab')
    run('cd /private/var; sleep 60')

    def items():
        return [i.split('\t') for i in ctl('spotlight', 'title == "*"').splitlines() if i.startswith('terminals-')]

    wait(lambda: any('sleep' in i[3] and '/private/var' in i[3] for i in items()), 'indexed', 20)
    first = next(i for i in items() if '/usr/share' in i[3])
    check(ctl('choose', first[1]) == 'OK\n', 'choose')
    run('pwd', '^/usr/share$')
    key('ctrl+shift+w')
    wait(lambda: len(items()) == 1, 'removed', 20)


# The look of Ubuntu 24.04, see UI-PARITY.md

def title_buttons():
    buttons = [w for w in widgets() if w.type == 'GtkButton' and w.y < 47 and w.w == 34]
    return dict(zip(('minimize', 'maximize', 'close'), sorted(buttons, key=lambda w: w.x)))


def near(a, b, tolerance=6):
    return all(abs(x - y) <= tolerance for x, y in zip(a, b))


@test
def ubuntu_theme():
    """Theme, icons, font, sizes, corners and shadows"""
    reset()
    for name, value in {'gtk-theme-name': 'Yaru', 'gtk-icon-theme-name': 'Yaru', 'gtk-font-name': 'Ubuntu Sans 11',
                        'gtk-decoration-layout': ':minimize,maximize,close', 'gtk-titlebar-middle-click': 'lower',
                        'gtk-titlebar-double-click': 'toggle-maximize', 'gtk-overlay-scrolling': 'TRUE'}.items():
        got = ctl('setting', name).strip()
        check(got == value, f'{name}: {got}')
    header = find(type='TerminalHeaderbar')
    check(header.h == 47, f'header bar: {header.h}')
    w = terms()[0]
    check([(b.w, b.h, b.x - w['w']) for b in title_buttons().values()] ==
          [(34, 30, -120), (34, 30, -80), (34, 30, -40)], 'title buttons')

    key('ctrl+shift+t')
    time.sleep(1)
    labels = [w for w in widgets() if w.type == 'TerminalTabLabel']
    check(len(labels) == 2 and labels[0].h == 34 and labels[0].w == labels[1].w, 'tabs have the same size')
    f = f'{T}/shots/tabs.png'
    ctl('shot', active(), f)
    p = Picture(f)
    scale = p.w // terms()[0]['w']
    row = [p[x * scale, 86 * scale][:3] for x in range(terms()[0]['w'])]
    orange = [x for x, c in enumerate(row) if near(c, (0xe9, 0x54, 0x20))]
    check(orange and labels[1].x - 12 <= orange[0] <= labels[1].x and
          orange[-1] - orange[0] + 1 == len(orange), f'line below the active tab: {orange[:1]} {orange[-1:]}')
    column = [near(p[orange[0] * scale, y][:3], (0xe9, 0x54, 0x20)) for y in range(80 * scale, 90 * scale)]
    check(column.count(True) == 3 * scale, f'its height: {column.count(True) / scale}')
    # Tabs are not rounded there
    check(near(p[orange[0] * scale, 50 * scale], p[(orange[0] + 5) * scale, 50 * scale]), 'tab background')

    size, h = terms()[0]['w'], terms()[0]['h']
    check(p[0, 0][3] == 0 and p[p.w - 1, 0][3] == 0, 'rounded at the top')
    check(all(p[x, y][3] == 255 for x in (0, size * scale - 1) for y in (h * scale - 1,)), 'square at the bottom')
    edge = next(x for x in range(p.w) if p[x, 0][3] > 128) / scale
    check(8 <= edge <= 12, f'corner radius: {edge}')

    params = dict(line.split('=') for line in ctl('shadow', active()).splitlines())
    check(params['DensityActive'] == '0.58' and params['DensityInactive'] == '0.255', f'shadow: {params}')

    # As if an application had tiled it
    ctl('frame', active(), 0, 0, 0.5, 1)
    wait(lambda: 'DensityActive=0\n' in ctl('shadow', active()), 'no shadow when tiled')
    time.sleep(0.5)
    ctl('shot', active(), f)
    check(Picture(f)[0, 0][3] == 255, 'square when tiled')
    ctl('frame', active(), 100, 100, 700, 500)
    wait(lambda: 'DensityActive=0.58\n' in ctl('shadow', active()), 'shadow after tiling')


def area_like_rectangle(screen, first, s):
    """The same as in Rectangle's ScreenDetection.swift"""
    x, y, w, h = screen[1]
    if s.get('screenEdgeGapsOnMainScreenOnly') and not first:
        return x, y, w, h
    left, right = s.get('screenEdgeGapLeft', 0), s.get('screenEdgeGapRight', 0)
    top, bottom = s.get('screenEdgeGapTop', 0), s.get('screenEdgeGapBottom', 0)
    if screen[3] and s.get('screenEdgeGapTopNotch', -1) >= 0:
        top = s['screenEdgeGapTopNotch']
    return x + left, y + bottom, w - left - right, h - top - bottom


@test
def work_area():
    """Maximized windows leave the space that Rectangle keeps free"""
    reset()
    n = active()
    check([s[2] for s in screens()] == [s[1] for s in screens()], 'the whole area without settings')
    for s in (dict(screenEdgeGapBottom=40),
              dict(screenEdgeGapBottom=40, screenEdgeGapTop=10, screenEdgeGapLeft=20, screenEdgeGapRight=30),
              dict(screenEdgeGapTop=10, screenEdgeGapTopNotch=0),
              dict(screenEdgeGapTop=10, screenEdgeGapTopNotch=5.5, screenEdgeGapBottom=40),
              dict(screenEdgeGapBottom=40, screenEdgeGapsOnMainScreenOnly=True)):
        set_rectangle(**s)
        for i, screen in enumerate(screens()):
            check(screen[2] == area_like_rectangle(screen, i == 0, s), f'{s}: {screen}')
    set_rectangle(screenEdgeGapBottom=5000)
    check([s[2] for s in screens()] == [s[1] for s in screens()], 'nonsense is ignored')

    set_rectangle(screenEdgeGapBottom=40)

    def zoomed(value, area, old, what):
        wait(lambda: terms()[0]['zoomed'] == value and frame(n) == (area if value else old),
             f'{what}: {terms()[0]}, not {area if value else old}', 3)
        time.sleep(0.6)

    for full, _, area, _ in screens():
        old = (area[0] + 100, area[1] + 100, 814, 577)
        ctl('arrange', n, *old)
        time.sleep(0.7)

        # Maximized by us
        header = next(w for w in widgets(n) if w.type == 'TerminalHeaderbar')
        for name, toggle in (('double click', lambda: header.click(clicks=2)),
                             ('button', lambda: title_buttons()['maximize'].click()),
                             ('menu', lambda: menu('Window', 'Maximize'))):
            for value in True, False:
                toggle()
                zoomed(value, area, old, name)

        # By another app, and restored by us
        ctl('arrange', n, *area)
        zoomed(True, area, old, 'arranged')
        menu('Window', 'Maximize')
        zoomed(False, area, old, 'restored after another app')

        # The other way around
        menu('Window', 'Maximize')
        zoomed(True, area, old, 'maximize')
        ctl('arrange', n, *old)
        zoomed(False, area, old, 'restored by another app')

        # Halves, above the gap
        half = (area[0], area[1], area[2] / 2, area[3])
        ctl('arrange', n, *half)
        wait(lambda: 'DensityActive=0\n' in ctl('shadow', n) and frame(n) == half, 'tiled')
        check(not terms()[0]['zoomed'], 'a half is not maximized')
        time.sleep(0.6)
        ctl('arrange', n, *old)
        time.sleep(0.6)

    # A new gap applies to the next time, and a maximized window can go to another display
    set_rectangle(screenEdgeGapBottom=70)
    menu('Window', 'Maximize')
    wait(lambda: terms()[0]['zoomed'], 'maximize')
    for screen in reversed(screens()):
        ctl('arrange', n, *screen[2])
        wait(lambda: terms()[0]['zoomed'] and frame(n) == screen[2], 'maximized on another display', 3)
        time.sleep(0.6)

    gt('--maximize')
    areas = [s[2] for s in screens()]
    wait(lambda: len([w for w in terms() if w['zoomed'] and frame(w['n']) in areas]) == 2, '--maximize')


@test
def window_animations():
    """Open, close, maximize and minimize"""
    reset()
    time.sleep(0.6)
    first = active()

    frames = film('open', 900, lambda: key('ctrl+shift+n'))
    n = active()
    check(n != first, 'new window')
    sizes = [f[3] for f in frames[n]]
    size = terms()[0]['w']
    check(sizes[0] < size / 3 and sizes[-1] == size and len(sizes) > 4, f'open: {sizes}')
    check(frames[n][0][5] < 0.2 and frames[n][-1][5] == 1, 'fades in')
    check(len({(w['x'], w['y']) for w in terms()}) == 2, 'windows are not at the same place')

    for name in 'maximize', 'restore':
        before = [w['w'] for w in terms() if w['n'] == n][0]
        frames = film(name, 1400, title_buttons()['maximize'].click)
        after = [w['w'] for w in terms() if w['n'] == n][0]
        sizes = [f[3] for f in frames[n]]
        check(before != after and sizes[0] == before and sizes[-1] == after and len(sizes) > 4,
              f'{name}: {before} {after} {sizes}')
        check(len(frames) == 3, f'{name}: old contents')

    frames = film('minimize', 1600, title_buttons()['minimize'].click)
    check(all(f[5] == 0 for f in frames[n][1:]), 'no animation of the Dock')
    picture = next(frames[i] for i in frames if i not in (first, n))
    check(picture[-1][3] < 60 and picture[-1][5] < 0.05, f'minimize: {picture[-1]}')
    wait(lambda: any(w['mini'] for w in windows()), 'minimized')
    frames = film('unminimize', 1200, lambda: ctl('unminimize'))
    check(frames[n][-1][3:] == (size, terms()[0]['h'], 1), f'shown again: {frames[n][-1]}')

    frames = film('close', 1000, title_buttons()['close'].click)
    picture = next(frames[i] for i in frames if i not in (first, n))
    check(abs(picture[-1][3] / size - 0.8) < 0.03 and picture[-1][5] < 0.1, f'close: {picture[-1]}')
    check(active() == first, 'focus')
    frames = film('after', 100, lambda: None)
    check(list(frames) == [first], 'nothing is left')


@test
def window_menu():
    """Right click on the header bar"""
    reset()

    def show():
        ctl('mouse', active(), 'move', 1, 250, 23)
        time.sleep(0.2)
        for what in 'down', 'up':
            ctl('mouse', active(), what, 3, 250, 23, '-', 1)
        popup = wait(menus, 'window menu')[0]
        time.sleep(0.5)
        return [w for w in widgets(popup['n']) if w.type == 'GtkAccelLabel']

    items = [w.text for w in show()]
    check([i for i in items if 'Monitor' not in i] ==
          ['Take Screenshot', 'Hide', 'Maximize', 'Move', 'Resize', 'Always on Top',
           'Always on Visible Workspace', 'Close'], f'items: {items}')
    pick('Always on Top')
    time.sleep(0.5)
    show()
    ctl('winshot', menus()[0]['n'], f'{T}/shots/window-menu.png')
    check(any(w.type == 'GtkImage' for w in widgets(menus()[0]['n'])), 'check mark')
    pick('Maximize')
    wait(lambda: terms()[0]['zoomed'], 'maximized')
    time.sleep(0.5)
    show()
    pick('Restore')
    wait(lambda: not terms()[0]['zoomed'], 'restored')
    time.sleep(0.5)

    # With the arrow keys
    for item, change in ('Move', ('x', 10)), ('Resize', ('w', 10)):
        before = terms()[0]
        show()
        pick(item)
        time.sleep(0.4)
        key('Right')
        key('Return')
        name, step = change
        wait(lambda: 0 < terms()[0][name] - before[name] <= step, f'{item}: {before} {terms()[0]}', 3)
        run('echo $((40+2))', '^42$')

    show()
    pick('Hide')
    wait(lambda: any(w['mini'] for w in windows()), 'minimized')
    ctl('unminimize')
    wait(lambda: not any(w['mini'] for w in windows()), 'shown')
    time.sleep(0.6)
    show()
    pick('Close')
    wait(lambda: not running() or not terms(), 'closed')


@test
def dialogs():
    """Header bars, attached dialogs and dimmed windows"""
    reset()
    n = active()
    f = f'{T}/shots/dimmed.png'
    ctl('winshot', n, f)
    p = Picture(f)
    x, y = p.w // 2, p.h // 2
    normal = p[x, y][:3]
    run('sleep 100')
    time.sleep(0.8)
    title_buttons()['close'].click()
    dialog = wait(lambda: [w for w in windows() if w['type'] == 'GtkMessageDialog'], 'dialog')[0]
    time.sleep(0.8)
    parent = terms()[0]
    check(abs(dialog['x'] + dialog['w'] / 2 - parent['x'] - parent['w'] / 2) <= 2 and
          abs(dialog['y'] + dialog['h'] / 2 - parent['y'] - parent['h'] / 2) <= 2, f'centered: {dialog} {parent}')
    ctl('winshot', n, f)
    dark = Picture(f)[x, y][:3]
    check(near(dark, [c * 0.7 for c in normal], 3), f'dimmed: {normal} {dark}')
    ctl('winshot', dialog['n'], f'{T}/shots/dialog.png')
    ctl('key', dialog['n'], '-', KEYS['Escape'])
    wait(lambda: len(windows()) == 1, 'dialog closed')
    time.sleep(0.8)
    ctl('winshot', n, f)
    check(near(Picture(f)[x, y][:3], normal, 1), 'normal again')

    key('ctrl+shift+f')
    popover = wait(lambda: [w for w in windows() if w['type'] == 'TerminalSearchPopover'], 'find')[0]
    header = find(popover['n'], type='GtkHeaderBar')
    check(header and header.h > 30, 'header bar')
    ctl('winshot', popover['n'], f'{T}/shots/find.png')


# Not run by default, as it switches the space on the screen
def fullscreen():
    """Full screen with F11"""
    reset()
    key('F11')
    wait(lambda: windows()[0]['fullscreen'], 'full screen')
    time.sleep(1.5)
    run('echo size $(tput cols)', r'^size \d\d\d$')
    key('F11')
    wait(lambda: not windows()[0]['fullscreen'], 'back')
    time.sleep(1.5)
    gt('--full-screen')
    wait(lambda: any(w['fullscreen'] for w in windows()), '--full-screen')
    time.sleep(1.5)


if 'fullscreen' in sys.argv:
    test(fullscreen)


if __name__ == '__main__':
    sys.exit(main())
