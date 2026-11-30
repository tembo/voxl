"""Linux integration test: dbus-run-session -- python3 tests/file_drop.py [voxl-binary].
Requires Xvfb, Ghostty, Chromium, chromedriver and Selenium.
"""
import argparse
import http.client
import json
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
           '--files-root', tmp, '--upload-dir', 'Downloads', '--file-transfers', 'upload', '--max-upload-mb', '1'])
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
    def api(path, body, method='POST', batch=None):
        headers = {'X-Voxl-Upload': '1', 'Content-Type': 'application/json'}
        if batch:
            headers['X-Voxl-Drop-Batch'] = batch
        if isinstance(body, dict):
            body = json.dumps(body).encode()
        request = urllib.request.Request(url + '/files/' + path, body, headers=headers, method=method)
        try:
            with urllib.request.urlopen(request, timeout=5) as response:
                return response.status, json.load(response)
        except urllib.error.HTTPError as error:
            return error.code, None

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
        browser.execute_script("document.getElementById('files-close').click()")
        wait_for(lambda: not browser.find_elements(By.CSS_SELECTOR, '#files.open'))
        good = source / 'small.txt'
        bad = source / 'too-large.txt'
        good.write_bytes(b'small')
        bad.write_bytes(b'x' * (1024 * 1024 + 1))
        drag['data']['files'] = [str(good), str(bad)]
        for phase in ['dragEnter', 'dragOver', 'drop']:
            browser.execute_cdp_cmd('Input.dispatchDragEvent', dict(type=phase, **drag))
        toast = browser.find_element(By.ID, 'drop-toast')
        wait_for(lambda: '1 failed to upload' in toast.text)
        assert 'Dropped into app: 1' in toast.text and '1 saved' in toast.text, toast.text
        assert (uploads / good.name).read_bytes() == good.read_bytes()
        assert not (uploads / bad.name).exists()
        assert not browser.find_elements(By.CSS_SELECTOR, '#files.open')
        wait_for(lambda: str(uploads / good.name) in capture.read_text())
        data = capture.read_text()

        # Even in upload-only mode, supplying a host path must not substitute for a receipt.
        point = {'x': 400, 'y': 300}
        status, body = api('drop/start', point)
        assert status == 200 and body['batch']
        batch = body['batch']
        existing = uploads / 'unrelated-host-file.txt'
        existing.write_bytes(b'not from a drop')
        status, fresh = api('upload?name=fresh.txt', b'fresh upload', 'PUT', batch)
        assert status == 200 and fresh['dropReceipt']
        assert api('drop', {'batch': batch, 'receipts': [fresh['dropReceipt'], 'Downloads/' + existing.name]})[0] == 400
        assert api('drop', {'batch': batch, 'receipts': [fresh['dropReceipt']]})[0] == 400, 'batch is one-shot'
        assert capture.read_text() == data

        # Pause an actual HTTP upload mid-body, then cover the intended receiver.
        status, body = api('drop/start', point)
        assert status == 200 and body['batch']
        batch = body['batch']
        connection = http.client.HTTPConnection('127.0.0.1', port, timeout=5)
        stack.callback(connection.close)
        connection.putrequest('PUT', '/files/upload?name=slow.txt')
        connection.putheader('X-Voxl-Upload', '1')
        connection.putheader('X-Voxl-Drop-Batch', batch)
        connection.putheader('Content-Length', '4')
        connection.endheaders(b'sl')
        wait_for(lambda: any(uploads.glob('.slow.txt.*.part')))
        cover = root / 'cover-pty'
        start(['ghostty', '--gtk-single-instance=false', '-e', sys.executable, '-c', reader, str(cover)])
        wait_for(cover.exists)
        # A new preflight at these coordinates confirms the overlay is an XDnD receiver.
        assert api('drop/start', point)[1]['batch']
        connection.send(b'ow')
        response = connection.getresponse()
        assert response.status == 200
        receipt = json.load(response)['dropReceipt']
        assert (uploads / 'slow.txt').read_bytes() == b'slow'
        assert api('drop', {'batch': batch, 'receipts': [receipt]}) == (200, {'dropped': False})
        assert capture.read_text() == data and not cover.read_bytes()
    except Exception:
        print(drag, browser.execute_script("return [document.querySelector('#drop-toast').textContent, [...performance.getEntriesByType('resource')].map(r => [r.name, r.responseStatus]) ]"), file=sys.stderr)
        print((root / 'log').read_text(), file=sys.stderr)
        raise
    print('PASS: Ghostty delivery, drawer upload, partial failure, upload receipts, and stale target rejection')
