import subprocess,sys,numpy as np
f,ss,t=sys.argv[1],sys.argv[2],sys.argv[3]
w,h=520,312
p=subprocess.Popen(['ffmpeg','-v','error','-ss',ss,'-t',t,'-i',f,'-vf',f'scale={w}:{h}:flags=neighbor,format=gray','-fps_mode','passthrough','-f','rawvideo','-'],stdout=subprocess.PIPE)
a=np.frombuffer(p.stdout.read(),np.uint8).reshape(-1,h,w)[:,60:,:].astype(int)
ch=[0]+[int((abs(a[i]-a[i-1])>12).sum()>150) for i in range(1,len(a))]
print(len(a),'grabbed;', 'new pictures per second:',[sum(ch[i:i+60]) for i in range(0,len(ch)-30,60)])
np.save(f+'.npy',np.array(ch))
