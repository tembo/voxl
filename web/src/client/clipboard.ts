// Clipboard from the desktop to the browser. Browsers only allow clipboard writes
// while the page has focus, so a pending write waits for the next interaction.
import type { App } from './app';

export function createClipboard(app: App) {
	let last: string | null = null;
	let pending: string | Blob | null = null;
	let nextCopy: ((text: string) => void) | undefined;

	// Safari requires write() inside the Copy tap, before the remote shortcut
	// can return any text. Supply the clipboard item when the update arrives.
	async function prepareCopy() {
		if (
			nextCopy ||
			typeof ClipboardItem === 'undefined' ||
			!navigator.clipboard?.write
		)
			return;
		let timer: number | undefined;
		let received: string | undefined;
		const item = new Promise<Blob>((resolve, reject) => {
			nextCopy = (text) => {
				received = text;
				nextCopy = undefined;
				resolve(new Blob([text], { type: 'text/plain' }));
			};
			timer = window.setTimeout(
				() => reject(new Error('No clipboard update')),
				3000
			);
		});
		try {
			await navigator.clipboard.write([
				new ClipboardItem({ 'text/plain': item }),
			]);
			if (pending === received) pending = null;
		} catch {
			// A browser that rejects the promised item can still accept writeText.
			if (pending === received) flush();
		} finally {
			clearTimeout(timer);
			if (received === undefined) nextCopy = undefined;
		}
	}

	function flush() {
		if (
			pending === null ||
			!navigator.clipboard ||
			(app.inIframe && !document.hasFocus())
		)
			return;
		void write(pending);
	}
	async function write(c: string | Blob) {
		try {
			if (typeof c === 'string') await navigator.clipboard.writeText(c);
			else if (typeof ClipboardItem !== 'undefined')
				await navigator.clipboard.write([
					new ClipboardItem({ 'image/png': c }),
				]);
			else return;
			if (pending === c) pending = null;
		} catch {
			// Not allowed right now (no focus); retried on the next interaction.
		}
	}
	window.addEventListener('focus', flush);

	return {
		flush,
		prepareCopy,
		onRemoteText(text: string) {
			if (nextCopy) {
				last = text;
				pending = text;
				nextCopy(text);
				return;
			}
			if (text === last) return;
			last = text;
			pending = text;
			flush();
		},
		/** Clipboard image message: type byte, then PNG. */
		onRemoteImage(buf: ArrayBuffer) {
			pending = new Blob([new Uint8Array(buf, 1)], { type: 'image/png' });
			flush();
		},
		/** Text the user pasted locally, so it isn't echoed back when the desktop reports it. */
		noteLocal(text: string) {
			last = text;
		},
	};
}

export type Clipboard = ReturnType<typeof createClipboard>;
