#!/usr/bin/env python3
"""Runs the demo's live test on a phone: idle, then the sample sentence; pulls stats.json and takes screenshots during speech.

  tools/live.py --serial <adb serial> [--out parity-out/live] [--idle 10] [--volume 0] [--shots 8] [--tight] [--stream]

Only the demo app (ai.stork.livedemo) is started and stopped. adb is taken from $ADB, $ANDROID_HOME/platform-tools, or PATH.
"""
import argparse, os, shutil, subprocess, sys, time

ap = argparse.ArgumentParser()
ap.add_argument('--serial', required=True); ap.add_argument('--out', default='parity-out/live'); ap.add_argument('--idle', type=int, default=10)
ap.add_argument('--volume', type=float, default=1.0); ap.add_argument('--shots', type=int, default=8); ap.add_argument('--tight', action='store_true'); ap.add_argument('--stream', action='store_true')
a = ap.parse_args()
adb = os.environ.get('ADB') or (os.path.join(os.environ['ANDROID_HOME'], 'platform-tools', 'adb') if os.environ.get('ANDROID_HOME') else shutil.which('adb'))
PKG = 'ai.stork.livedemo'; FILES = f'/storage/emulated/0/Android/data/{PKG}/files'

def sh(*args, binary=False):
    r = subprocess.run([adb, '-s', a.serial, *args], capture_output=True)
    return r.stdout if binary else r.stdout.decode(errors='replace')

def log(): return sh('logcat', '-d', '-s', 'StorkLiveDemo:V', 'AndroidRuntime:E')
def shot(name):
    png = sh('exec-out', 'screencap', '-p', binary=True)
    with open(os.path.join(a.out, name), 'wb') as f: f.write(png)
    print('screenshot', name, len(png), 'bytes')

os.makedirs(a.out, exist_ok=True)
sh('logcat', '-c')
sh('shell', 'am', 'start', '-S', '-n', f'{PKG}/.MainActivity', '--es', 'test', 'live', '--ef', 'volume', str(a.volume), '--ei', 'idle', str(a.idle), '--ez', 'tight', 'true' if a.tight else 'false', '--ez', 'stream', 'true' if a.stream else 'false')
t0 = time.time(); idle_shot = False; speaking = None; shots = 0
while time.time() - t0 < a.idle + 60:
    l = log()
    if 'FATAL' in l or 'failed' in l: print(l); sys.exit(1)
    if not idle_shot and 'live test: idling' in l: time.sleep(min(3, a.idle / 2)); shot('idle.png'); idle_shot = True
    if speaking is None and 'live test: speaking' in l: speaking = time.time()
    if speaking is not None and shots < a.shots: shots += 1; shot(f'speaking-{shots}.png'); continue      # one after another, as fast as the phone hands them over
    if 'live test done' in l: break
    time.sleep(0.2)
else:
    print(log()); print('timed out'); sys.exit(1)
stats = sh('shell', 'cat', f'{FILES}/stats.json')
with open(os.path.join(a.out, 'stats.json'), 'w') as f: f.write(stats)
with open(os.path.join(a.out, 'lip-log.json'), 'w') as f: f.write(sh('shell', 'cat', f'{FILES}/lip-log.json'))
time.sleep(1.5); shot('after.png')
sh('shell', 'am', 'force-stop', PKG)          # our own demo app only
print(stats)
