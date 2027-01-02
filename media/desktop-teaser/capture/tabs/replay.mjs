// Plays the recorded voxl streams to the real app: machine n is port 7000+n. Each time the app
// asks for video it gets that machine's next visit, every message as long after the request as it
// was in the recording. node replay.mjs <folder with visits.json and .bin>
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { existsSync, readFileSync } from 'node:fs';
const dir = process.argv[2], visits = JSON.parse(readFileSync(`${dir}/visits.json`)), data = readFileSync(`${dir}/messages.bin`);
// Answers an upload as voxl does. The recorded machine shows the same file arrive.
function files(req, res) {
  if (!req.url.startsWith('/files/')) return res.end('ok');
  console.log(Date.now() / 1000, req.method, req.url);
  req.on('data', () => {}).on('end', () => { res.setHeader('content-type', 'application/json'); res.end(JSON.stringify(req.method === 'PUT' ? { path: 'Downloads/cups.jpg' } : { entries: [], batch: null })); });
}
function frame(op, body) {
  const n = body.length, h = n < 126 ? Buffer.from([0x80 | op, n]) : n < 65536 ? Buffer.from([0x80 | op, 126, n >> 8, n & 255]) : Buffer.alloc(10);
  if (n >= 65536) { h[0] = 0x80 | op; h[1] = 127; h.writeUInt32BE(n, 6); }
  return Buffer.concat([h, body]);
}
for (let m = 1; m <= 6; m++) {
  const mine = visits.filter((v) => v.machine === m); 
  const server = createServer(files);
  server.on('upgrade', (req, s) => {
    s.setNoDelay(true);
    s.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${createHash('sha1').update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64')}\r\n\r\n`);
    s.write(frame(1, Buffer.from(JSON.stringify({ t: 'hello', w: 1328, h: 1624, stripes: [[0, 1624]], os: 'linux', files: { upload: true, download: true, dir: 'Downloads', drop: false } }))));
    let run = 0, rest = Buffer.alloc(0);
    const play = () => {
      // The visit that was made at this moment of the film, whose start is in the file "start".
      const film = existsSync('start') ? Date.now() / 1000 - readFileSync('start', 'utf8') : -99;
      const v = mine.reduce((a, b) => (Math.abs(b.at - film) < Math.abs(a.at - film) ? b : a)), id = ++run, t0 = performance.now(); let i = 0;
      console.log(Date.now() / 1000, 'show', m, v.at);
      const tick = () => {
        if (id !== run) return;
        while (i < v.messages.length && performance.now() - t0 >= v.messages[i][0] * 1000) { const [, at, n] = v.messages[i++]; s.write(frame(2, data.subarray(at, at + n))); }
        if (i < v.messages.length) setTimeout(tick, 1);
      };
      tick();
    };
    s.on('data', (d) => {
      rest = Buffer.concat([rest, d]);
      while (rest.length >= 6) {
        let n = rest[1] & 127, k = 2;
        if (n === 126) { if (rest.length < 8) break; n = rest.readUInt16BE(2); k = 4; }
        if (rest.length < k + 4 + n) break;
        const text = Buffer.from(rest.subarray(k + 4, k + 4 + n)).map((b, j) => b ^ rest[k + (j & 3)]).toString();
        rest = rest.subarray(k + 4 + n);
        if (!/^(a|po|v),/.test(text)) console.log(Date.now() / 1000, m, text.slice(0, 60));
        if (text === 'v,1') play();
        if (text === 'v,0') run++;
      }
    }).on('close', () => run++).on('error', () => run++);
  });
  server.listen(7000 + m, '127.0.0.1');
}
