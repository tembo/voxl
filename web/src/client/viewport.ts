/** How far to move something at `y`, `height` tall, to show it between `top` and
 * `bottom`: no farther than needed, and centered if it doesn't fit. */
export function shiftIntoView(
	top: number,
	bottom: number,
	y: number,
	height: number
) {
	if (height > bottom - top) return (top + bottom - height) / 2 - y;
	return Math.max(top - y, Math.min(0, bottom - y - height));
}
