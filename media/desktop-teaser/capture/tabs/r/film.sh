# film.sh <name>: one take of the whole screen
pkill -x Voxl; pkill -f replay.mjs; rm -f start; sleep 1; mkdir -p cap/$1; ./rec 0 0 1440 810 1 cap/$1/desk.mov > /dev/null
(nohup node r/replay.mjs take linux mac windows pi > replay.log 2>&1 &)
python3 - <<'X'
import json,os,uuid
n=[('linux','linux'),('mac','macos'),('windows','windows'),('pi','linux')]; ids=[str(uuid.uuid4()).upper() for _ in n]
for d in {os.path.expanduser('~/Library/Application Support/Voxl'),'/Users/computer/Library/Application Support/Voxl'}:
    os.makedirs(d,exist_ok=True)
    json.dump({'version':1,'machines':[{'id':i,'name':m,'url':f'http://127.0.0.1:{7001+k}','os':o} for k,(i,(m,o)) in enumerate(zip(ids,n))],'tabs':ids,'selected':ids[0]},open(d+'/machines.json','w'))
X
defaults write io.tembo.voxl 'NSWindow Frame machine' '120 84 1043 690 0 0 1440 777 '
open clients/macos/build/voxl.app; sleep 5; ./tools window | tr -d '\n'; echo
ID=$(./tools window | head -1 | cut -d' ' -f1); screencapture -x -l$ID cap/$1/shadow.png; screencapture -x cap/$1/screen.png
./rec 0 0 1440 810 21 cap/$1/film.mov > cap/$1/rec.log 2>&1 &
sleep 0.5; ./tools play 5 $2 $3 $4 $5 > cap/$1/keys.log; wait; cp replay.log cap/$1/; cat cap/$1/rec.log; grep -E 'PUT|zero' replay.log cap/$1/keys.log
