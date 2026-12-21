#!/usr/bin/env node
// End-to-end live streaming benchmark: Xvfb (2560x1600) + voxl + bench/loadgen.
// Measures fps, Mbps, /stats stage latencies, and voxl process CPU (/proc/<pid>/stat)
// across 5 synthetic workloads (medians of N runs, default 3).
//
// Usage:
//   node bench/e2e.mjs [--reps 3] [--secs 5] [--warmup 1] [--workloads a,b] [--json]
// Env overrides:
//   VOXL_BIN      path to voxl binary (default: <repo>/target/release/voxl)
//   LOADGEN_BIN   path to loadgen binary (default: <repo>/bench/loadgen)
//   XVFB          Xvfb binary (default: Xvfb from PATH)
//   BENCH_DISPLAY X11 display (default: :2)
//   VOXL_PORT     voxl HTTP/WS port (default: 6902)
//   VOXL_ARGS     extra whitespace-separated args for voxl

import { spawn, execFileSync } from 'node:child_process';
import { existsSync, readFileSync } from 'node:fs';
import { dirname, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const REPO_ROOT = resolve(__dirname, '..');

function parseArgs(argv) {
	const opts = {
		reps: Number(process.env.REPS || 3),
		secs: Number(process.env.SECS || 5),
		warmup: Number(process.env.WARMUP || 1),
		workloads: null,
		json: false,
	};
	for (let i = 0; i < argv.length; i++) {
		const a = argv[i];
		if (a === '--reps') opts.reps = Number(argv[++i]);
		else if (a === '--secs') opts.secs = Number(argv[++i]);
		else if (a === '--warmup') opts.warmup = Number(argv[++i]);
		else if (a === '--workloads') opts.workloads = argv[++i].split(',').filter(Boolean);
		else if (a === '--json') opts.json = true;
		else if (a === '-h' || a === '--help') {
			console.log(
				'Usage: node bench/e2e.mjs [--reps 3] [--secs 5] [--warmup 1] [--workloads a,b] [--json]'
			);
			process.exit(0);
		} else {
			throw new Error(`Unknown option: ${a}`);
		}
	}
	return opts;
}

const ALL_WORKLOADS = [
	{ name: 'small_256x256', specs: (s) => [[256, 256, 60, s, 100, 100]] },
	{
		name: 'split_corners',
		specs: (s) => [
			[512, 256, 60, s, 32, 32],
			[512, 256, 60, s, 2000, 1300],
		],
	},
	{ name: 'med_640x360', specs: (s) => [[640, 360, 60, s, 200, 200]] },
	{ name: '1080p_scroll', specs: (s) => [[1920, 1080, 60, s, 300, 150]] },
	{ name: 'full_2560x1600', specs: (s) => [[2560, 1600, 60, s, 0, 0]] },
];

const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function getClkTck() {
	try {
		const v = Number(execFileSync('getconf', ['CLK_TCK'], { encoding: 'utf8' }).trim());
		if (Number.isFinite(v) && v > 0) return v;
	} catch {}
	return 100;
}

function readProcCpu(pid) {
	const raw = readFileSync(`/proc/${pid}/stat`, 'utf8');
	const end = raw.lastIndexOf(')');
	const fields = raw.slice(end + 2).trim().split(/\s+/);
	// Field 3 (state) is index 0; utime is field 14 (idx 11), stime is field 15 (idx 12).
	return { utime: Number(fields[11]), stime: Number(fields[12]) };
}

async function fetchStats(port) {
	const res = await fetch(`http://127.0.0.1:${port}/stats`);
	if (!res.ok) throw new Error(`/stats HTTP ${res.status}`);
	return res.json();
}

async function waitForFile(path, timeoutMs) {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (existsSync(path)) return;
		await sleep(50);
	}
	throw new Error(`Timed out waiting for ${path}`);
}

async function waitForStats(port, proc, timeoutMs) {
	const deadline = Date.now() + timeoutMs;
	while (Date.now() < deadline) {
		if (proc.exitCode !== null) {
			throw new Error(`voxl exited early with code ${proc.exitCode}`);
		}
		try {
			await fetchStats(port);
			return;
		} catch {}
		await sleep(100);
	}
	throw new Error(`Timed out waiting for voxl on port ${port}`);
}

function killAndWait(proc, signal = 'SIGTERM') {
	return new Promise((resolveDone) => {
		if (!proc || proc.exitCode !== null || proc.killed) {
			resolveDone();
			return;
		}
		const timer = setTimeout(() => {
			try {
				proc.kill('SIGKILL');
			} catch {}
		}, 2000);
		proc.once('exit', () => {
			clearTimeout(timer);
			resolveDone();
		});
		try {
			proc.kill(signal);
		} catch {
			clearTimeout(timer);
			resolveDone();
		}
	});
}

function median(values) {
	const sorted = [...values].sort((a, b) => a - b);
	const mid = Math.floor(sorted.length / 2);
	return sorted.length % 2 ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
}

function connectAckClient(port) {
	return new Promise((resolveWs, rejectWs) => {
		const ws = new WebSocket(`ws://127.0.0.1:${port}/ws`);
		ws.binaryType = 'arraybuffer';
		let opened = false;
		ws.addEventListener('open', () => {
			opened = true;
			ws.send('v,1');
			resolveWs(ws);
		});
		ws.addEventListener('error', (err) => {
			if (!opened) rejectWs(new Error(`WebSocket error: ${err.message || err}`));
		});
		ws.addEventListener('message', (ev) => {
			if (typeof ev.data === 'string') {
				try {
					const m = JSON.parse(ev.data);
					if (m.t === 'ping') ws.send(`po,${m.s}`);
				} catch {}
			} else if (ev.data instanceof ArrayBuffer) {
				const view = new DataView(ev.data);
				if (view.byteLength >= 6 && view.getUint8(0) === 0x01) {
					ws.send(`a,${view.getUint32(2, false)}`);
				}
			}
		});
	});
}

async function main() {
	const opts = parseArgs(process.argv.slice(2));
	const voxlBin = resolve(process.env.VOXL_BIN || resolve(REPO_ROOT, 'target/release/voxl'));
	const loadgenBin = resolve(process.env.LOADGEN_BIN || resolve(REPO_ROOT, 'bench/loadgen'));
	const xvfbBin = process.env.XVFB || 'Xvfb';
	const display = process.env.BENCH_DISPLAY || ':2';
	const port = Number(process.env.VOXL_PORT || 6902);
	const extraVoxlArgs = (process.env.VOXL_ARGS || '').trim().split(/\s+/).filter(Boolean);

	if (!existsSync(voxlBin)) {
		throw new Error(`voxl binary not found: ${voxlBin} (build with: cargo build --release --locked)`);
	}
	if (!existsSync(loadgenBin)) {
		throw new Error(
			`loadgen binary not found: ${loadgenBin} (build with: cc -O2 -o bench/loadgen bench/loadgen.c -lX11 -lXext)`
		);
	}

	const workloads = opts.workloads
		? ALL_WORKLOADS.filter((w) => opts.workloads.includes(w.name))
		: ALL_WORKLOADS;
	if (!workloads.length) throw new Error('No matching workloads selected');

	const clkTck = getClkTck();
	const children = new Set();
	let ws = null;

	const cleanup = async () => {
		if (ws) {
			try {
				ws.close();
			} catch {}
			ws = null;
		}
		await Promise.all([...children].map((p) => killAndWait(p)));
		children.clear();
	};
	for (const sig of ['SIGINT', 'SIGTERM']) {
		process.on(sig, () => {
			cleanup().finally(() => process.exit(130));
		});
	}

	const dispNum = display.replace(/^:/, '').split('.')[0];
	const xSock = `/tmp/.X11-unix/X${dispNum}`;
	const xvfb = spawn(
		xvfbBin,
		[display, '-screen', '0', '2560x1600x24', '-dpi', '144', '-shmem', '-ac', '-nolisten', 'tcp', '-noreset'],
		{ stdio: ['ignore', 'ignore', 'pipe'] }
	);
	children.add(xvfb);
	xvfb.on('error', (err) => {
		console.error(`Failed to spawn ${xvfbBin} (ensure Xvfb is on PATH or set XVFB): ${err.message}`);
	});

	try {
		await waitForFile(xSock, 5000);

		const voxlArgs = [
			'--addr=127.0.0.1',
			`--port=${port}`,
			'--framerate=60',
			'--preset=ultrafast',
			'--max-kbps=30000',
			'--audio-enabled=false',
			'--file-transfers=none',
			'--enable-basic-auth=false',
			...extraVoxlArgs,
		];
		const voxlStderr = [];
		const voxl = spawn(voxlBin, voxlArgs, {
			env: { ...process.env, DISPLAY: display, RUST_LOG: process.env.RUST_LOG || 'warn' },
			stdio: ['ignore', 'ignore', 'pipe'],
		});
		children.add(voxl);
		voxl.stderr.on('data', (d) => voxlStderr.push(d.toString()));

		try {
			await waitForStats(port, voxl, 10000);
		} catch (e) {
			if (voxlStderr.length) console.error(voxlStderr.join(''));
			throw e;
		}

		ws = await connectAckClient(port);
		await sleep(300);

		const summary = {};
		const metricKeys = [
			'fps',
			'captured_fps',
			'mbps',
			'grab_ms',
			'conv_ms',
			'enc_ms',
			'send_lat_ms',
			'flow_blocked',
			'cpu_pct',
			'user_pct',
			'sys_pct',
		];

		for (const wl of workloads) {
			const runs = [];
			for (let rep = 0; rep < opts.reps; rep++) {
				const lgSecs = Math.ceil(opts.warmup + opts.secs + 3);
				const lgs = wl.specs(lgSecs).map((args) => {
					const p = spawn(loadgenBin, args.map(String), {
						env: { ...process.env, DISPLAY: display },
						stdio: ['ignore', 'ignore', 'ignore'],
					});
					children.add(p);
					return p;
				});

				await sleep(opts.warmup * 1000);
				const t0 = performance.now();
				const c0 = readProcCpu(voxl.pid);
				const s0 = await fetchStats(port);
				await sleep(opts.secs * 1000);
				const s1 = await fetchStats(port);
				const c1 = readProcCpu(voxl.pid);
				const t1 = performance.now();

				await Promise.all(
					lgs.map(async (p) => {
						await killAndWait(p);
						children.delete(p);
					})
				);

				const dt = (t1 - t0) / 1000;
				const encoded = s1.encoded - s0.encoded;
				const captured = s1.captured - s0.captured;
				const bytes = s1.bytes - s0.bytes;
				const n = Math.max(encoded, 1);
				const user_pct = (((c1.utime - c0.utime) / clkTck) / dt) * 100;
				const sys_pct = (((c1.stime - c0.stime) / clkTck) / dt) * 100;
				runs.push({
					fps: encoded / dt,
					captured_fps: captured / dt,
					mbps: (bytes * 8) / dt / 1e6,
					grab_ms: (s1.grab_us_total - s0.grab_us_total) / n / 1000,
					conv_ms: (s1.convert_us_total - s0.convert_us_total) / n / 1000,
					enc_ms: (s1.encode_us_total - s0.encode_us_total) / n / 1000,
					send_lat_ms: (s1.send_lat_us_total - s0.send_lat_us_total) / n / 1000,
					flow_blocked: s1.flow_blocked - s0.flow_blocked,
					cpu_pct: user_pct + sys_pct,
					user_pct,
					sys_pct,
				});
				await sleep(250);
			}

			const med = {};
			for (const k of metricKeys) {
				med[k] = median(runs.map((r) => r[k]));
			}
			summary[wl.name] = { median: med, runs };
		}

		if (opts.json) {
			console.log(JSON.stringify(summary, null, 2));
		} else {
			console.log(
				`${'workload'.padEnd(16)} ${'fps'.padStart(5)} ${'Mbps'.padStart(6)} ` +
					`${'grab'.padStart(6)} ${'conv'.padStart(6)} ${'enc'.padStart(6)} ` +
					`${'lat'.padStart(6)} ${'cpu%'.padStart(6)} ${'usr%'.padStart(6)} ` +
					`${'sys%'.padStart(5)} ${'fb'.padStart(4)}`
			);
			for (const wl of workloads) {
				const m = summary[wl.name].median;
				console.log(
					`${wl.name.padEnd(16)} ${m.fps.toFixed(1).padStart(5)} ${m.mbps.toFixed(1).padStart(6)} ` +
						`${m.grab_ms.toFixed(3).padStart(6)} ${m.conv_ms.toFixed(3).padStart(6)} ` +
						`${m.enc_ms.toFixed(3).padStart(6)} ${m.send_lat_ms.toFixed(3).padStart(6)} ` +
						`${m.cpu_pct.toFixed(1).padStart(6)} ${m.user_pct.toFixed(1).padStart(6)} ` +
						`${m.sys_pct.toFixed(1).padStart(5)} ${Math.round(m.flow_blocked).toString().padStart(4)}`
				);
			}
		}
	} finally {
		await cleanup();
	}
}

main().catch((err) => {
	console.error(err);
	process.exit(1);
});
