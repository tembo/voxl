# Cuts the menu bar, the Dock's icons and the file out of the recording: assets.py <out folder>/
import sys
import numpy as np
from PIL import Image
O=sys.argv[1]; import os; os.makedirs(O,exist_ok=True)
film=np.array(Image.open('g0.5.png').convert('RGB')).astype(float); desk=np.array(Image.open('desk.png').convert('RGB')).astype(float)
def white(a):   # white marks on a smooth sky: how much white is in each pixel
    r=a[...,0]; bg=np.median(r,axis=1,keepdims=True); al=np.clip((r-bg-6)/(249-bg),0,1)
    return Image.fromarray(np.dstack([np.full(al.shape+(3,),255.),al*255]).astype(np.uint8))
white(film[8:52,30:650]).save(O+'menu.png')                      # apple voxl Machine Edit View Window
# icons
def crop(a,cx,cy,n=100): return Image.fromarray(a[cy-n//2:cy+n//2,cx-n//2:cx+n//2].astype(np.uint8))
k={'finder':0,'safari':2,'messages':3,'calendar':9,'notes':12,'music':14}
for i,(n,j) in enumerate(k.items()): im=crop(desk,round(302.7+103.85*j),1542); im.save(f'ic_{n}.png')
vx=crop(film,1980+round(261*1.5158),1460+round((93-40)*1.5158)); vx.save('ic_voxl.png')
from PIL import ImageDraw
def rounded(im,r):
    m=Image.new('L',(im.width*4,im.height*4),0); ImageDraw.Draw(m).rounded_rectangle((0,0,im.width*4-1,im.height*4-1),r*4,fill=255); im=im.convert('RGBA'); im.putalpha(m.resize(im.size,Image.LANCZOS)); return im
white(film[8:52,2390:2590]).crop((0,0,184,44)).save(O+'status.png')
r=white(desk[8:52,2460:2860]); r.crop((270,0,341,44)).save(O+'clock.png')
for n in ('finder','safari','messages','music','notes'): Image.open(f'ic_{n}.png').crop((11,11,89,89)).save(O+n+'.png')
Image.open('scene/tembo.png').save(O+'tembo.png')                # Tembo's own app icon, which wasn't in that Dock
Image.open('ic_voxl.png').crop((12,13,89,90)).save(O+'voxl.png')
g=Image.open('g9.15.png').convert('RGB')
rounded(g.crop((2604,563,2716,638)),7).save(O+'file.png')
l=g.crop((2331,628,2453,661)); rounded(l,9).save(O+'label-selected.png')
a=np.array(l).astype(float)[...,0]; a[:,:9]=a[:,-9:]=0; a[:3]=a[-3:]=0; al=np.clip((a-60)/190,0,1)*255; Image.fromarray(np.dstack([np.full(al.shape+(3,),255.),al]).astype(np.uint8)).save(O+'label.png')
Image.open('wallpaper.png').convert('RGB').save(O+'wallpaper.jpg',quality=94,subsampling=0)
