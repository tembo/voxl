"""A client for pairing with voxl, written from docs/pairing.md: what the Mac app will do."""
import hashlib
import http.client
import json
import secrets
import ssl
import struct
import time


def sha256(*parts):
    return hashlib.sha256(b''.join(parts)).digest()


def code_for(cert, client_nonce, server_nonce, name):
    name = name.encode()
    digest = sha256(b'voxl-pair-code-v1\0', cert, client_nonce, server_nonce, struct.pack('>I', len(name)), name)
    return f"{int.from_bytes(digest[:8], 'big') % 1_000_000:06}"


class Client:
    def __init__(self, host, port, name):
        self.at, self.name, self.cert = (host, port), name, None

    def request(self, method, path, body=None, headers={}):
        context = ssl._create_unverified_context()
        conn = http.client.HTTPSConnection(*self.at, context=context, timeout=15)
        conn.connect()
        cert = sha256(conn.sock.getpeercert(binary_form=True))
        assert self.cert in (None, cert), 'the certificate changed'
        self.cert = cert
        conn.request(method, path, body=body, headers=headers)
        res = conn.getresponse()
        data = res.read()
        conn.close()
        return res.status, data

    def post(self, step, **body):
        status, data = self.request('POST', '/pair/' + step, json.dumps(body))
        try:
            return status, json.loads(data)
        except ValueError:
            return status, None

    def start(self):
        self.nonce = secrets.token_bytes(32)
        commitment = sha256(b'voxl-pair-commit-v1\0', self.nonce).hex()
        status, r = self.post('start', name=self.name, commitment=commitment)
        if status == 200:
            self.id, self.server_nonce = r['pairing'], bytes.fromhex(r['nonce'])
        return status

    def reveal(self):
        status, r = self.post('reveal', pairing=self.id, nonce=self.nonce.hex())
        assert (status, r) == (200, {'status': 'waiting'}), (status, r)
        return code_for(self.cert, self.nonce, self.server_nonce, self.name)

    def result(self):
        return self.post('result', pairing=self.id)

    def wait(self):
        while (r := self.result()) == (200, {'status': 'waiting'}):
            time.sleep(0.3)
        return r

    def confirm(self, key):
        return self.post('confirm', pairing=self.id, key=key)

    def stats(self, key):
        return self.request('GET', '/stats', headers={'Authorization': f'Bearer {key}'})[0]
