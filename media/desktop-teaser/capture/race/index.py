"""Which filmed picture is on screen in every frame of the film, and how many new ones there were in the last second."""
import json, subprocess, numpy as np, os, sys
pts=lambda f: np.array(sorted(float(x.strip(',')) for x in subprocess.check_output(['ffprobe','-v','error','-select_streams','v','-show_entries','packet=pts_time','-of','csv=p=0',f],text=True).split()))
def lay(p, pid, n=660):
    at=lambda t: max(np.searchsorted(p,t+1e-4,side='right')-1,0)
    frames=[int(at(i/60)) for i in range(n)]
    seen=[int(pid[at(i/60)]) for i in range(-60,n)]
    return frames,[sum(a!=b for a,b in zip(seen[i:i+60],seen[i+1:i+61])) for i in range(n)]
g=json.load(open('novnc/log.json'))['start']; p=pts('novnc/take.mkv'); st=float(subprocess.check_output('ffprobe -v error -show_entries format=start_time -of csv=p=0 novnc/take.mkv',shell=True))
p=p-(g if p[0]>1e6 else g-st); k=len(os.listdir('foot/top')); new=np.load('novnc/take.mkv.npy')
p=p-2/60  # The keys went out about two frames late on this side.
top=lay(p,np.cumsum(new)); skip=len(p)-k; top=([n-skip for n in top[0]],top[1]); assert min(top[0])>=0
a=pts('mac/cap/app.mov'); z=float(open('mac/cap/keys.log').readline().split()[1])-float(open('mac/cap/rec.log').readline().split()[1])
assert len(a)==len(os.listdir('foot/app')); app=lay(a-z,np.arange(len(a)))
json.dump({'top':{'frames':top[0],'fps':top[1]},'app':{'frames':app[0],'fps':app[1]}},open('foot/race.json','w'))
print('noVNC',top[1][:540:30]); print('voxl',app[1][:540:30])
