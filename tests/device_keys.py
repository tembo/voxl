"""Linux end-to-end test of paired devices: python3 tests/device_keys.py [voxl-binary].

Runs real voxls on Xvfb, over TLS and plain HTTP, in network namespaces of its own (it needs
unprivileged user namespaces), so that "another machine" is one with another address.
Requires Xvfb, iproute2, util-linux and Python's websockets. voxl itself can't make a device
key yet, so an ignored unit test does: with cargo, or pass that binary with --tests.
"""
import argparse
import asyncio
import base64
import http.client
import json
import logging
import os
from pathlib import Path
import socket
import ssl
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack

from websockets.exceptions import ConnectionClosed, InvalidStatus
from websockets.asyncio.client import connect

if 'VOXL_TEST_NETNS' not in os.environ:
    os.environ['VOXL_TEST_NETNS'] = '1'
    os.execvp('unshare', ['unshare', '--user', '--map-root-user', '--net', sys.executable, *sys.orig_argv[1:]])

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('binary', nargs='?', default='./target/release/voxl')
parser.add_argument('--tests', help="voxl's unit test binary")
args = parser.parse_args()

PASSWORD = 'synthetic-e2e-password'
TLS = ssl.create_default_context()
TLS.check_hostname = False
TLS.verify_mode = ssl.CERT_NONE


def wait_for(probe, what, timeout=10):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := probe():
            return result
        time.sleep(0.02)
    raise AssertionError('timed out waiting for ' + what)


def bearer(secret):
    return {'Authorization': f'Bearer {secret}'}


def http_to(port, tls=True, timeout=10):
    if tls:
        return http.client.HTTPSConnection('127.0.0.1', port, context=TLS, timeout=timeout)
    return http.client.HTTPConnection('127.0.0.1', port, timeout=timeout)


def status(port, path='/stats', headers={}, tls=True, method='GET'):
    conn = http_to(port, tls)
    conn.request(method, path, headers=headers)
    return conn.getresponse().status


# Downloads are cut off mid-read here, which asyncio warns about.
logging.getLogger('asyncio').setLevel(logging.ERROR)
LOOP = asyncio.new_event_loop()
threading.Thread(target=LOOP.run_forever, daemon=True).start()


class Viewer:
    """A viewer that keeps asking for frames, in the background, until its socket closes."""

    def __init__(self, port, headers={}, query=''):
        self.frames, self.gap, self.last, self.closed = 0, 0, time.monotonic(), None
        self.task = asyncio.run_coroutine_threadsafe(
            self.run(f'wss://127.0.0.1:{port}/ws{query}', headers), LOOP)
        wait_for(lambda: self.frames or self.task.done(), 'video')
        if self.task.done():
            self.task.result()

    async def run(self, url, headers):
        async with connect(url, ssl=TLS, additional_headers=headers, max_size=None, compression=None,
                           proxy=None) as ws:
            try:
                await ws.send('v,1')
                while True:
                    m = await ws.recv()
                    if isinstance(m, bytes) and m[0] == 1:
                        now = time.monotonic()
                        self.gap, self.last = max(self.gap, now - self.last), now
                        self.frames += 1
                        await ws.send(f"a,{int.from_bytes(m[2:6], 'big')}")
                        # The desktop is still: a keyframe request makes the next frame.
                        await asyncio.sleep(0.03)
                        await ws.send('kf')
            except ConnectionClosed:
                self.closed = time.monotonic()


with tempfile.TemporaryDirectory(prefix='voxl-devices-') as tmp, ExitStack() as stack:
    root = Path(tmp)
    config, files = root / 'config', root / 'files'
    files.mkdir()
    with (files / 'big').open('wb') as f:
        f.truncate(8 << 30)
    env = {**os.environ, 'VOXL_TLS_DIR': str(config), 'VOXL_PASSWORD': PASSWORD, 'RUST_LOG': 'debug'}
    log_path = root / 'log'
    log = stack.enter_context(log_path.open('w'))

    def start(cmd, **kw):
        proc = subprocess.Popen(cmd, env=env, **{'stdout': log, 'stderr': log, **kw})
        stack.callback(proc.wait)
        stack.callback(proc.kill)
        return proc

    def ip(*a):
        subprocess.run(['ip', *a], check=True)

    # Another "machine": a network namespace with a cable to this one.
    ip('link', 'set', 'lo', 'up')
    other = start(['unshare', '--net', 'sleep', '600'])
    me = os.readlink('/proc/self/ns/net')
    wait_for(lambda: os.readlink(f'/proc/{other.pid}/ns/net') != me, 'the other machine')
    ip('link', 'add', 'here', 'type', 'veth', 'peer', 'name', 'there', 'netns', str(other.pid))
    ip('addr', 'add', '192.0.2.1/24', 'dev', 'here')
    ip('link', 'set', 'here', 'up')
    there = ['nsenter', '--target', str(other.pid), '--net']
    subprocess.run([*there, 'ip', 'addr', 'add', '192.0.2.2/24', 'dev', 'there'], check=True)
    subprocess.run([*there, 'ip', 'link', 'set', 'there', 'up'], check=True)

    def status_from_there(scheme, port, secret):
        code = ('import sys,ssl,urllib.request as u,urllib.error as e\n'
                'c=ssl._create_unverified_context(); url,s=sys.argv[1],sys.stdin.read()\n'
                'r=u.Request(url,headers={"Authorization":"Bearer "+s})\n'
                'try: print(u.urlopen(r,context=c,timeout=10).status)\n'
                'except e.HTTPError as x: print(x.code)')
        out = subprocess.run([*there, sys.executable, '-c', code, f'{scheme}://192.0.2.1:{port}/stats'],
                             input=secret, capture_output=True, text=True, check=True)
        return int(out.stdout)

    xvfb = start(['Xvfb', '-displayfd', '1', '-screen', '0', '640x480x24', '-nolisten', 'tcp', '-noreset'],
                 stdout=subprocess.PIPE)
    env['DISPLAY'] = ':' + xvfb.stdout.readline().decode().strip()

    def voxl(port, *flags):
        proc = start([args.binary, '--addr', '0.0.0.0', '--port', str(port), '--audio-enabled', 'false',
                      '--files-root', str(files), '--upload-dir', '', *flags])

        def listening():
            with socket.socket() as s:
                return s.connect_ex(('127.0.0.1', port)) == 0
        wait_for(listening, f'voxl on {port}')
        return proc

    def devices(*a, ok=True):
        r = subprocess.run([args.binary, 'devices', *a], env=env, capture_output=True, text=True, timeout=20)
        assert (r.returncode == 0) == ok, r
        return r.stdout + r.stderr

    made = 0

    def pair(name):
        global made
        made += 1
        out = root / f'key{made}'
        test = [args.tests] if args.tests else ['cargo', 'test', '--locked', '--lib', '--']
        subprocess.run([*test, '--ignored', '--exact', 'devices::tests::make_key_for_e2e'], check=True, stdout=log,
                       stderr=log, env={**env, 'VOXL_TEST_KEY_FILE': str(out), 'VOXL_TEST_DEVICE_NAME': name})
        return out.read_text().split()

    A, B, HTTP = 6901, 6902, 6903
    sockets = lambda: list((config / 'control').glob('*.sock'))

    # Nothing paired, nothing running, and voxl has no way to add a device.
    assert 'No paired devices' in devices()
    assert not config.exists()
    devices('add', 'x', ok=False)
    devices('remove', 'x', ok=False)

    mac_id, mac = pair('Old \x1b[31mMac')
    kept_id, kept = pair('New Mac')
    a, b, plain = voxl(A, '--tls'), voxl(B, '--tls'), voxl(HTTP)
    wait_for(lambda: len(sockets()) == 3, 'the control channels')
    listed = devices()
    assert mac_id in listed and 'New Mac' in listed and 'never' in listed and '\x1b' not in listed, listed

    # What signs in, and what doesn't.
    basic = {'Authorization': 'Basic ' + base64.b64encode(f':{mac}'.encode()).decode()}
    assert status(A, headers=bearer(mac)) == 200
    assert status(A) == 401
    assert status(A, headers=bearer(mac[:-1] + ('0' if mac[-1] != '0' else '1'))) == 401
    assert status(A, f'/stats?token={mac}') == 401
    assert status(A, headers=basic) == 401
    assert status(A, headers=bearer(PASSWORD)) == status(A, f'/stats?token={PASSWORD}') == 200
    try:
        Viewer(A, query=f'?token={mac}')
        raise AssertionError('a device key in a URL opened a WebSocket')
    except InvalidStatus as e:
        assert e.response.status_code == 401
    assert status(HTTP, headers=bearer(mac), tls=False) == 200
    assert status_from_there('http', HTTP, mac) == 401
    assert status_from_there('http', HTTP, PASSWORD) == 200
    assert status_from_there('https', A, mac) == 200
    print('ok: sign-in')

    # A restart, in the way that leaves a socket behind.
    a.kill()
    a.wait()
    assert len(sockets()) == 3
    a = voxl(A, '--tls')
    assert status(A, headers=bearer(mac)) == 200
    wait_for(lambda: len(sockets()) == 3, 'the stale socket to be cleaned up')
    # In here only these voxls listen on TCP: the control channel doesn't.
    tcp = [l.split() for t in ('tcp', 'tcp6') for l in Path(f'/proc/net/{t}').read_text().splitlines()[1:]]
    assert sorted(int(l[1].split(':')[1], 16) for l in tcp if l[3] == '0A') == [A, B, HTTP]
    print('ok: restart')

    # Everything a device can have going, on two voxls, beside others doing the same.
    viewers = [Viewer(A, bearer(mac)), Viewer(B, bearer(mac))]
    others = [Viewer(A, bearer(PASSWORD)), Viewer(A, bearer(kept))]

    def download(secret):
        conn = http_to(A)
        conn.request('GET', '/files/download?path=big', headers=bearer(secret))
        res = conn.getresponse()
        assert len(res.read(1 << 20)) == 1 << 20
        return res

    old_download, kept_download = download(mac), download(kept)
    upload = http_to(A)
    upload.putrequest('PUT', '/files/upload?name=upload.bin&path=')
    for k, v in {**bearer(mac), 'X-Voxl-Upload': '1', 'Content-Length': '1000000'}.items():
        upload.putheader(k, v)
    upload.endheaders(b'x' * 1000)
    wait_for(lambda: list(files.glob('.upload.bin*')), 'the upload to start')
    conn = http_to(A)
    conn.request('POST', '/record/start', headers=bearer(mac))
    recording = json.load(conn.getresponse())['id']
    clip = http_to(A)
    clip.request('GET', '/record?seconds=120', headers=bearer(mac))
    time.sleep(0.5)

    before = [v.frames for v in others]
    for v in others:
        v.gap = 0
    asked = time.monotonic()
    out = devices('remove', mac_id)
    done = time.monotonic()
    assert "couldn't be told" not in out, out
    wait_for(lambda: all(v.closed for v in viewers), "the device's sockets to close")
    late = max(v.closed for v in viewers) - done
    print(f'ok: sockets closed {late * 1000:+.0f} ms after the command returned ({(done - asked) * 1000:.0f} ms)')
    # Well inside the second the fallback takes.
    assert late < 0.5
    assert status(A, headers=bearer(mac)) == status(B, headers=bearer(mac)) == 401
    rest = 0
    try:
        while chunk := old_download.read(1 << 20):
            rest += len(chunk)
    except (http.client.IncompleteRead, OSError):
        pass
    assert rest < 64 << 20, rest
    assert upload.getresponse().status == 401
    assert clip.getresponse().status == 401
    wait_for(lambda: not list(files.glob('.upload.bin*')), 'the partial upload to go')
    assert not (files / 'upload.bin').exists()
    assert status(A, f'/record/stop?id={recording}', bearer(PASSWORD), method='POST') == 404
    print(f'ok: requests cut off ({rest >> 10} KiB of the download were still on their way)')

    time.sleep(2)
    for v, n in zip(others, before):
        assert not v.closed and v.frames - n > 20 and v.gap < 1, (v.closed, v.frames - n, v.gap)
    assert len(kept_download.read(200 << 20)) == 200 << 20
    print('ok: others kept streaming')

    # If a voxl can't be told, it still notices.
    for s in sockets():
        s.unlink()
    devices('remove', 'New Mac')
    assert status(A, headers=bearer(kept)) == 401
    wait_for(lambda: others[1].closed, 'the fallback', 3)
    assert not others[0].closed

    # And without any voxl running. A normal exit leaves no sockets.
    offline_id, offline = pair('Offline')
    a.terminate()
    b.terminate()
    plain.kill()
    for p in (a, b, plain):
        p.wait()
    assert not sockets()
    assert offline_id in devices()
    assert 'Removed Offline' in devices('remove', 'Offline')
    voxl(A, '--tls')
    assert status(A, headers=bearer(offline)) == 401

    # A damaged file: no device gets in, and voxl still runs.
    _, last = pair('Last')
    assert status(A, headers=bearer(last)) == 200
    (config / 'voxl-devices.json').write_text('{"version": 1')
    assert status(A, headers=bearer(last)) == 401
    assert status(A, headers=bearer(PASSWORD)) == 200
    devices(ok=False)
    assert (config / 'voxl-devices.json').read_text() == '{"version": 1'
    log.flush()
    text = log_path.read_text()
    assert text.count("can't use the paired devices") == 1
    for secret in (mac, kept, offline, last, PASSWORD):
        assert secret.removeprefix('voxl_') not in text
    print('ok: offline, damaged file, logs')
