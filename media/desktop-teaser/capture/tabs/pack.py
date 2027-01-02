import pickle, json, sys
d=sys.argv[1]; v=pickle.load(open(d+'/visits.pkl','rb')); o=[]; p=0
with open(d+'/messages.bin','wb') as f:
    for x in v:
        m=[]
        for t,b in x['messages']: f.write(b); m.append([t-x['sent'],p,len(b)]); p+=len(b)
        o.append({'machine':x['machine'],'at':x['at'],'messages':m})
json.dump(o,open(d+'/visits.json','w')); print(p/1e6,'MB')
