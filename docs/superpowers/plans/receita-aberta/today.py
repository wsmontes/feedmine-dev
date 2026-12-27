# How much of a feed is the topic asked for, today (top 5% by multiplier, at least 200) and with odds exp(b*w)?
import re,glob,html,math,collections
R='/Users/wagnermontes/Documents/GitHub/feedmine/feedmine/Resources/Feeds'
S=[]
for f in glob.glob(R+'/**/*.opml',recursive=True):
    for m in re.finditer(r'<outline [^>]*xmlUrl=[^>]*>',open(f,errors='ignore').read()):
        a={k:html.unescape(v) for k,v in re.findall(r' (\w+)="([^"]*)"',m.group())}
        S.append((a['feedmineTopic'],a['language'].split('-')[0],int(a.get('feedmineQualityScore') or 70),a.get('feedmineDefaultEnabled')!='false',a['feedmineMediaKind']))
for lang in('en','pt'):
    P=[s for s in S if s[1]==lang and s[3]]
    for topics in(['Technology & Science'],['Food & Drink'],['Arts & Culture','Nature & Animals']):
        mult=lambda s:(math.exp(1.5*.25*.19*(1-.55*.42)) if s[0] in topics else 1)*(.9+s[2]/500)
        r=sorted((mult(s) for s in S if s[3]),reverse=True);bar=r[int(len(r)*.05)]
        best=[s for s in P if mult(s)>bar]
        if len(best)<200:best=sorted(P,key=mult,reverse=True)[:200]
        today=sum(s[0] in topics for s in best)/len(best)
        out=[]
        for b in(2,3,4,5,6):
            beta=b*(1-.55)+.2*.55
            w=[math.exp(beta*1.5*(s[0] in topics)) for s in P]
            out.append(f'{b}:{sum(x for x,s in zip(w,P) if s[0] in topics)/sum(w):.0%}')
        print(lang,topics,'pool',f'{sum(s[0] in topics for s in P)/len(P):.0%}','today',f'{today:.0%}',len(best),'new',' '.join(out))
