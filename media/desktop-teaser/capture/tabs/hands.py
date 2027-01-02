# the small things done on the machines while the film runs
import json,os,shutil,subprocess,threading,time
start=float(open('/tmp/tabs/start').read()); E=os.path.realpath('/tmp/tabs/env')+'/bin/'
def at(t): time.sleep(max(0,start+t-time.time()))
def x(n,*a): subprocess.run([E+'xdotool',*map(str,a)],env={**os.environ,'DISPLAY':f':6{n}'})
def drop():
    at(10.12); shutil.copy2('/tmp/tabs/cups.jpg','/tmp/tabs/home/2/Downloads/cups.jpg')
def select():
    at(11.55); a,b=(112,1250),(630,1456); x(5,'mousemove',*a,'mousedown',1)
    for i in range(1,13): at(11.55+i*.025); x(5,'mousemove',int(a[0]+(b[0]-a[0])*i/12),int(a[1]+(b[1]-a[1])*min(1,max(0,(i/12-.35)/.4))))
    x(5,'mouseup',1)
for f in (drop,select): threading.Thread(target=f).start()
