mkdir -p cap; rm -f cap/app.mov start; pkill -x Voxl; pkill -f replay.mjs; sleep 1
(nohup node r/replay.mjs r/voxl > replay.log 2>&1 &)
python3 - <<'X'
import json,os,glob
for f in {os.path.expanduser('~/Library/Application Support/Voxl/machines.json'),'/Users/computer/Library/Application Support/Voxl/machines.json'}:
    d=json.load(open(f))
    for k,m in enumerate(d['machines']): m['url']=f'http://127.0.0.1:{7001+k}'
    d['selected']=d['tabs'][0]; json.dump(d,open(f,'w'))
X
defaults write io.tembo.voxl 'NSWindow Frame machine' '200 250 1040 624 0 0 1920 1170 '
open clients/macos/build/voxl.app; sleep 6; ./w; ID=$(./w | head -1 | cut -d' ' -f1)
screencapture -x -o -l$ID cap/first.png; screencapture -x cap/screen.png; sips -Z 1400 cap/screen.png > /dev/null
./rec $ID 18 cap/app.mov > rec.log 2>&1 &
sleep 1; ./keys 5 > keys.log; wait; cat rec.log keys.log replay.log; ls -l cap
