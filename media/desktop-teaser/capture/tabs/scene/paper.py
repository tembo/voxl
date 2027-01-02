# Paints the wallpaper: folds of cloth, each over the last.
import numpy as np
from PIL import Image
from scipy.ndimage import gaussian_filter
W,H=2880,1800; S=1
y,x=np.mgrid[0:H,0:W].astype(np.float32); u=x/W; v=y/H
hexc=lambda h: np.array([int(h[i:i+2],16) for i in (1,3,5)],np.float32)/255
def ramp(t,cs):
    t=np.clip(t,0,1)*(len(cs)-1); i=np.minimum(t.astype(int),len(cs)-2); f=(t-i)[...,None]; c=np.array([hexc(c) for c in cs]); return c[i]*(1-f)+c[i+1]*f
img=ramp(v*1.25+0.10*u,['#8fc3ee','#bcdcf3','#f3e6da','#ffd3b4'])
# folds of cloth: each lies over the last, lit along its edge, with a soft shadow under it
folds=[
 (0.40,0.13,0.9,0.3,['#dcecf6','#a9d0ee','#6fb0e6'],0.10),
 (0.55,0.14,0.85,1.5,['#fff1e3','#ffcfa8','#ff9f7a'],0.05),
 (0.69,0.12,0.95,2.7,['#ffe3cf','#ff9a76','#f4685c'],0.02),
 (0.83,0.11,0.8,3.9,['#d6ecfa','#73b4ea','#2f7fd6'],0.0),
 (0.97,0.08,0.9,5.2,['#a8d3f4','#3f8fe0','#1d5fbe'],0.0)]
for base,amp,freq,ph,cs,_ in folds:
    edge=base+amp*np.sin(2*np.pi*freq*u+ph)+0.035*np.sin(2*np.pi*freq*2.1*u+ph*1.7)-0.10*(u-0.5)
    d=(v-edge)*H                                  # pixels below the edge
    slope=np.gradient(edge[0])*W/H; n=1/np.sqrt(1+(slope*H/W)**2); d=d*n
    sh=(np.exp(-np.maximum(-d,0)/110)*(d<0))[...,None]; img=img*(1-sh*np.array([.17,.12,.07],np.float32))
    t=np.clip(d/(0.42*H),0,1)**0.8
    col=ramp(t+0.10*np.sin(2*np.pi*(u*0.8+ph)),cs)
    col=col+ (0.07*np.exp(-np.maximum(d,0)/60)+0.05*np.exp(-np.maximum(d,0)/5))[...,None]
    a=np.clip(d+0.5,0,1)[...,None]
    img=img*(1-a)+col*a
img=np.clip(img,0,1); img+=np.random.default_rng(1).normal(0,0.0035,img.shape[:2])[...,None]
Image.fromarray((np.clip(img,0,1)*255+.5).astype(np.uint8)).save('wallpaper.png')
