# Paints the wallpaper: a sunrise behind fluted glass.
import sys
import numpy as np
from PIL import Image
W,H=(int(sys.argv[1]),int(sys.argv[1])*5//8) if len(sys.argv)>1 else (3200,2000)
y,x=np.mgrid[0:H,0:W].astype(np.float32); A=W/H; u=x/H; v=y/H
hexc=lambda h: np.array([int(h[i:i+2],16) for i in (1,3,5)],np.float32)/255
def ramp(t,stops):
    at=np.array([s[0] for s in stops]); c=np.array([hexc(s[1]) for s in stops])**2.0   # mixed as light
    return np.stack([np.interp(t,at,c[:,i]) for i in range(3)],-1)**.5
n=28; c=(u/A*n)%1-.5                                    # where on its flute, from edge to edge
bent=u+.13*np.sin(c*np.pi)*np.abs(np.sin(c*np.pi))      # each flute bends the light sideways
r=np.hypot((bent-A/2)*.80,(v-1.10)*1.0)+.035*np.sin(2.3*bent+1.2)+.02*np.cos(5*bent)
im=ramp(r,[(.10,'#fff2c9'),(.27,'#ffd06a'),(.42,'#ff9a3d'),(.57,'#ff6a3c'),(.70,'#ff8d78'),(.82,'#f8c4bd'),(.93,'#a9d0fb'),(1.06,'#5ca6fb'),(1.25,'#2478f2'),(1.5,'#1560dc')])
w=1.2/(W/n)
im=im*(1-.13*np.clip(c*2,0,1)**2.2+.05*np.clip(-c*2,0,1)**2)[...,None]     # the flute turns away from the light
im=im+(.13*np.exp(-((c+.455)/.022)**2)*(1-.5*v))[...,None]                   # and catches it on one edge
im=np.clip(im,0,1)+np.random.default_rng(1).normal(0,.004,im.shape[:2])[...,None]
Image.fromarray((np.clip(im,0,1)*255+.5).astype(np.uint8)).save('wallpaper.png')
