// What the Mac app is to one machine: connected all along, and asking for video ("v,1") only while
// its tab is in front. Saves every message with its arrival time, per visit, and types what the
// machine is to say through voxl, as a person would.
//   node session.mjs <machine> <port> <start, unix time> <plan.json> <out>
import { readFileSync, writeFileSync } from 'node:fs';
const [name, port, start, file, out] = process.argv.slice(2), plan = JSON.parse(readFileSync(file)), id = plan.machines.indexOf(name) + 1;
const now = () => Date.now() / 1000 - start, until = (t) => new Promise((r) => setTimeout(r, Math.max(0, (t - now()) * 1000)));
const visits = [], ws = new WebSocket(`ws://127.0.0.1:${port}/ws`); ws.binaryType = 'arraybuffer';
let on, hello;
ws.onmessage = ({ data }) => {
  const t = now();
  if (typeof data === 'string') { const m = JSON.parse(data); if (m.t === 'ping') ws.send(`po,${m.s}`); if (m.t === 'hello') hello = m; return; }
  const b = Buffer.from(data);
  if (b[0] !== 1) return;
  ws.send(`a,${b.readUInt32BE(2)}`);
  on?.messages.push([t - on.sent, b]);
};
await new Promise((r) => { ws.onopen = r; });
ws.send('v,0');
const key = (c, mods = []) => { for (const m of mods) ws.send(`k,${m},1`); ws.send(`k,${c},1`); ws.send(`k,${c},0`); for (const m of mods) ws.send(`k,${m},0`); };
(async () => {
  for (const [t, text, speed] of plan.keys[name] ?? []) {
    await until(t);
    if (Array.isArray(text)) { key(text[0], text.slice(1)); continue; }
    for (let i = 0; i < text.length; i++) { await until(t + i / speed); key(text.charCodeAt(i)); }
  }
})();
const steps = [...plan.switch, [plan.grid, 0]];
for (let i = 0; i < steps.length; i++) {
  const [at, m] = steps[i];
  await until(at);
  if (m === id || m === 0) { on = { at, sent: now(), messages: [] }; visits.push(on); ws.send('v,1'); } else if (on) { on = undefined; ws.send('v,0'); }
}
await until(plan.end);
let p = 0; const parts = [];
const index = visits.map((v) => ({ machine: id, at: v.at, messages: v.messages.map(([t, b]) => { parts.push(b); p += b.length; return [t, p - b.length, b.length]; }) }));
writeFileSync(`${out}/${name}.bin`, Buffer.concat(parts));
writeFileSync(`${out}/${name}.json`, JSON.stringify({ hello, visits: index }));
for (const v of index) { const t = v.messages.map((m) => m[0]); console.log(name, v.at, 'first after', Math.round(t[0] * 1000), 'ms;', t.length, 'pictures,', ((t.length - 1) / Math.max(t.at(-1) - t[0], 0.01)).toFixed(1) + '/s'); }
process.exit(0);
