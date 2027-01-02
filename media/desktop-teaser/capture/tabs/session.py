"""One client with six tabs, as the Mac app is: every machine stays connected, only the one in front
sends video ("v,1"), the others get "v,0". Saves every message with its arrival time, per visit.
  session.py <start, unix time> <plan.json> <out folder>"""
import asyncio, json, os, pickle, sys, time, websockets
start, plan, out = float(sys.argv[1]), json.load(open(sys.argv[2])), sys.argv[3]
os.makedirs(out, exist_ok=True)
visits = [dict(at=a, machine=m, messages=[]) for a, m in plan['switch']]
# The overview: every machine sends video.
visits += [dict(at=plan['grid'], machine=m, messages=[], grid=True) for m in range(1, 7)]
on = {}
async def tab(m, ws):
    async for x in ws:
        now = time.time() - start
        if isinstance(x, str):
            if x.startswith('{"t":"ping"'): await ws.send('po,' + str(json.loads(x)['s']))
            continue
        if x[0] != 1: continue
        await ws.send(f'a,{int.from_bytes(x[2:6], "big")}')
        if m in on: on[m]['messages'].append((now, bytes(x)))
async def main():
    socks = {}
    for m in range(1, 7):
        socks[m] = await websockets.connect(f'ws://127.0.0.1:{6950+m}/ws', max_size=None, compression=None)
        await socks[m].send('v,0')
    jobs = [asyncio.create_task(tab(m, s)) for m, s in socks.items()]
    for v in visits:
        await asyncio.sleep(max(0, start + v['at'] - time.time()))
        if not v.get('grid'):
            for m in on: await socks[m].send('v,0')
            on.clear()
        on[v['machine']] = v; v['sent'] = time.time() - start
        await socks[v['machine']].send('v,1')
    await asyncio.sleep(start + plan['end'] - time.time())
    for j in jobs: j.cancel()
    pickle.dump(visits, open(f'{out}/visits.pkl', 'wb'))
    for v in visits:
        t = [a for a, _ in v['messages']]
        print(v['machine'], v['at'], 'first picture after %.0f ms' % ((t[0] - v['sent']) * 1000), len(t), 'pictures', '%.1f/s' % ((len(t) - 1) / max(t[-1] - t[0], .01)), 'key' if v['messages'][0][1][1] else '')
asyncio.run(main())
