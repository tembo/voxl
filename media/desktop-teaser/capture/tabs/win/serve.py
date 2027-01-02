# Gives the Windows machine commands: put one in cmd.ps1, and its output comes back in out.txt.
import http.server, os
os.chdir('/tmp/tabs/win')
class H(http.server.BaseHTTPRequestHandler):
    def log_message(self, *a): pass
    def reply(self, b): self.send_response(200); self.send_header('Content-Type', 'text/plain; charset=utf-8'); self.send_header('Content-Length', str(len(b))); self.end_headers(); self.wfile.write(b)
    def do_GET(self):
        if self.path == '/next':
            try: b = open('cmd.ps1', 'rb').read(); os.rename('cmd.ps1', 'sent.ps1')
            except FileNotFoundError: b = b''
            self.reply(b)
        else: self.reply(open('/tmp/tabs/share/' + os.path.basename(self.path), 'rb').read())
    def do_POST(self):
        b = self.rfile.read(int(self.headers['Content-Length'])); open('out.tmp', 'wb').write(b); os.rename('out.tmp', 'out.txt'); self.reply(b'')
http.server.ThreadingHTTPServer(('127.0.0.1', 8099), H).serve_forever()
