# The pictures in a recorded visit, as jpg: pics.py <take> <machine> <visit index> <out> <from> <frames>
import sys,json,subprocess,os,glob,shutil
take,m,v,out,start,n=sys.argv[1],sys.argv[2],int(sys.argv[3]),sys.argv[4],float(sys.argv[5]),int(sys.argv[6])
j=json.load(open(f'{take}/{m}.json')); b=open(f'{take}/{m}.bin','rb').read(); vis=j['visits'][v]
raw=b''; at=[]
for t,p,l in vis['messages']:
    d=b[p:p+l]; i=d.index(b'\0\0\0\1'); raw+=d[i:]; at.append(vis['at']+t)
os.makedirs(out,exist_ok=True); [os.remove(f) for f in glob.glob(out+'/*')]; os.makedirs(out+'.p',exist_ok=True)
r=subprocess.run(['ffmpeg','-v','error','-f','h264','-i','-','-fps_mode','passthrough','-vf','scale=in_color_matrix=bt709:out_color_matrix=bt601:out_range=pc:flags=accurate_rnd,format=yuvj444p','-q:v','2',out+'.p/%04d.jpg'],input=raw,capture_output=True); print(r.stderr.decode()[:300])
got=len(glob.glob(out+'.p/*')); print(m,len(at),'messages',got,'pictures',vis['at'],at[0],at[-1])
for k in range(n):
    i=max([q for q,t in enumerate(at) if t<=start+k/60+1e-3] or [0]); shutil.copy(out+f'.p/{min(i,got-1)+1:04d}.jpg',f'{out}/{k+1:04d}.jpg')
shutil.rmtree(out+'.p')
