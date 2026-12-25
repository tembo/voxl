/** What one Backspace deletes: a whole emoji, but only the last mark of a letter with
 * several (Thai, Hindi, combining accents). */
function units(text: string) {
	const segmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
	return [...segmenter.segment(text)].flatMap(({ segment }) =>
		/\p{Extended_Pictographic}|\p{Regional_Indicator}|\u20e3/u.test(segment)
			? [segment]
			: Array.from(segment)
	);
}

/** The keys that turn the text already sent into the text the on-screen keyboard now
 * holds. They act at the end of the text, where the remote caret is. */
export function textEdit(previous: string, next: string) {
	const before = units(previous);
	const after = units(next);
	let i = 0;
	while (i < before.length && before[i] === after[i]) i++;
	return { backspaces: before.length - i, text: after.slice(i).join('') };
}
