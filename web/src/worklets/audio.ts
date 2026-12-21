// Jitter-buffered PCM player. Receives planar Float32 [L, R] chunks on a MessagePort.
import type { PcmChunk } from '../protocol';

class PcmPlayer extends AudioWorkletProcessor {
	private cap = 48000; // 1 s ring
	private l = new Float32Array(this.cap);
	private r = new Float32Array(this.cap);
	private rd = 0;
	private wr = 0;
	private fill = 0;
	private target = 2400; // 50 ms
	private priming = true;

	constructor() {
		super();
		this.port.addEventListener(
			'message',
			(e: MessageEvent<{ port?: MessagePort }>) => {
				const port = e.data.port;
				if (!port) return;
				port.addEventListener('message', (m: MessageEvent<PcmChunk>) =>
					this.push(m.data)
				);
				// Unlike assigning onmessage, addEventListener doesn't start a port.
				port.start();
			}
		);
		this.port.start();
	}

	private push({ l, r }: PcmChunk) {
		const n = l.length;
		const rSrc = r || l;
		const first = Math.min(n, this.cap - this.wr);
		this.l.set(l.subarray(0, first), this.wr);
		this.r.set(rSrc.subarray(0, first), this.wr);
		if (first < n) {
			this.l.set(l.subarray(first), 0);
			this.r.set(rSrc.subarray(first), 0);
		}
		this.wr = (this.wr + n) % this.cap;
		this.fill += n;
		// Too much queued: drop the oldest so latency stays bounded.
		if (this.fill > this.target * 3) {
			const drop = this.fill - this.target;
			this.rd = (this.rd + drop) % this.cap;
			this.fill -= drop;
		}
	}

	process(_: Float32Array[][], outputs: Float32Array[][]) {
		const out = outputs[0];
		const n = out[0].length;
		if (this.priming) {
			if (this.fill < this.target) return true;
			this.priming = false;
		}
		if (this.fill < n) {
			this.priming = true;
			return true;
		}
		const first = Math.min(n, this.cap - this.rd);
		out[0].set(this.l.subarray(this.rd, this.rd + first), 0);
		if (out[1]) out[1].set(this.r.subarray(this.rd, this.rd + first), 0);
		if (first < n) {
			const rem = n - first;
			out[0].set(this.l.subarray(0, rem), first);
			if (out[1]) out[1].set(this.r.subarray(0, rem), first);
		}
		this.rd = (this.rd + n) % this.cap;
		this.fill -= n;
		return true;
	}
}
registerProcessor('pcm-player', PcmPlayer);
