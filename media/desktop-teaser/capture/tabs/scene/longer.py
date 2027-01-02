# Windows' first lines, for longer than they were recorded: the same screen, with the game from a later
# visit. longer.py <first visit> <later visit> <out folder>
import glob, os, sys
from PIL import Image
a, b, out = sys.argv[1:]; os.makedirs(out, exist_ok=True); first, later = sorted(glob.glob(a + '/*')), sorted(glob.glob(b + '/*'))
# 1.25 s of typing, then half a second of the finished line.
for k, (i, j) in enumerate([(i, 57 + i) for i in range(75)] + [(74, 18 + i) for i in range(30)]):
    p = Image.open(first[i]); box = (862, 372, 1680, 1006); p.paste(Image.open(later[j]).crop(box), box[:2]); p.save(f'{out}/{k + 1:04d}.jpg', quality=96, subsampling=0)
