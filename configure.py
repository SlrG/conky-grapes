#!/usr/bin/env python3
"""Set position and size of conky-grapes.

Asks for the top left corner and the scale and writes them into the
placement block at the top of grapes.conkyrc (pos_x, pos_y, scale). That
block stays the only place these values live: editing it by hand works
just as well. A conky running with this file is stopped before the file is
written and started again afterwards, with the same command line and
environment (conky can crash when it reloads a changed file by itself).

Without arguments every value is asked for, with the current one as the
default. With --x, --y and --scale nothing is asked.

This program is free software under the GNU GPL v3 or later, see gpl-3.0.txt.
"""

import argparse
import os
import re
import signal
import subprocess
import sys
import time
from pathlib import Path

CONKYRC = Path(__file__).resolve().parent / 'grapes.conkyrc'
KEYS = ('pos_x', 'pos_y', 'scale')
SCALE_RANGE = (20, 1000)


def read_settings(text):
    """Current pos_x, pos_y, scale and the design canvas size from grapes.conkyrc."""
    values = {}
    for key in KEYS:
        m = re.search(r'^local {} = (\d+)'.format(key), text, re.M)
        if not m:
            sys.exit('grapes.conkyrc: line "local {} = ..." not found'.format(key))
        values[key] = int(m.group(1))
    base = []
    for name in ('width', 'height'):
        m = re.search(r'^local {} = math\.ceil\((\d+) \* scale / 100\)'.format(name), text, re.M)
        base.append(int(m.group(1)) if m else None)
    if None in base:
        sys.exit('grapes.conkyrc: window size lines (local width/height = ...) not found')
    return values, tuple(base)


def write_settings(text, values):
    for key in KEYS:
        def repl(m, value=str(values[key])):
            # keep the comment after the number in its column
            pad = max(len(m.group(2)) + len(m.group(3)) - len(value), 1 if m.group(3) else 0)
            return m.group(1) + value + ' ' * pad
        text = re.sub(r'^(local {} = )(\d+)( *)'.format(key), repl, text, count=1, flags=re.M)
    return text


def monitors():
    """Connected monitors as (name, width, height, x, y), [] without xrandr."""
    try:
        out = subprocess.run(['xrandr', '--listmonitors'], capture_output=True,
                             text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return []
    found = []
    for m in re.finditer(r'(\d+)/\d+x(\d+)/\d+\+(\d+)\+(\d+)\s+(\S+)\s*$', out, re.M):
        w, h, x, y = (int(v) for v in m.groups()[:4])
        found.append((m.group(5), w, h, x, y))
    return found


def xft_dpi():
    try:
        out = subprocess.run(['xrdb', '-query'], capture_output=True, text=True, timeout=5).stdout
    except (OSError, subprocess.SubprocessError):
        return None
    m = re.search(r'^Xft\.dpi:\s*([\d.]+)', out, re.M)
    return float(m.group(1)) if m else None


def running_conkys(conkyrc):
    """Conky processes using conkyrc: list of (pid, exe, argv, cwd, env)."""
    want = conkyrc.resolve()
    found = []
    for d in Path('/proc').iterdir():
        if not d.name.isdigit():
            continue
        try:
            if (d / 'comm').read_text().strip() != 'conky':
                continue
            argv = [a.decode() for a in (d / 'cmdline').read_bytes().split(b'\0') if a]
            cwd = os.readlink(str(d / 'cwd'))
            exe = os.readlink(str(d / 'exe'))
            env = dict(e.decode().split('=', 1) for e in (d / 'environ').read_bytes().split(b'\0')
                       if b'=' in e)
        except OSError:
            continue  # gone meanwhile or not ours
        config = None
        for i, a in enumerate(argv):
            if a in ('-c', '--config') and i + 1 < len(argv):
                config = argv[i + 1]
            elif a.startswith('--config='):
                config = a.split('=', 1)[1]
            elif a.startswith('-c') and len(a) > 2:
                config = a[2:]
        if config is None:
            continue
        path = Path(os.path.expanduser(config))
        if not path.is_absolute():
            path = Path(cwd) / path
        if path.resolve() == want:
            found.append((int(d.name), exe, argv, cwd, env))
    return found


def stop(procs):
    for pid, *_ in procs:
        try:
            os.kill(pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
    deadline = time.time() + 5
    for pid, *_ in procs:
        while Path('/proc/{}'.format(pid)).exists() and time.time() < deadline:
            time.sleep(0.1)
        if Path('/proc/{}'.format(pid)).exists():
            os.kill(pid, signal.SIGKILL)


def start(procs):
    for _, exe, argv, cwd, env in procs:
        subprocess.Popen(argv, executable=exe, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                         start_new_session=True)


def ask_int(prompt, default, low=None, high=None):
    while True:
        answer = input('{} [{}]: '.format(prompt, default)).strip()
        if not answer:
            return default
        try:
            value = int(answer)
        except ValueError:
            print('  please enter a whole number')
            continue
        if (low is not None and value < low) or (high is not None and value > high):
            print('  please enter a value from {} to {}'.format(low, high))
            continue
        return value


def size(base, scale):
    # same rounding as grapes.conkyrc: math.ceil(base * scale / 100)
    return tuple(-(-b * scale // 100) for b in base)


def main():
    parser = argparse.ArgumentParser(description=__doc__.split('\n\n')[0])
    parser.add_argument('-x', '--x', type=int, help='left edge in pixels')
    parser.add_argument('-y', '--y', type=int, help='top edge in pixels')
    parser.add_argument('-s', '--scale', type=int,
                        help='size in percent, 100 = design size')
    parser.add_argument('-m', '--monitor', type=int,
                        help='number of the monitor x and y refer to (see xrandr --listmonitors); '
                             'without it they are screen coordinates')
    parser.add_argument('-f', '--file', type=Path, default=CONKYRC,
                        help='conky configuration to change (default: %(default)s)')
    parser.add_argument('-n', '--dry-run', action='store_true',
                        help='only show the new values, change nothing')
    parser.add_argument('--no-restart', action='store_true',
                        help='do not stop and restart a running conky')
    args = parser.parse_args()

    text = args.file.read_text()
    current, base = read_settings(text)
    interactive = None in (args.x, args.y, args.scale)
    mons = monitors()

    # monitor the corner refers to; the stored values are screen coordinates
    mon = None
    if args.monitor is not None:
        if not 0 <= args.monitor < len(mons):
            sys.exit('monitor {} not found ({} found)'.format(args.monitor, len(mons)))
        mon = mons[args.monitor]
    elif interactive and len(mons) > 1:
        print('Monitors:')
        default = 0
        for i, (name, w, h, x, y) in enumerate(mons):
            print('  {}: {} {}x{} at {},{}'.format(i, name, w, h, x, y))
            if x <= current['pos_x'] < x + w and y <= current['pos_y'] < y + h:
                default = i
        mon = mons[ask_int('Monitor', default, 0, len(mons) - 1)]
    elif len(mons) == 1:
        mon = mons[0]
    ox, oy = (mon[3], mon[4]) if mon else (0, 0)

    if interactive:
        where = 'on {}'.format(mon[0]) if mon else 'on the screen'
        print('Top left corner of conky-grapes, in pixels {}:'.format(where))
        x = args.x if args.x is not None else ask_int('  x', max(current['pos_x'] - ox, 0), 0)
        y = args.y if args.y is not None else ask_int('  y', max(current['pos_y'] - oy, 0), 0)
        if args.scale is None:
            w100, h100 = base
            print('Scale in percent: 100 = {} x {} px.'.format(w100, h100), end='')
            dpi = xft_dpi()
            if dpi and dpi != 96:
                print(' Xft.dpi is {:g}, {:g} times the usual 96.'.format(dpi, dpi / 96), end='')
            print()
            scale = ask_int('  scale', current['scale'], *SCALE_RANGE)
        else:
            scale = args.scale
    else:
        x, y, scale = args.x, args.y, args.scale
    if not SCALE_RANGE[0] <= scale <= SCALE_RANGE[1]:
        sys.exit('scale must be from {} to {}'.format(*SCALE_RANGE))
    if x < 0 or y < 0:
        sys.exit('x and y must not be negative')

    new = {'pos_x': ox + x, 'pos_y': oy + y, 'scale': scale}
    w, h = size(base, scale)
    print('\nconky-grapes: {} x {} px, top left corner at {},{} (screen coordinates)'
          .format(w, h, new['pos_x'], new['pos_y']))
    if mon:
        name, mw, mh = mon[:3]
        if x + w > mw or y + h > mh:
            print('Warning: it does not fit on {} ({}x{}): {} px too wide, {} px too high.'
                  .format(name, mw, mh, max(x + w - mw, 0), max(y + h - mh, 0)))

    if new == current:
        print('No change.')
        return
    if args.dry_run:
        print('Dry run, {} not changed.'.format(args.file))
        return
    procs = [] if args.no_restart else running_conkys(args.file)
    stop(procs)
    args.file.write_text(write_settings(text, new))
    print('Written to {}.'.format(args.file))
    if procs:
        start(procs)
        print('Conky restarted.')
    elif args.no_restart:
        print('Restart conky to apply it.')
    else:
        print('No conky is running with this file. Start it with:\n  conky -c {}'.format(args.file))


if __name__ == '__main__':
    try:
        main()
    except (KeyboardInterrupt, EOFError):
        print('\nCancelled, nothing changed.')
        sys.exit(1)
