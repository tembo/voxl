# Where the dragged file is in each frame: track.py <take> <where the film starts> <out.json>
import sys, subprocess, json
import numpy as np
from PIL import Image
T0,Z,OUT=sys.argv[1:]
# ghost positions, 8.6..9.5s
w,h=2880,1620
p=subprocess.run(['ffmpeg','-v','error','-i',T0+'/film.mov','-vf',f"setpts=PTS-{Z}/TB,fps=60:start_time=0,trim=start_frame=520:end_frame=572,crop=1000:520:1880:380,scale=in_color_matrix=bt709",'-f','rawvideo','-pix_fmt','rgb24','-'],capture_output=True).stdout
f=np.frombuffer(p,np.uint8).reshape(-1,520,1000,3).astype(np.float32)
ref=f[0]
# template: the file's own picture, minus the pointer's half
g=np.array(Image.open('g9.15.png').convert('RGB')).astype(np.float32)[400:,1980:]; T=g[115:190,357:469]; M=np.ones(T.shape[:2],bool); M[25:72,25:62]=0
out={}
for i in range(len(f)):
    best=None
    for step,rng in ((4,None),(1,4)):
        xs=range(0,1000-112,step) if rng is None else range(max(0,best[1]-rng),min(888,best[1]+rng)+1)
        ys=range(60,300,step) if rng is None else range(best[2]-rng,best[2]+rng+1)
        b=None
        for yy in ys:
            for xx in xs:
                q=f[i,yy:yy+75:5,xx:xx+112:5]-T[::5,::5]; m=M[::5,::5]
                # the still one
                if abs(xx+1880-2604)<6 and abs(yy+380-563)<6: continue
                e=np.abs(q)[m].mean()
                if b is None or e<b[0]: b=(e,xx,yy)
        best=b
    out[520+i]=(round((best[1]+1880)/2,1),round((best[2]+380)/2,1),round(float(best[0]),1))
json.dump(out,open(OUT,'w')); print(out)
