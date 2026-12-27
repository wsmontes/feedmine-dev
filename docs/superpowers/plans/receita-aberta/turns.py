import random
def step(credit,shares,ready,clamp):
    T=sum(shares[l] for l in ready)
    for l in ready: credit[l]=min(clamp,credit[l]+shares[l]/T)
    l=max(ready,key=lambda l:(credit[l],-list(shares).index(l)))
    credit[l]-=1
    return l
def replay(shares,hist,clamp):          # what was published, read back after a relaunch
    c={l:0. for l in shares};T=sum(shares.values())
    for h in hist[-100:]:
        for l in shares:c[l]=min(clamp,c[l]+shares[l]/T)
        if h in c:c[h]=max(-clamp,c[h]-1)
    return c
def run(shares,n,avail=lambda l,t:True,page=24,clamp=1.0,relaunch=True):
    c={l:0. for l in shares};h=[]
    for t in range(n):
        if relaunch and t%page==0:c=replay(shares,h,clamp)
        ready=[l for l in shares if avail(l,t)]
        h.append(step(c,shares,ready,clamp))
    return h
def worst(h,s):
    T=sum(s.values());return max(abs(100*h.count(l)/len(h)-100*s[l]/T) for l in s)
random.seed(1);W=0
sets=[dict(a=45,b=30,c=15,d=10),dict(a=90,b=10),dict(a=97,b=3),dict(a=35,b=15,c=10,d=20,e=20),dict(a=1,b=1,c=1)]
sets+=[{i:random.randint(1,100) for i in range(random.randint(2,12))} for _ in range(3000)]
for s in sets:
    h=run(s,100);w=worst(h,s);W=max(W,w)
    if s in sets[:5]:print(s,round(w,1),''.join(h[:20]))
print('worst of all sets, 100 cards, relaunched every page:',round(W,1))
s=sets[0];h=run(s,200,lambda l,t:not(l=='c' and t<100))
print('c empty for 100: then',{k:h[100:].count(k) for k in s},'longest run of c',max(len(x) for x in ''.join(h[100:]).replace('a',' ').replace('b',' ').replace('d',' ').split()))
