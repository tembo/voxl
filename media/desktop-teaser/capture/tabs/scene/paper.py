# Paints the wallpaper, one soft gradient from blue to peach: paper.py <out.png>
import sys
import numpy as np
from PIL import Image
out=sys.argv[1]; W,H=2880,1800
y,x=np.mgrid[0:H,0:W].astype(np.float32); u=x/W; v=y/H
hexc=lambda h: np.array([int(h[i:i+2],16) for i in (1,3,5)],np.float32)/255
def ramp(t,stops):
    at=[s[0] for s in stops]; c=np.array([hexc(s[1]) for s in stops])**2.2
    return np.stack([np.interp(t,at,c[:,i]) for i in range(3)],-1)**(1/2.2)
t=v*.85+.16*(u-.5)+.05*np.sin(u*3.1+.6)
im=ramp(t,[(0,'#4d9bf5'),(.3,'#86bdfa'),(.55,'#c3dbf6'),(.74,'#f7d3bd'),(.95,'#ffae82')])
im=im+np.random.default_rng(1).normal(0,.005,im.shape[:2])[...,None]
Image.fromarray((np.clip(im,0,1)*255+.5).astype(np.uint8)).save(out)
