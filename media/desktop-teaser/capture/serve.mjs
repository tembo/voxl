// Stands in for six voxl servers, so the real app can be filmed with the invented desktops:
// says hello, then sends each desktop's H.264 at 60 fps while the app wants video.
//   node serve.mjs <folder with workshop.h264, ...>   (ports 7001 and up, in tab order)
import { createHash } from 'node:crypto';
import { createServer } from 'node:http';
import { readFileSync } from 'node:fs';

const names = ['workshop', 'atlas', 'forge', 'orchard', 'beacon', 'tundra'];
/** Encoded with access unit delimiters, which is where one frame ends and the next begins. */
function split(data) {
  const at = [];
  for (let i = data.indexOf(Buffer.from([0, 0, 0, 1, 9])); i >= 0; i = data.indexOf(Buffer.from([0, 0, 0, 1, 9]), i + 5)) at.push(i);
  return at.map((a, i) => data.subarray(a, at[i + 1] ?? data.length));
}
function message(opcode, body) {
  const head = body.length < 126 ? Buffer.from([0x80 | opcode, body.length])
    : body.length < 65536 ? Buffer.from([0x80 | opcode, 126, body.length >> 8, body.length & 255])
    : (() => { const h = Buffer.alloc(10); h[0] = 0x80 | opcode; h[1] = 127; h.writeUInt32BE(body.length, 6); return h; })();
  return Buffer.concat([head, body]);
}
names.forEach((name, i) => {
  const frames = split(readFileSync(`${process.argv[2]}/${name}.h264`));
  const server = createServer((_, res) => res.end('ok'));
  server.on('upgrade', (req, socket) => {
    const key = createHash('sha1').update(req.headers['sec-websocket-key'] + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write(`HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ${key}\r\n\r\n`);
    socket.write(message(1, Buffer.from(JSON.stringify({ t: 'hello', w: 2048, h: 1280, stripes: [[0, 1280]], os: 'linux' }))));
    let n = 0, id = 0, timer, rest = Buffer.alloc(0);
    const send = () => {
      if (n >= frames.length) return clearInterval(timer);
      const head = Buffer.alloc(16);
      head[0] = 1; head[1] = n === 0 ? 1 : 0; head.writeUInt32BE(id++, 2); head[12] = 1;
      socket.write(message(2, Buffer.concat([head, frames[n++]])));
    };
    socket.on('data', (d) => {
      rest = Buffer.concat([rest, d]);
      while (rest.length >= 6) {
        const size = rest[1] & 127;
        if (size > 125 || rest.length < size + 6) break;
        const body = Buffer.from(rest.subarray(6, 6 + size)).map((b, j) => b ^ rest[2 + (j & 3)]);
        rest = rest.subarray(6 + size);
        const text = body.toString();
        if (text === 'v,1') { clearInterval(timer); n = 0; timer = setInterval(send, 1000 / 60); }
        if (text === 'v,0') clearInterval(timer);
      }
    }).on('close', () => clearInterval(timer)).on('error', () => clearInterval(timer));
  });
  server.listen(7001 + i, '127.0.0.1');
});
