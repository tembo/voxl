# film.sh <name>: one take
pkill -x Voxl; pkill -f replay.mjs; rm -f start; sleep 1
(nohup node r/replay.mjs r/take > replay.log 2>&1 &)
python3 - <<'X'
import json,os,uuid
n=['home','work','server','arcade','studio','lab']; ids=[str(uuid.uuid4()).upper() for _ in n]
for d in {os.path.expanduser('~/Library/Application Support/Voxl'),'/Users/computer/Library/Application Support/Voxl'}:
    os.makedirs(d,exist_ok=True)
    json.dump({'version':1,'machines':[{'id':i,'name':m,'url':f'http://127.0.0.1:{7001+k}','os':'linux'} for k,(i,m) in enumerate(zip(ids,n))],'tabs':ids,'selected':ids[0]},open(d+'/machines.json','w'))
X
defaults write io.tembo.voxl 'NSWindow Frame machine' '420 130 900 1129 0 0 1920 1410 '
open clients/macos/build/voxl.app; sleep 5; ./tools window | tr -d '\n'; echo
mkdir -p cap/$1; ID=$(./tools window | head -1 | cut -d' ' -f1); screencapture -x -l$ID cap/$1/shadow.png; screencapture -x cap/$1/screen.png; sips -Z 1400 cap/$1/screen.png > /dev/null
./rec 400 158 940 1175 21 cap/$1/film.mov > cap/$1/rec.log 2>&1 &
sleep 0.5; ./tools play 5 1420 868 > cap/$1/keys.log; wait; cp replay.log cap/$1/; cat cap/$1/rec.log; grep -E 'PUT|zero' replay.log cap/$1/keys.log
