"""What the recordings share: the encoder, the shutter and the way a hand moves."""
import json, math, subprocess, numpy as np
W, H = 2560, 1600

def hand(a, b, p, arc):
    """From one point to another: off quickly, a slight arc, a longer landing. p goes from 0 to 1."""
    p = min(max(p, 0), 1) ** 0.82
    q = p * p * p * (p * (6 * p - 15) + 10)
    s = arc * math.sin(math.pi * q)
    return a[0] + (b[0] - a[0]) * q - (b[1] - a[1]) * s, a[1] + (b[1] - a[1]) * q + (b[0] - a[0]) * s

class Take:
    """A recording at 60 fps, written one frame at a time. However long a frame takes to draw,
    it's a 60th of a second of film."""
    def __init__(self, name):
        self.name, self.path = name, []
        self.encoder = subprocess.Popen(
            ['ffmpeg', '-v', 'error', '-y', '-f', 'rawvideo', '-pix_fmt', 'bgr0', '-s', f'{W}x{H}', '-r', '60', '-i', '-',
             '-vf', 'scale=out_color_matrix=bt709:out_range=tv,format=yuv444p', '-c:v', 'libx264', '-preset', 'ultrafast', '-crf', '6', '-g', '30',
             '-colorspace', 'bt709', '-color_primaries', 'bt709', '-color_trc', 'bt709', f'/rec/out/{name}.mkv'], stdin=subprocess.PIPE)

    def frame(self, views, pointer):
        """The mean of some views, and where the pointer was at the start and in the middle of it."""
        total = sum((np.frombuffer(v, np.uint8).astype(np.uint16) for v in views), np.zeros(W * H * 4, np.uint16))
        self.encoder.stdin.write(((total + len(views) // 2) // len(views)).astype(np.uint8).tobytes())
        self.path += pointer

    def close(self, times):
        self.encoder.stdin.close()
        self.encoder.wait()
        json.dump({'times': times, 'path': self.path}, open(f'/rec/out/{self.name}.json', 'w'))
