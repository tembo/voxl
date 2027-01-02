// Keyboard, IME and paste input. Keys are sent as X keysyms; the server maps them to
// keycodes, so the browser's layout decides what each key types.
import { Bin, cmd } from '../protocol';
import { el } from './app';
import type { App } from './app';
import type { Clipboard } from './clipboard';
import { textEdit } from './text-edit';

const NAMED: Record<string, number> = {
	Backspace: 0xff08,
	Tab: 0xff09,
	Enter: 0xff0d,
	Escape: 0xff1b,
	Delete: 0xffff,
	Home: 0xff50,
	ArrowLeft: 0xff51,
	ArrowUp: 0xff52,
	ArrowRight: 0xff53,
	ArrowDown: 0xff54,
	PageUp: 0xff55,
	PageDown: 0xff56,
	End: 0xff57,
	Insert: 0xff63,
	CapsLock: 0xffe5,
	NumLock: 0xff7f,
	ScrollLock: 0xff14,
	Pause: 0xff13,
	PrintScreen: 0xff61,
	ContextMenu: 0xff67,
	AltGraph: 0xfe03,
	' ': 0x20,
};
for (let i = 1; i <= 24; i++) NAMED['F' + i] = 0xffbd + i;
/** Stands for the remote text before the caret, so Backspace always has something to
 * delete and reports an edit. */
const SENTINEL = ' ';
/** Longest text to keep for the on-screen keyboard to correct. */
const MAX_TEXT = 1000;
const XK_BACKSPACE = 0xff08,
	XK_RETURN = 0xff0d,
	XK_DELETE = 0xffff;

// US QWERTY characters (plain, shifted) of the punctuation keys, by KeyboardEvent.code.
const QWERTY_PUNCT: Record<string, [string, string]> = {
	Backquote: ['`', '~'],
	Minus: ['-', '_'],
	Equal: ['=', '+'],
	BracketLeft: ['[', '{'],
	BracketRight: [']', '}'],
	Backslash: ['\\', '|'],
	Semicolon: [';', ':'],
	Quote: ["'", '"'],
	Comma: [',', '<'],
	Period: ['.', '>'],
	Slash: ['/', '?'],
};

/**
 * The key a shortcut names. With Control or Command held, a non-Latin layout reports
 * its own letters (Control+W arrives as "ц" in Russian), which desktop apps don't
 * match against their shortcuts; use the US QWERTY character of the physical key, as
 * native desktops do. Latin layouts and AltGr input are left alone.
 */
function shortcutKey(e: KeyboardEvent): string {
	const k = e.key;
	if (!(e.ctrlKey || e.metaKey) || e.getModifierState('AltGraph')) return k;
	if ([...k].length !== 1 || !/\p{L}/u.test(k) || /\p{Script=Latin}/u.test(k))
		return k;
	const letter = /^Key([A-Z])$/.exec(e.code)?.[1];
	if (letter) return e.shiftKey ? letter : letter.toLowerCase();
	return QWERTY_PUNCT[e.code]?.[e.shiftKey ? 1 : 0] ?? k;
}

/** Keysym of a printable character (Latin-1 directly, Unicode via 0x01000000 + code point). */
const charKeysym = (cp: number) =>
	(cp >= 0x20 && cp <= 0x7e) || (cp >= 0xa0 && cp <= 0xff)
		? cp
		: 0x01000000 + cp;

async function toPng(file: File): Promise<ArrayBuffer> {
	if (file.type === 'image/png') return file.arrayBuffer();
	const bmp = await createImageBitmap(file);
	const c = new OffscreenCanvas(bmp.width, bmp.height);
	c.getContext('2d')!.drawImage(bmp, 0, 0);
	return (await c.convertToBlob({ type: 'image/png' })).arrayBuffer();
}

export function setupKeyboard(
	app: App,
	clipboard: Clipboard,
	onInteract: () => void
) {
	const { kbd, surface, send, isMac } = app;
	const XK_CONTROL_L = 0xffe3,
		XK_CONTROL_R = 0xffe4,
		XK_SUPER_L = 0xffeb,
		XK_SUPER_R = 0xffec;
	const BY_CODE: Record<string, number> = {
		ShiftLeft: 0xffe1,
		ShiftRight: 0xffe2,
		AltLeft: 0xffe9,
		AltRight: 0xffea,
		NumpadEnter: 0xff0d,
	};
	// The shortcut key is Command on a Mac and Control elsewhere. Linux desktops get
	// Control for a Mac viewer's Command; a Mac desktop gets Command for another
	// viewer's Control (and Control for its Windows/Super key).
	function modifierKeysym(code: string): number | undefined {
		const isCtrl = code.startsWith('Control');
		const isMeta = code.startsWith('Meta') || code.startsWith('OS');
		if (!isCtrl && !isMeta) return undefined;
		const right = code.endsWith('Right');
		const ctrl = right ? XK_CONTROL_R : XK_CONTROL_L;
		const sup = right ? XK_SUPER_R : XK_SUPER_L;
		if (app.remoteMac) return isMac === isCtrl ? ctrl : sup;
		if (isMac && code.startsWith('Meta')) return ctrl;
		return isCtrl ? ctrl : sup;
	}

	function keysymOf(e: KeyboardEvent): number {
		const mod = modifierKeysym(e.code);
		if (mod !== undefined) return mod;
		if (BY_CODE[e.code] !== undefined) {
			if (e.code === 'AltRight' && e.key === 'AltGraph') return 0xfe03;
			return BY_CODE[e.code];
		}
		const k = shortcutKey(e);
		if (NAMED[k] !== undefined) return NAMED[k];
		if (!k || k === 'Dead' || k === 'Unidentified' || k === 'Process') return 0;
		if ([...k].length !== 1) return 0;
		return charKeysym(k.codePointAt(0)!);
	}

	const down = new Map<string, number>(); // code -> keysym
	let pendingPaste: {
		code: string;
		ks: number;
		tap: boolean;
		timer: ReturnType<typeof setTimeout>;
	} | null = null;
	const ctrl = el('ctrl-btn');
	const latched = () => ctrl.getAttribute('aria-pressed') === 'true';
	const clearCtrl = () => ctrl.setAttribute('aria-pressed', 'false');
	const tap = (ks: number, modifier = latched() ? XK_CONTROL_L : 0) => {
		if (modifier) send(cmd.key(modifier, true));
		send(cmd.key(ks, true));
		send(cmd.key(ks, false));
		if (modifier) {
			send(cmd.key(modifier, false));
			clearCtrl();
		}
	};
	function press(code: string, ks: number) {
		if (latched()) return tap(ks);
		down.set(code, ks);
		send(cmd.key(ks, true));
	}
	function shortcut(key: string) {
		flushText();
		resetText();
		if (key === 'Control')
			ctrl.setAttribute('aria-pressed', String(!latched()));
		else if (key === 'Copy') {
			void clipboard.prepareCopy();
			tap(0x63, app.remoteMac ? XK_SUPER_L : XK_CONTROL_L);
		} else if (NAMED[key]) tap(NAMED[key]);
	}
	function release(code: string) {
		const ks = down.get(code);
		if (ks === undefined) return;
		down.delete(code);
		send(cmd.key(ks, false));
	}
	function releaseAll() {
		if (pendingPaste) clearTimeout(pendingPaste.timer);
		pendingPaste = null;
		down.clear();
		clearCtrl();
		send(cmd.releaseAll);
	}
	function flushPaste() {
		if (!pendingPaste) return;
		const p = pendingPaste;
		pendingPaste = null;
		clearTimeout(p.timer);
		if (p.tap) tap(p.ks);
		else press(p.code, p.ks);
	}

	// A viewer can gain focus while a modifier is already held. Some native
	// browsers also supply only ctrlKey/metaKey on the character event. Recover
	// that state for shortcuts without inventing a permanently held physical key.
	const modifierGroups = [
		{ flag: 'ctrlKey', prefix: 'Control', code: 'ControlLeft' },
		{ flag: 'metaKey', prefix: 'Meta', code: 'MetaLeft' },
		{ flag: 'shiftKey', prefix: 'Shift', code: 'ShiftLeft' },
		{ flag: 'altKey', prefix: 'Alt', code: 'AltLeft' },
	] as const;
	function reconcileModifiers(e: KeyboardEvent, infer: boolean) {
		const altGraph = e.getModifierState('AltGraph');
		const shortcut = (e.ctrlKey || e.metaKey) && !altGraph;
		const named = NAMED[e.key] !== undefined;
		for (const group of modifierGroups) {
			const synthetic = `inferred:${group.code}`;
			const matches = (code: string) =>
				code.startsWith(group.prefix) ||
				(group.prefix === 'Meta' && code.startsWith('OS'));
			// AltGraph often reports Ctrl+Alt, but those flags are not a shortcut.
			const active =
				e[group.flag] &&
				!(altGraph && (group.prefix === 'Control' || group.prefix === 'Alt'));
			if (!active) {
				for (const code of down.keys())
					if (matches(code) || code === synthetic) release(code);
				continue;
			}
			if (matches(e.code)) {
				release(synthetic);
				continue;
			}
			// Printable shift/Option/dead-key results already carry the selected
			// character in e.key. Infer those modifiers only for shortcuts/navigation.
			if (
				!infer ||
				(!shortcut &&
					!named &&
					(group.prefix === 'Shift' || group.prefix === 'Alt'))
			)
				continue;
			if ([...down.keys()].some(matches) || down.has(synthetic)) continue;
			const ks = modifierKeysym(group.code) ?? BY_CODE[group.code];
			if (ks !== undefined) press(synthetic, ks);
		}
	}
	function releaseInferredModifiers() {
		for (const code of down.keys())
			if (code.startsWith('inferred:')) release(code);
	}

	function onKeyDown(e: KeyboardEvent) {
		reconcileModifiers(e, !e.isComposing);
		if (e.isComposing) return;
		onInteract();
		const ks = keysymOf(e);
		if (!ks) return;
		// The key goes straight to the desktop, so the kept text no longer matches it.
		if (soft) resetText();
		const accel = isMac ? e.metaKey : e.ctrlKey;
		// macOS sends no keyup for a key released while Command is held, so the desktop
		// would see it held until Command goes up and auto-repeat it (Command+V held for
		// a second pastes over and over). Send such keys as taps instead; the browser's
		// own repeats, which stop when the key is released, become further taps.
		const tapOnly =
			isMac &&
			e.metaKey &&
			!/^(Shift|Control|Alt|Meta|OS|CapsLock)/.test(e.code);
		const key = shortcutKey(e);
		if (accel && !e.altKey && (key === 'v' || key === 'V') && !e.repeat) {
			// Let the browser deliver a paste event to the hidden textarea first, so the
			// remote clipboard holds the local contents before the shortcut lands.
			pendingPaste = {
				code: e.code,
				ks,
				tap: tapOnly,
				timer: setTimeout(flushPaste, 150),
			};
			return;
		}
		e.preventDefault();
		if (tapOnly) {
			tap(ks);
			return;
		}
		const held = down.get(e.code);
		if (e.repeat && held !== undefined) {
			send(cmd.key(held, true));
			return;
		}
		press(e.code, ks);
	}
	function onKeyUp(e: KeyboardEvent) {
		e.preventDefault();
		if (pendingPaste && pendingPaste.code === e.code) flushPaste();
		release(e.code);
		reconcileModifiers(e, false);
		if (!/^(Shift|Control|Alt|Meta|OS)/.test(e.code))
			releaseInferredModifiers();
		// macOS swallows keyups of keys released while Cmd is held.
		if (isMac && (e.code === 'MetaLeft' || e.code === 'MetaRight')) {
			for (const code of down.keys())
				if (!/^(Shift|Control|Alt|Meta)/.test(code)) release(code);
		}
	}
	for (const target of [kbd, surface]) {
		target.addEventListener('keydown', onKeyDown);
		target.addEventListener('keyup', onKeyUp);
	}

	// Listen on window, not kbd: WebKit dispatches paste to the node holding the DOM
	// selection rather than the focused element, and after the window regains focus
	// that can be the canvas while kbd has focus. A kbd-only listener then misses the
	// paste and the shortcut pastes the stale remote clipboard.
	window.addEventListener('paste', (e) => {
		const t = e.target;
		if (
			t !== kbd &&
			(t instanceof HTMLInputElement ||
				t instanceof HTMLTextAreaElement ||
				(t instanceof HTMLElement && t.isContentEditable))
		)
			return;
		e.preventDefault();
		const dt = e.clipboardData;
		const text = dt?.getData('text/plain');
		if (text) {
			clipboard.noteLocal(text);
			send(cmd.clipboard(text));
			flushPaste();
			return;
		}
		const file = dt
			? [...dt.items]
					.find((i) => i.kind === 'file' && i.type.startsWith('image/'))
					?.getAsFile()
			: null;
		if (!file) {
			flushPaste();
			return;
		}
		// Hold the paste shortcut until the image is on the remote clipboard.
		if (pendingPaste) {
			clearTimeout(pendingPaste.timer);
			pendingPaste.timer = setTimeout(flushPaste, 3000);
		}
		toPng(file)
			.then((png) => app.sendBin(Bin.ClipImageUp, new Uint8Array(png)))
			.catch((err) => console.warn('[voxl] image paste failed', err))
			.finally(flushPaste);
	});

	/** The on-screen keyboard is in use; kbd can have focus without it. */
	let soft = false;
	function focusSoft() {
		if (!soft) {
			soft = true;
			resetText();
		}
		// Embedded, Safari scrolls the page to kbd (touch-keyboard.ts) only if allowed to.
		kbd.focus({ preventScroll: !app.inIframe });
		return document.activeElement === kbd;
	}
	function blurSoft() {
		clearCtrl();
		if (!soft) return;
		flushText();
		soft = false;
		resetText();
		kbd.blur();
	}

	// Text that arrives without usable keydowns (IME, dead-key composition, mobile
	// keyboards, insertText) is typed as individual keysyms.
	function typeText(text: string) {
		for (const ch of text)
			tap(ch === '\n' ? XK_RETURN : charKeysym(ch.codePointAt(0)!));
	}
	// On-screen keyboards rewrite text they already typed: a composing word on each key,
	// a whole word when a suggestion is tapped. They work out the edit from what they
	// believe the field holds, so kbd keeps the text and only its changes are sent.
	let sent = '';
	function resetText() {
		kbd.value = sent = soft ? SENTINEL : '';
	}
	function sendEdit() {
		const { backspaces, text } = textEdit(sent, kbd.value);
		sent = kbd.value;
		const isShortcut = latched();
		// Ctrl is for the typed key, not for the edits around it.
		if (!isShortcut || !text)
			for (let i = 0; i < backspaces; i++) tap(XK_BACKSPACE);
		typeText(text);
		if (
			isShortcut ||
			text.includes('\n') ||
			!sent.startsWith(SENTINEL) ||
			sent.length > MAX_TEXT
		)
			resetText();
	}
	/** Send a word still being composed, before a key or tap that acts after it. */
	function flushText() {
		if (soft && kbd.value !== sent) sendEdit();
	}
	kbd.addEventListener('compositionend', (e) => {
		if (soft) return sendEdit();
		if (e.data) typeText(e.data);
		resetText();
	});
	kbd.addEventListener('input', (e) => {
		const ie = e as InputEvent;
		// Composition may be canceled; don't replace selected remote text until commit.
		// The Ctrl button's key is sent at once: it's a shortcut, not text.
		if (ie.isComposing && !(soft && latched())) return;
		if (soft) return sendEdit();
		// On-screen keyboards often deliver text and edits only as input events.
		if (ie.inputType === 'insertText' && ie.data) typeText(ie.data);
		else if (ie.inputType === 'deleteContentBackward') tap(XK_BACKSPACE);
		else if (ie.inputType === 'deleteContentForward') tap(XK_DELETE);
		else if (
			ie.inputType === 'insertLineBreak' ||
			ie.inputType === 'insertParagraph'
		)
			tap(XK_RETURN);
		resetText();
	});
	window.addEventListener('blur', releaseAll);
	// A finger on the desktop must not raise the on-screen keyboard: only the toolbar's
	// keyboard button does (touch-keyboard.ts). Mice and pens still focus kbd.
	let lastTouch = app.isTouch;
	surface.addEventListener(
		'pointerdown',
		(e) => {
			lastTouch = e.pointerType === 'touch';
			flushText();
			// Android opens the keyboard for a touch while kbd has focus.
			if (lastTouch && document.activeElement === kbd && !soft)
				surface.focus({ preventScroll: true });
		},
		{ capture: true }
	);
	surface.addEventListener('focus', () => {
		if (lastTouch && !soft) return;
		kbd.focus({ preventScroll: true });
	});
	// While it's up, a tap on the desktop must not take focus from kbd, or the keyboard
	// would close and reopen. The taps still arrive as pointer events.
	surface.addEventListener('touchend', (e) => {
		if (document.activeElement === kbd) e.preventDefault();
	});
	// Safari on iPhone would show its keyboard for kbd, so touch devices start on the
	// surface, which takes hardware keys too.
	if (!app.inIframe)
		(app.isTouch ? surface : kbd).focus({ preventScroll: true });

	return { releaseAll, shortcut, focusSoft, blurSoft, resetText };
}
