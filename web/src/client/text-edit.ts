/** The keys that turn the text already sent into the text the on-screen keyboard now
 * holds. They act at the end of the text, where the remote caret is. */
export function textEdit(previous: string, next: string) {
	const segmenter = new Intl.Segmenter(undefined, { granularity: 'grapheme' });
	const before = [...segmenter.segment(previous)].map(({ segment }) => segment);
	const after = [...segmenter.segment(next)].map(({ segment }) => segment);
	let i = 0;
	while (i < before.length && before[i] === after[i]) i++;
	return { backspaces: before.length - i, text: after.slice(i).join('') };
}
