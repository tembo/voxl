"""Linux end-to-end test of pairing: python3 tests/pair.py [voxl-binary] [--transcript FILE].

Runs real voxls on Xvfb, and `voxl pair` in a real terminal (a pty), with a client written
from docs/pairing.md on "another machine": a network namespace of its own (it needs
unprivileged user namespaces). Requires Xvfb, iproute2, util-linux and openssl.
"""
import argparse
import json
import os
from pathlib import Path
import pty
import re
import secrets
import select
import signal
import socket
import ssl
import struct
import subprocess
import sys
import tempfile
import threading
import time
from contextlib import ExitStack

from pair_client import Client

HERE, THERE, PORT = '192.0.2.1', '192.0.2.2', 6901


def client_main():
    """On the other machine: runs the methods it's told, one JSON line each."""
    client = None
    for line in sys.stdin:
        method, *a = json.loads(line)
        if method == 'new':
            client, result = Client(*a), None
        elif method == 'mdns':
            result = discover(*a)
        else:
            result = getattr(client, method)(*a)
            if method == 'request':
                result = result[0], result[1].decode()
        print(json.dumps(result), flush=True)


def discover(timeout):
    """Asks the network for voxls over mDNS; the first answer's records, or nothing."""
    query = struct.pack('>6H', 0, 0, 1, 0, 0, 0) + b'\x05_voxl\x04_tcp\x05local\x00' + struct.pack('>2H', 12, 1)
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as s:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        s.bind(('', 5353))
        s.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, socket.inet_aton('224.0.0.251') + socket.inet_aton(THERE))
        end = time.monotonic() + timeout
        while (left := end - time.monotonic()) > 0:
            s.sendto(query, ('224.0.0.251', 5353))
            s.settimeout(min(left, 0.5))
            try:
                while True:
                    data, (sender, _) = s.recvfrom(9000)
                    # An answer, not our own question, and not a goodbye.
                    if sender == HERE and data[2] & 0x80 and b'_voxl' in data and struct.pack('>2HI', 12, 1, 0) not in data:
                        return sender
            except TimeoutError:
                pass
    return None


if sys.argv[1:] == ['--client']:
    client_main()
    sys.exit()

if 'VOXL_TEST_NETNS' not in os.environ:
    os.environ['VOXL_TEST_NETNS'] = '1'
    os.execvp('unshare', ['unshare', '--user', '--map-root-user', '--net', sys.executable, *sys.orig_argv[1:]])

parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument('binary', nargs='?', default='./target/debug/voxl')
parser.add_argument('--transcript', help='write what the terminal showed for a successful pairing here')
args = parser.parse_args()
binary = str(Path(args.binary).resolve())
began = time.monotonic()


def ok(what):
    print(f'ok: {what} ({time.monotonic() - began:.1f}s)', flush=True)


def wait_for(probe, what, timeout=15, every=0.02):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        if result := probe():
            return result
        time.sleep(every)
    raise AssertionError('timed out waiting for ' + what)


class Terminal:
    """A command in a terminal of its own."""

    def __init__(self, argv, env):
        self.text = ''
        self.pid, self.fd = pty.fork()
        if not self.pid:
            # A shell starts background jobs, such as this test, with Ctrl-C ignored.
            signal.signal(signal.SIGINT, signal.SIG_DFL)
            os.execvpe(argv[0], argv, env)

    def read(self, timeout=0.0):
        if not select.select([self.fd], [], [], timeout)[0]:
            return False
        try:
            data = os.read(self.fd, 65536)
        except OSError:
            data = b''
        self.text += data.decode()
        return bool(data)

    def expect(self, pattern, timeout=15):
        end = time.monotonic() + timeout
        while not (m := re.search(pattern, self.text)):
            assert time.monotonic() < end, f'no {pattern!r} in {self.text!r}'
            self.read(0.1)
        # Later ones look at what comes next.
        seen, self.text = self.text[:m.end()], self.text[m.end():]
        self.seen = getattr(self, 'seen', '') + seen
        return m

    def type(self, line):
        os.write(self.fd, line.encode() + b'\n')

    def wait(self, timeout=10):
        end = time.monotonic() + timeout
        while self.read(max(0, end - time.monotonic())):
            pass
        wait_for(lambda: os.waitid(os.P_PID, self.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT), 'the command to exit', 5)
        code = os.waitstatus_to_exitcode(os.waitpid(self.pid, 0)[1])
        self.seen = getattr(self, 'seen', '') + self.text
        os.close(self.fd)
        return code


class Remote:
    """A Client on the other machine."""

    def __init__(self, enter):
        self.proc = subprocess.Popen([*enter, sys.executable, __file__, '--client'], stdin=subprocess.PIPE,
                                     stdout=subprocess.PIPE, text=True)

    def __call__(self, *call):
        self.begin(*call)
        return self.answer()

    def begin(self, *call):
        self.proc.stdin.write(json.dumps(call) + '\n')
        self.proc.stdin.flush()

    def answer(self):
        return json.loads(self.proc.stdout.readline())


class Middle:
    """Terminates TLS with a certificate of its own and relays every request as it is."""

    def __init__(self, pem):
        self.codes = []
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(pem)
        self.listener = socket.create_server((HERE, 0))
        self.port = self.listener.getsockname()[1]
        self.context = context
        threading.Thread(target=self.run, daemon=True).start()

    def run(self):
        while True:
            conn, _ = self.listener.accept()
            with self.context.wrap_socket(conn, server_side=True) as c, \
                    ssl._create_unverified_context().wrap_socket(socket.create_connection((HERE, PORT))) as s:
                # What arrives may only be TLS's own, such as a session ticket: nothing to wait for.
                c.setblocking(False)
                s.setblocking(False)
                ends = {c: s, s: c}
                while ends:
                    for end in select.select(list(ends), [], [])[0]:
                        try:
                            data = end.recv(65536)
                        except ssl.SSLWantReadError:
                            continue
                        if not data:
                            ends = {}
                            break
                        ends[end].sendall(data)


with tempfile.TemporaryDirectory(prefix='voxl-pair-') as tmp, ExitStack() as stack:
    root = Path(tmp)
    config = root / 'config'
    password = secrets.token_hex(16)
    env = {**os.environ, 'VOXL_TLS_DIR': str(config), 'VOXL_PASSWORD': password, 'RUST_LOG': 'debug', 'HOME': tmp}
    log_path = root / 'log'
    log = stack.enter_context(log_path.open('w'))
    secret = [password]

    def start(cmd, **kw):
        proc = subprocess.Popen(cmd, env=env, **{'stdout': log, 'stderr': log, **kw})
        stack.callback(proc.wait)
        stack.callback(proc.kill)
        return proc

    def show_log(kind, *_):
        if kind:
            log.flush()
            print("The end of voxl's log:", *log_path.read_text().splitlines()[-40:], sep='\n', file=sys.stderr)
    stack.push(show_log)

    def ip(*a, enter=()):
        subprocess.run([*enter, 'ip', *a], check=True)

    ip('link', 'set', 'lo', 'up')
    other = start(['unshare', '--net', 'sleep', '900'])
    me = os.readlink('/proc/self/ns/net')
    wait_for(lambda: os.readlink(f'/proc/{other.pid}/ns/net') != me, 'the other machine')
    there = ['nsenter', '--target', str(other.pid), '--net']
    ip('link', 'add', 'here', 'type', 'veth', 'peer', 'name', 'there', 'netns', str(other.pid))
    for enter, dev, addr in ((), 'here', HERE), (there, 'there', THERE):
        ip('addr', 'add', addr + '/24', 'dev', dev, enter=enter)
        ip('link', 'set', dev, 'up', enter=enter)
        ip('route', 'add', '224.0.0.0/4', 'dev', dev, enter=enter)

    xvfb = start(['Xvfb', '-displayfd', '1', '-screen', '0', '640x480x24', '-nolisten', 'tcp', '-noreset'], stdout=subprocess.PIPE)
    env['DISPLAY'] = ':' + xvfb.stdout.readline().decode().strip()

    def voxl(*flags, port=PORT):
        proc = start([binary, '--port', str(port), '--audio-enabled=false', *flags])
        wait_for(lambda: list((config / 'control').glob(f'{proc.pid}-*.sock')), 'voxl')
        return proc

    def stop(proc):
        proc.terminate()
        proc.wait()

    def pair():
        return Terminal([binary, 'pair'], env)

    def devices(*a):
        return subprocess.run([binary, 'devices', *a], env=env, capture_output=True, text=True, timeout=20, check=True).stdout

    def remote():
        r = Remote(there)
        stack.callback(r.proc.wait)
        stack.callback(r.proc.kill)
        return r

    def mac(name="Darren's MacBook Pro", port=PORT):
        r = remote()
        r('new', HERE, port, name)
        return r

    def absent(client):
        """The pairing endpoints answer exactly as a path that never existed."""
        unknown = client('request', 'POST', '/pair/nothing', '{}')
        assert unknown[0] == 401
        for step in 'start', 'reveal', 'result', 'confirm':
            assert client('request', 'POST', '/pair/' + step, '{}') == unknown, step
        return True

    # Not a terminal.
    r = subprocess.run([binary, 'pair'], env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True)
    assert r.returncode == 1 and 'interactive terminal' in r.stderr, r

    # Not running: declined, then started.
    t = pair()
    t.expect(r"isn't running\. Start it.*\[y/N\] ")
    t.type('')
    assert t.wait() == 1 and not list(config.glob('control/*'))
    t = pair()
    t.expect(r'\[y/N\] ')
    t.type('y')
    started = int(t.expect(r'process (\d+)', 40).group(1))

    def kill_started():
        try:
            os.kill(started, signal.SIGKILL)
        except ProcessLookupError:
            pass
    stack.callback(kill_started)
    t.expect('Ready to pair')
    os.write(t.fd, b'\x03')
    assert t.wait() == 1 and 'nothing was paired' in t.seen
    # It outlives the command, and is encrypted and reachable.
    client = mac()
    assert absent(client)
    assert (config / 'voxl.log').stat().st_mode & 0o777 == 0o600
    os.kill(started, signal.SIGTERM)
    wait_for(lambda: not list(config.glob('control/*')), "the started voxl's entry to go")
    # Which it removes a moment before it exits.
    def port_free():
        with socket.socket() as s:
            return s.connect_ex((HERE, PORT)) != 0
    wait_for(port_free, 'the started voxl to exit')
    ok('starting voxl')

    # Running, but not in a way that can pair: says how to start it, and leaves it alone.
    for flags, why in (['--addr=0.0.0.0'], "isn't encrypted"), (['--addr=127.0.0.1', '--tls'], 'only answers on this machine'):
        server = voxl(*flags)
        t = pair()
        command = t.expect(r'(?m)^  (\S*voxl .*)\r$').group(1)
        assert t.wait() == 1
        assert why in t.seen and '--tls' in command and '--addr=0.0.0.0' in command and f'--port={PORT}' in command, t.seen
        assert server.poll() is None
        stop(server)
    ok('explaining what is missing')

    server = voxl('--addr=0.0.0.0', '--tls')
    client = mac()
    assert absent(client)
    assert client('mdns', 1.5) is None

    # The whole thing.
    t = pair()
    t.expect(r'Ready to pair ".+" for 5 minutes\.')
    t.expect(HERE.replace('.', r'\.') + f':{PORT}')
    assert client('mdns', 10) == HERE, 'not announced'
    assert client('start') == 200
    # Another client meanwhile, and one that guesses.
    rival = mac('Rival')
    assert rival('start') == 409
    assert rival('post', 'result') == [400, {'error': 'bad_request'}]
    code = client('reveal')
    t.expect('"Darren\'s MacBook Pro" wants to pair\\.')
    t.expect('Enter the code shown on it: ')
    assert client('result') == [200, {'status': 'waiting'}]
    t.type(code[:3] + ' ' + code[3:])
    status, r = client('wait')
    assert status == 200 and r['status'] == 'approved', r
    key = r['key']
    # The answer got lost: the same key again, which doesn't work before it's confirmed.
    assert client('result') == [200, r]
    assert client('stats', key) == 401
    assert 'No paired devices' in devices()
    assert client('confirm', key) == [200, {'status': 'paired'}]
    t.expect('Paired\\.')
    assert t.wait() == 0
    if args.transcript:
        Path(args.transcript).write_text('$ voxl pair\n' + t.seen.replace('\r\n', '\n'))
    assert client('stats', key) == 200
    assert absent(client)
    wait_for(lambda: client('mdns', 1.5) is None, 'the announcement to go')
    listed = devices()
    assert "Darren's MacBook Pro" in listed
    secret += [key.removeprefix('voxl_'), code]
    assert key.removeprefix('voxl_') not in (config / 'voxl-devices.json').read_text()
    assert "Removed Darren's MacBook Pro" in devices('remove', "Darren's MacBook Pro")
    assert client('stats', key) == 401
    ok('pairing, signing in, removing')

    # Someone in the middle, with a certificate of their own. The code the Mac shows isn't
    # the one voxl expects, even though everything else is passed on untouched.
    pem = root / 'middle.pem'
    subprocess.run(['openssl', 'req', '-x509', '-newkey', 'ec', '-pkeyopt', 'ec_paramgen_curve:P-256', '-nodes',
                    '-days', '2', '-subj', '/CN=voxl', '-keyout', str(root / 'k'), '-out', str(root / 'c')],
                   check=True, capture_output=True)
    pem.write_text((root / 'k').read_text() + (root / 'c').read_text())
    victim, t = mac(port=Middle(pem).port), pair()
    t.expect('Ready')
    for left in 2, 1, 0:
        assert victim('start') == 200
        code = victim('reveal')
        t.expect('Enter the code shown on it: ')
        t.type(code)
        t.expect("That's not the code")
        if left:
            t.expect(rf'\({left} left\)')
            assert victim('result') == [410, {'error': 'wrong_code'}]
    t.expect('too many wrong codes')
    assert t.wait() == 1 and absent(client)
    assert 'No paired devices' in devices()
    ok('someone in the middle, wrong codes')

    # Ctrl-C, before a request and with the key already handed out; and a killed command.
    for stage in 'idle', 'approved', 'killed':
        t = pair()
        t.expect('Ready')
        if stage == 'approved':
            # Its name can't mess with the terminal.
            evil = mac('Evil\x1b[31m\r\n\u202eMac')
            assert evil('start') == 200
            code = evil('reveal')
            assert t.expect(r'"(.*)" wants to pair').group(1) == 'Evil[31m Mac'
            t.expect(': ')
            t.type(code)
            lost = evil('wait')[1]['key']
        if stage == 'killed':
            os.kill(t.pid, signal.SIGKILL)
        else:
            os.write(t.fd, b'\x03')
        if stage == 'killed':
            assert t.wait() == -signal.SIGKILL
        else:
            assert t.wait() == 1 and 'nothing was paired' in t.seen
        wait_for(lambda: client('request', 'POST', '/pair/start', '{}')[0] == 401, 'pairing to close', 2, every=0.2)
        assert absent(client)
        if stage == 'approved':
            assert evil('confirm', lost)[0] == 401
            assert evil('stats', lost) == 401
            assert 'No paired devices' in devices()
    wait_for(lambda: client('mdns', 1.5) is None, 'the announcement to go')
    ok('Ctrl-C')

    # A stranger holds the one place without finishing: it's freed, and the next one is served.
    t = pair()
    t.expect('Ready')
    assert rival('start') == 200
    assert client('start') == 409
    wait_for(lambda: client('start') == 200, 'the stranger to be dropped', every=0.5)
    client('reveal')
    t.expect('wants to pair')
    # And one the user doesn't know is refused.
    t.expect(': ')
    t.type('')
    assert client('result') == [410, {'error': 'refused'}]
    # Too big, and too fast.
    assert client('request', 'POST', '/pair/start', 'x' * 5000)[0] == 413
    fast = [rival('request', 'POST', '/pair/start', '{}')[0] for _ in range(60)]
    assert set(fast) == {400, 429}, fast
    # A web page, even one voxl itself serves, sends an Origin.
    headers = {'Origin': f'https://{HERE}:{PORT}'}
    time.sleep(1)
    assert client('request', 'POST', '/pair/start', '{}', headers)[0] == 401
    assert client('request', 'POST', '/pair/start', '{}', {'Origin': 'https://x.example'})[0] == 403
    assert client('request', 'POST', '/pair/start', '{}', {'Host': 'x.example'})[0] == 403
    os.write(t.fd, b'\x03')
    t.wait()
    ok('strangers, limits and web pages')

    # A second voxl, on a display of its own in the user's eyes: the user picks one.
    second = voxl('--addr=0.0.0.0', '--tls', port=PORT + 1)
    t = pair()
    t.expect(rf'1\. port {PORT}, .*\n.*2\. port {PORT + 1}, ')
    t.expect('Which one')
    t.type('2')
    t.expect(f'{HERE}:{PORT + 1}')
    assert absent(client)
    # It exits while pairing is open.
    stop(second)
    t.expect('voxl is shutting down')
    assert t.wait() == 1

    # The control channel can't be used.
    (config / 'control').chmod(0o755)
    t = pair()
    t.expect("can't reach the running voxl through its local control channel")
    assert t.wait() == 1
    (config / 'control').chmod(0o700)
    ok('several voxls, no control channel')

    # voxl can't say how it ended: neither does the command, if a code was typed.
    def approve(client):
        t = pair()
        t.expect('Ready')
        wait_for(lambda: client('start') == 200, 'a request', every=0.5)
        code = client('reveal')
        t.expect('Enter the code shown on it: ')
        t.type(code)
        status, r = client('wait')
        assert status == 200, r
        return t, r['key']
    t, _ = approve(client)
    server.send_signal(signal.SIGSTOP)
    os.write(t.fd, b'\x03')
    t.expect("It's unconfirmed whether the device was paired")
    t.expect('voxl devices')
    assert t.wait() == 1
    server.send_signal(signal.SIGCONT)
    t, _ = approve(client)
    server.kill()
    server.wait()
    t.expect("It's unconfirmed whether the device was paired")
    assert t.wait() == 1
    assert 'No paired devices' in devices()
    ok('outcomes nobody can know')

    # A disk that takes its time over the last step. Only debug builds can be slowed down.
    unconfirmed = "It's unconfirmed whether the device was paired"

    def storing(ms):
        """A voxl that's putting a key in place, its terminal and the client that waits."""
        env['VOXL_TEST_REPLACE_MS'] = str(ms)
        # One that voxl left when it exited.
        (config / 'voxl-devices.tmp').unlink(missing_ok=True)
        server = voxl('--addr=0.0.0.0', '--tls')
        client = mac()
        t, key = approve(client)
        client.begin('confirm', key)
        wait_for((config / 'voxl-devices.tmp').exists, 'the replacement')
        return server, t, client, time.monotonic()

    # Too long: nobody waits for it, and nobody claims to know.
    server, t, slow, since = storing(9000)
    t.expect(unconfirmed)
    assert 4 < time.monotonic() - since < 7, time.monotonic() - since
    assert t.wait() == 1 and slow.answer() == [500, {'error': 'internal'}]
    t = pair()
    t.expect('still storing the device that was paired last')
    assert t.wait() == 1 and time.monotonic() - since < 9 and 'No paired devices' in devices()
    wait_for(lambda: "Darren's MacBook Pro" in devices(), 'the late device', every=0.2)
    t = pair()
    t.expect('Ready')
    os.write(t.fd, b'\x03')
    assert t.wait() == 1 and 'nothing was paired' in t.seen
    devices('remove', "Darren's MacBook Pro")
    stop(server)

    # voxl is told to exit meanwhile: it finishes first, unless that takes too long.
    server, t, _, _ = storing(1000)
    server.terminate()
    t.expect('Paired\\.')
    assert t.wait() == 0 and server.wait(5) == 0
    devices('remove', "Darren's MacBook Pro")
    server, t, _, _ = storing(9000)
    asked = time.monotonic()
    server.terminate()
    t.expect(unconfirmed)
    assert t.wait() == 1 and server.wait(5) == 0 and time.monotonic() - asked < 4
    assert 'shutting down' in t.seen and 'No paired devices' in devices()
    # Or dies.
    server, t, _, _ = storing(9000)
    server.kill()
    t.expect(unconfirmed)
    assert t.wait() == 1 and 'lost the connection' in t.seen and 'No paired devices' in devices()
    server.wait()
    del env['VOXL_TEST_REPLACE_MS']
    ok('slow storage, and exiting meanwhile')

    # With the login off /stats says nothing about a key, which shows without one.
    server = voxl('--addr=0.0.0.0', '--tls', '--enable-basic-auth=false')
    t, key = approve(client)
    assert 'login is off' in t.seen
    assert client('confirm', key) == [200, {'status': 'paired'}]
    t.expect('Paired\\.')
    assert t.wait() == 0
    assert client('confirm', key)[0] == 404
    assert client('request', 'GET', '/stats')[0] == client('stats', 'voxl_' + '0' * 64) == 200
    devices('remove', "Darren's MacBook Pro")
    ok('login off')

    # Time's up, with a request waiting for its code. Only debug builds can be hurried.
    stop(server)
    env['VOXL_TEST_PAIR_SECONDS'] = '4'
    voxl('--addr=0.0.0.0', '--tls')
    t, opened = pair(), time.monotonic()
    t.expect('Ready to pair ".+" for 4 seconds')
    assert client('start') == 200
    code = client('reveal')
    t.expect('Enter the code shown on it: ')
    t.expect("pairing has ended: time's up", 10)
    assert 3 < time.monotonic() - opened < 7, 'not the time limit'
    assert t.wait() == 1 and absent(client)
    assert 'No paired devices' in devices()
    ok('time limit')

    log.flush()
    text = log_path.read_text()
    assert 'pairing opened' in text and 'pairing closed' in text and 'paired the device' in text
    for s in secret:
        assert not re.search(rf'(?<!\d){s}(?!\d)', text), 'a secret in the log'
    ok('logs')
