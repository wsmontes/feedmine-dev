# A lane whose only source just spoke sits one turn out. Does it keep earning meanwhile?
from turns import replay
def run(shares,single,earns,n=100):
    c={l:0. for l in shares};h=[]
    for t in range(n):
        if t%24==0:c=replay(shares,h,1.)
        free=[l for l in shares if not(l in single and h and h[-1]==l)] or list(shares)
        earning=list(shares) if earns else free
        T=sum(shares[l] for l in earning)
        for l in earning:c[l]=min(1.,c[l]+shares[l]/T)
        l=max(free,key=lambda l:c[l]);c[l]-=1;h.append(l)
    return {l:h.count(l) for l in shares}
for s in(dict(a=35,b=20,c=20,d=15,e=10),dict(a=48,b=52),dict(a=70,b=30)):
    for e in(False,True):print(s,'a = one source; earns while waiting:',e,run(s,{'a'},e))
