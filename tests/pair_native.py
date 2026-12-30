"""Has `voxl pair` start voxl and pairs with it, natively: python3 tests/pair_native.py [voxl-binary].

Runs on macOS and Windows as CI's runners are, and on Linux with $DISPLAY set. Nothing may
listen on port 6901. Windows needs pywinpty. tests/pair.py covers the rest, on Linux.
"""
import os
from pathlib import Path
import re
import signal
import subprocess
import sys
import tempfile
import threading
import time

from pair_client import Client

WINDOWS = sys.platform == 'win32'
binary = str(Path(sys.argv[1] if len(sys.argv) > 1 else './target/debug/voxl').resolve())


class Terminal:
    """`voxl pair` in a terminal of its own."""

    def __init__(self, env):
        self.text, self.at = '', 0
        if WINDOWS:
            from winpty import PtyProcess
            self.proc = PtyProcess.spawn([binary, 'pair'], env=env, dimensions=(50, 250))
        else:
            import pty
            pid, fd = pty.fork()
            if not pid:
                signal.signal(signal.SIGINT, signal.SIG_DFL)
                os.execve(binary, [binary, 'pair'], env)
            self.pid, self.fd = pid, fd
        threading.Thread(target=self.read, daemon=True).start()

    def read(self):
        try:
            while data := self.proc.read(4096) if WINDOWS else os.read(self.fd, 4096).decode():
                self.text += data
        except (EOFError, OSError):
            pass

    def shown(self):
        # Windows redraws the screen: spaces can be cursor movements.
        text = re.sub(r'\x1b\[(\d*)C', lambda m: ' ' * int(m[1] or 1), self.text)
        return re.sub(r'\x1b\][^\x07\x1b]*(\x07|\x1b\\\\)|\x1b\[[0-9;?]*[ -/]*[@-~]', '', text)

    def expect(self, pattern, timeout=45):
        end = time.monotonic() + timeout
        while not (m := re.compile(pattern).search(self.shown(), self.at)):
            assert time.monotonic() < end, f'no {pattern!r} in {self.shown()!r}'
            time.sleep(0.05)
        self.at = m.end()
        return m

    def type(self, text):
        self.proc.write(text) if WINDOWS else os.write(self.fd, text.encode())

    def wait(self):
        end = time.monotonic() + 15
        while True:
            if WINDOWS:
                if not self.proc.isalive():
                    return self.proc.exitstatus
            elif (ended := os.waitpid(self.pid, os.WNOHANG))[0]:
                return os.waitstatus_to_exitcode(ended[1])
            assert time.monotonic() < end, f'still running: {self.shown()!r}'
            time.sleep(0.05)


# Not macOS's own temporary directory, whose path is too long for a socket's.
tmp = tempfile.TemporaryDirectory(prefix='voxl-', dir=None if WINDOWS else '/tmp', ignore_cleanup_errors=True)
config = Path(tmp.name) / 'config'
env = {**os.environ, 'VOXL_TLS_DIR': str(config)}
env.pop('VOXL_PASSWORD', None)
started = None
try:
    t = Terminal(env)
    t.expect(r'\[y/N\] ')
    t.type('y\r')
    started = int(t.expect(r'in the background \(process (\d+)')[1])
    t.expect('Ready to pair ".+" for 5 minutes')
    # Ctrl-C ends the command, not the voxl it started.
    t.type('\x03')
    t.expect('nothing was paired')
    assert t.wait() == 1

    # This time it's running, and still is once the command is done.
    t = Terminal(env)
    t.expect('Ready to pair')
    client = Client('127.0.0.1', 6901, 'Test Mac')
    assert client.start() == 200
    code = client.reveal()
    t.expect('"Test Mac" wants to pair')
    t.expect('Enter the code shown on it: ')
    t.type(code + '\r')
    status, r = client.wait()
    assert (status, r['status']) == (200, 'approved'), r
    assert client.stats(r['key']) == 401
    assert client.confirm(r['key']) == (200, {'status': 'paired'})
    t.expect('Paired\\.')
    assert t.wait() == 0
    time.sleep(1)
    assert client.stats(r['key']) == 200

    out = subprocess.run([binary, 'devices', 'remove', 'Test Mac'], env=env, capture_output=True, text=True, timeout=20)
    assert out.returncode == 0 and 'Removed Test Mac' in out.stdout, out
    assert client.stats(r['key']) == 401
    print('ok: started voxl, cancelled, paired, signed in, removed')
except BaseException:
    log = config / 'voxl.log'
    if log.exists():
        print("voxl's log:", log.read_text(errors='replace')[-6000:], sep='\n', file=sys.stderr)
    raise
finally:
    if started:
        os.kill(started, signal.SIGTERM)
        time.sleep(1)
    tmp.cleanup()
