"""Linux integration test: dbus-run-session -- python3 tests/file_drop.py [voxl-binary].
Requires Xvfb, Ghostty, Chromium, chromedriver and Selenium.
"""
import argparse
import os
from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import time
import urllib.request
from contextlib import ExitStack


def wait_for(probe, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := probe():
            return result
        time.sleep(0.05)
    raise AssertionError('timed out waiting for ' + probe.__name__)


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('binary', nargs='?', default='./target/debug/voxl')
args = parser.parse_args()

with tempfile.TemporaryDirectory(prefix='voxl-ghostty-') as tmp, ExitStack() as stack:
    root = Path(tmp)
    uploads = root / 'Downloads'
    uploads.mkdir()
    paths = [uploads / "Jane's $shot (1).png", uploads / 'second.txt']
    source = root / 'client'
    source.mkdir(exist_ok=True)
    payloads = [b'test', bytes(range(256))]
    for path, data in zip(paths, payloads):
        (source / path.name).write_bytes(data)
    capture = root / 'pty'
    env = {**os.environ, 'GDK_BACKEND': 'x11', 'RUST_LOG': 'voxl=debug', 'XDG_CONFIG_HOME': str(root / 'config'),
           'XDG_CACHE_HOME': str(root / 'cache'), 'XDG_STATE_HOME': str(root / 'state')}
    log = stack.enter_context((root / 'log').open('w'))

    def start(cmd, stdout=None):
        proc = subprocess.Popen(cmd, env=env, stdout=stdout or log, stderr=log)
        stack.callback(proc.wait)
        stack.callback(proc.kill)
        return proc

    xvfb = start(['Xvfb', '-displayfd', '1', '-screen', '0', '1000x800x24', '-nolisten', 'tcp'], subprocess.PIPE)
    env['DISPLAY'] = ':' + xvfb.stdout.readline().decode().strip()
    # No shell interprets the drop: record the actual bytes delivered to the PTY.
    reader = 'import os,sys,tty; tty.setraw(0); f=open(sys.argv[1],"wb",buffering=0)\nwhile True: f.write(os.read(0,4096))'
    start(['ghostty', '--gtk-single-instance=false', '-e', sys.executable, '-c', reader, str(capture)])
    wait_for(capture.exists)
    with socket.socket() as sock:
        sock.bind(('127.0.0.1', 0))
        port = sock.getsockname()[1]
    start([args.binary, '--addr', '127.0.0.1', '--port', str(port),
           '--enable-basic-auth', 'false', '--enable-resize', 'false', '--audio-enabled', 'false', '--framerate', '1',
           '--files-root', tmp, '--upload-dir', 'Downloads'])
    url = f'http://127.0.0.1:{port}'

    def healthy():
        try:
            with urllib.request.urlopen(url + '/healthz', timeout=1) as res:
                return res.status == 200
        except OSError:
            return False

    wait_for(healthy)
    from selenium import webdriver
    from selenium.webdriver.chrome.service import Service
    from selenium.webdriver.common.by import By

    opts = webdriver.ChromeOptions()
    opts.binary_location = shutil.which('chromium')
    opts.add_argument('--headless=new')
    opts.add_argument('--window-size=1000,800')
    browser = webdriver.Chrome(service=Service(shutil.which('chromedriver'), env=env), options=opts)
    stack.callback(browser.quit)
    browser.get(url)
    wait_for(lambda: browser.find_elements(By.CSS_SELECTOR, '#tools.files'))
    rect = browser.find_element(By.ID, 'surface').rect
    drag = dict(x=rect['x'] + rect['width'] * .4, y=rect['y'] + rect['height'] * .375,
                data=dict(items=[], files=[str(source / p.name) for p in paths], dragOperationsMask=1))
    try:
        for phase in ['dragEnter', 'dragOver', 'drop']:
            browser.execute_cdp_cmd('Input.dispatchDragEvent', dict(type=phase, **drag))
        wait_for(lambda: all(p.exists() for p in paths))
        for path, data in zip(paths, payloads):
            assert path.read_bytes() == data, path
        wait_for(lambda: 'Dropped into app' in browser.find_element(By.ID, 'drop-toast').text)
        wait_for(lambda: str(paths[-1]).encode() in capture.read_bytes())
        data = capture.read_text()
        assert '\n' not in data and '\r' not in data, repr(data)
        assert shlex.split(data) == list(map(str, paths)), repr(data)
        assert not browser.find_elements(By.CSS_SELECTOR, '#files.open')

        # The same drop point must do an ordinary upload while the drawer is open.
        browser.execute_script("document.getElementById('files-btn').click()")
        wait_for(lambda: browser.find_elements(By.CSS_SELECTOR, '#files.open'))
        drawer_file = source / 'drawer-only.txt'
        drawer_file.write_bytes(b'drawer upload')
        drag['data']['files'] = [str(drawer_file)]
        for phase in ['dragEnter', 'dragOver', 'drop']:
            browser.execute_cdp_cmd('Input.dispatchDragEvent', dict(type=phase, **drag))
        wait_for(lambda: (uploads / drawer_file.name).exists())
        assert (uploads / drawer_file.name).read_bytes() == drawer_file.read_bytes()
        assert capture.read_text() == data
        assert browser.execute_script("return performance.getEntriesByType('resource').filter(r => new URL(r.name).pathname === '/files/drop').length") == 1
    except Exception:
        print(drag, browser.execute_script("return [document.querySelector('#drop-toast').textContent, [...performance.getEntriesByType('resource')].map(r => [r.name, r.responseStatus]) ]"), file=sys.stderr)
        print((root / 'log').read_text(), file=sys.stderr)
        raise
    print('PASS: Chromium uploaded both files and dropped their quoted paths into Ghostty without Enter')
