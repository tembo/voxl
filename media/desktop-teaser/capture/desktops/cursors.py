"""The arrows of the two recorded desktops, from their own cursor themes, as PNG."""
import struct, numpy as np
from PIL import Image
for source, out in (('env-gnome/share/icons/Adwaita/cursors/default', 'arrow-gnome'), ('env-kde/share/icons/breeze_cursors/cursors/default', 'arrow-kde')):
    data = open(f'/rec/{source}', 'rb').read()
    entries = [struct.unpack_from('<III', data, 16 + 12 * i) for i in range(struct.unpack_from('<I', data, 12)[0])]
    _, _, at = max((e for e in entries if e[0] == 0xfffd0002), key=lambda e: e[1])
    w, h = struct.unpack_from('<2I', data, at + 16)
    bgra = np.frombuffer(data, np.uint8, w * h * 4, at + 36).reshape(h, w, 4).astype(float)
    alpha = bgra[..., 3:]
    rgb = np.where(alpha > 0, bgra[..., 2::-1] * 255 / np.maximum(alpha, 1), 0)
    Image.fromarray(np.concatenate([rgb, alpha], 2).clip(0, 255).astype(np.uint8)).save(f'/rec/out/{out}.png')
