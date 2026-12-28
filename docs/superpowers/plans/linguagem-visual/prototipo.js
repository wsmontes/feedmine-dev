{
const $=(s,r=document)=>r.querySelector(s),esc=s=>String(s??'').replace(/[&<>"]/g,c=>({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;'}[c]));
const im=(d,k='m',c='',st='')=>d[k]?`<img class="${c}" style="${st}" src="${IMG[d[k]]}" alt="">`:'';
const PAL=['#a83227','#24486b','#2f5d3a','#5b3f7c','#0f6a70','#1f242e'],hash=s=>[...s].reduce((h,c)=>(h*31+c.charCodeAt(0))>>>0,7);
const st2=c=>`--g:${c[0]};--f:${c[1]}`,own=d=>d.c||[PAL[hash(d.s)%PAL.length],'#fff'];
const nice=t=>{t=t.replace(/(\s+#[\p{L}\d]+)+$/u,x=>/#\d/.test(x)?x:'');const L=t.replace(/[^\p{L}]/gu,'');return L.length>3&&L==L.toUpperCase()?t.split(' ').map((w,i)=>/^\(/.test(w)||!w?w:i&&/^(E|DE|DA|DO|DAS|DOS)$/.test(w)?w.toLowerCase():w[0]+w.slice(1).toLowerCase()).join(' '):t};
const T=d=>esc(nice(d.t)),lw=t=>Math.max(...nice(t).split(/\s+/).map(x=>x.length)),fs=(t,b,w,k=.58)=>Math.min(b,Math.floor(w/(lw(t)*k)));
/* corpo do título conforme o comprimento, sempre menor que a imagem ao lado */
const sz=(d,a,w,k)=>fs(d.t,d.t.length>90?a*.68:d.t.length>60?a*.8:d.t.length>36?a*.9:a,w,k);
const mins=n=>n<60?n+' min':Math.floor(n/60)+'h'+(n%60?String(n%60).padStart(2,'0'):'');
const A=d=>d.k=='audio',X=d=>d.k=='texto',V=d=>d.k=='video',Sh=d=>d.k=='short',ar=d=>d.w/d.h;
const O=d=>d.j=='original',limpa=d=>O(d)&&d.tx<.03,marca=d=>d.j=='marca',sem=d=>d.j=='sem'||d.j=='ruim',peq=d=>d.j=='pequena'||d.j=='desenho';
const mk=d=>`<p class="mk"><b>${esc(d.s)}</b>${A(d)?`<span class="pl">${d.du?mins(d.du):'Ouvir'}</span>`:X(d)?'':`<span class="pl">Vídeo</span>`}</p>`;
const h=(d,px,x='')=>`<h3 style="font-size:${Math.round(px)}px;${x}">${T(d)}</h3>`;
const face=(d,y0,y1)=>(d.fc||[]).some(f=>f[1]<y1&&f[1]+f[3]>y0);
const lt=(d,y0,y1)=>(d.ty||[]).some(b=>b[0]<y1&&b[1]>y0);
const EX='A cidade ainda dormia quando abri a janela. Primeiro veio o cheiro do pão, depois o barulho de uma bicicleta que ninguém via. Fiquei ali, sem pressa, contando as luzes que se apagavam do outro lado da rua. Há dias em que o mundo parece esperar por alguém que comece a frase.';
const same=1,row=d=>`<li>${T(d)}${d.du?` <span>${mins(d.du)}</span>`:''}</li>`;
/* lo: 3 abre, 2 meia página, 1 respiro. im: a imagem própria comanda. pq: por que esta forma existe */
const F=[
{id:'Título por trás',n:1,lo:3,im:1,ex:'O assunto passa na frente do título',pq:'há um assunto nítido, com espaço liso acima dele',ok:d=>limpa(d)&&d.x&&d.w>=640&&d.t.length<=50&&d.st<38&&d.calm[0]<15&&d.top>.05&&d.top<.6&&d.ed[0]<.06&&d.cov>.09&&d.cov<.66&&!lt(d,0,Math.max(.3,d.top)),sc:97,h:([d])=>`<div class="beh" data-beh="${d.top}"><div class="t">${mk(d)}${h(d,sz(d,40,336,.55),'line-height:1')}</div><div class="ph">${im(d)}${im(d,'x','cut')}</div></div>`,st:d=>st2(d.ct)},
{id:'Texto em volta',n:1,lo:2,im:1,ex:'As linhas contornam o objeto',pq:'o objeto está inteiro na foto e pode ser recortado',ok:d=>limpa(d)&&d.o&&d.n1==1&&d.cov>.1&&d.n>700&&d.t.length<80,sc:93,h:([d],i)=>`<div class="p" style="padding-block:24px">${h(d,sz(d,31,336))}<div style="height:12px"></div>${`<img class="wrp" src="${IMG[d.o]}" alt="" style="float:right;aspect-ratio:${d.ow};shape-outside:url(${IMG[d.o]})">`}<p class="bd">${EX}</p><div style="clear:both"></div>${mk(d)}</div>`},
{id:'Página inteira',n:1,lo:3,im:1,ex:'Foto em pé ocupa a tela, título na parte calma',pq:'a foto é em pé, grande e sem texto dentro',ok:d=>limpa(d)&&!Sh(d)&&ar(d)<.9&&d.w>=850,sc:88,h:([d])=>{const top=d.calm[0]<d.calm[1]&&!face(d,0,.3),c=top?d.ct:d.cb;return`<div class="ov ${top?'up':''}" style="--g:${c[0]};--f:${c[1]}">${im(d)}<div class="tx">${top?mk(d):''}${h(d,sz(d,33,330))}${top?'':mk(d)}</div></div>`}},
{id:'Foto que vira página',n:1,lo:3,im:1,ex:'A foto escorre para o fundo do título',pq:'a borda de baixo é calma e empresta a cor para a página',ok:d=>limpa(d)&&!Sh(d)&&ar(d)>=.9&&d.w>=950&&!face(d,.76,1)&&!lt(d,.7,1),sc:80,h:([d])=>`<div class="dis">${im(d)}<div class="p">${h(d,sz(d,31,336))}${mk(d)}</div></div>`,st:d=>st2(d.cb)},
{id:'Mordida',n:1,lo:3,im:1,ex:'O papel do título avança sobre a foto',pq:'o canto de baixo da foto está livre',ok:d=>limpa(d)&&!Sh(d)&&ar(d)>=.75&&d.w>=640&&!(d.fc||[]).some(f=>f[1]+f[3]>.8&&f[0]<.75),sc:77,h:([d])=>`${im(d)}<div class="bite">${h(d,sz(d,27,290))}${mk(d)}</div>`},
{id:'Coluna alta',n:1,lo:2,im:1,ex:'Foto em pé ao lado do título',pq:'a foto em pé divide a largura sem ser cortada',ok:d=>O(d)&&!Sh(d)&&ar(d)<.9&&d.tx<.06,sc:76,h:([d],i)=>`<div class="col ${i%2?'r':''}">${im(d)}<div>${h(d,sz(d,25,132,.56))}${mk(d)}</div></div>`},
{id:'Objeto na mesa',n:1,lo:2,im:1,ex:'Capa de livro ou cartaz inteiro, na cor dele',pq:'a imagem já é uma peça gráfica; cortar estragaria',ok:d=>O(d)&&X(d)&&ar(d)<.9&&d.tx>=.03,sc:82,h:([d])=>`<div class="p" style="padding-block:30px 26px">${im(d,'m','obj')}${h(d,sz(d,24,336),'margin-top:24px')}${mk(d)}</div>`,st:d=>st2(d.c)},
{id:'Detalhe',n:1,lo:3,im:1,ex:'Um pedaço de perto, com a foto inteira ao lado',pq:'há resolução de sobra para chegar perto',ok:d=>limpa(d)&&X(d)&&d.w>=1500&&d.sal&&d.sal[2]*d.sal[3]<.5&&!d.fc.length,sc:81,h:([d])=>{const[x,y,w,hh]=d.sal,cx=x+w/2,cy=y+hh/2;return`<div class="zo"><img src="${IMG[d.m]}" alt="" style="transform-origin:${(cx*100).toFixed(0)}% ${(cy*100).toFixed(0)}%"></div><div class="p" style="display:grid;grid-template-columns:${ar(d)<1?92:138}px 1fr;gap:16px;padding-top:14px">${im(d)}<div>${h(d,sz(d,23,180))}${mk(d)}</div></div>`}},
{id:'Ensaio',n:3,lo:3,im:1,same,ex:'Três fotos da mesma fonte, cada uma na sua proporção',pq:'a mesma fonte trouxe três fotos boas',ok:d=>limpa(d)&&!V(d)&&!Sh(d)&&d.w>=640,sc:94,h:L=>{const S=[...L].sort((a,b)=>ar(b)-ar(a)),[a,b,c]=S,k=ar(b)/(ar(b)+ar(c))*100;return`<div class="p" style="padding:20px 18px 8px">${mk({...L[0],k:'texto'})}</div>${im(a)}<div style="display:grid;grid-template-columns:${k.toFixed(1)}% 1fr;gap:4px;margin-top:4px">${im(b)}${im(c)}</div><ol class="cap">${S.map((d,i)=>`<li><b>${['No alto','À esquerda','À direita'][i]}</b>${T(d)}</li>`).join('')}</ol>`}},
{id:'Díptico',n:2,lo:3,im:1,same,ex:'Duas imagens da mesma fonte, lado a lado',pq:'a mesma fonte trouxe duas imagens que conversam',ok:d=>O(d)&&!Sh(d)&&!V(d)&&d.w>=850&&ar(d)<=1.1&&d.tx<.2,all:([a,b])=>Math.abs(ar(a)-ar(b))<.12,sc:84,h:L=>`<div class="two" style="gap:4px">${L.map(d=>im(d)).join('')}</div><div class="p two" style="padding-top:14px">${L.map(d=>`<div>${h(d,sz(d,20,160))}${mk(d)}</div>`).join('')}</div>`},
{id:'Foto plena',n:1,lo:2,im:1,ex:'A foto inteira, de borda a borda, com uma legenda',pq:'a foto fala sozinha e pede só uma legenda',ok:d=>limpa(d)&&!Sh(d)&&ar(d)>=.9,sc:66,h:([d])=>`${im(d)}<div class="p" style="padding-block:13px 24px">${h(d,sz(d,22,336))}${mk(d)}</div>`},
{id:'Foto com margem',n:1,lo:2,im:1,ex:'A foto respira no papel, com o título antes',pq:'a foto é boa e a página anterior já foi até a borda',ok:d=>O(d)&&X(d)&&ar(d)>=.75,sc:60,h:([d])=>`<div class="p">${h(d,sz(d,27,336),'margin-bottom:14px')}${im(d)}${mk(d)}</div>`},
{id:'Cinema',n:1,lo:3,im:1,ex:'A capa do vídeo de borda a borda, no escuro',pq:'é vídeo com capa própria em alta',ok:d=>V(d)&&O(d),sc:74,h:([d])=>`<div style="padding-top:22px">${im(d)}</div><div class="p" style="padding-top:14px">${h(d,d.tin>=.5?18:sz(d,25,336))}${mk(d)}</div>`,st:()=>'--g:#000;--f:#fff'},
{id:'Tira de quadros',n:1,lo:3,im:1,ex:'A capa e três momentos reais do vídeo',pq:'o vídeo trouxe três quadros além da capa',ok:d=>V(d)&&O(d)&&d.f1&&d.f2&&d.f3,sc:79,h:([d])=>`${im(d)}<div class="strip">${['f1','f2','f3'].map(k=>im(d,k)).join('')}</div><div class="p" style="padding-top:14px">${h(d,d.tin>=.5?18:sz(d,24,336))}${mk(d)}</div>`,st:()=>'--g:#000;--f:#fff'},
{id:'Cartaz vertical',n:1,lo:3,im:1,ex:'O vídeo curto ocupa a tela em pé',pq:'o vídeo curto trouxe o pôster em pé, em alta',ok:d=>Sh(d)&&O(d),sc:80,h:([d])=>`<div class="ov" style="--g:#000;--f:#fff">${im(d)}<div class="tx">${h(d,sz(d,26,330))}${mk(d)}</div></div>`},
{id:'Escada',n:3,lo:3,im:1,ex:'Três vídeos curtos em degraus',pq:'chegaram três vídeos curtos perto um do outro',ok:d=>Sh(d)&&O(d),sc:90,h:L=>`<div class="stairs">${L.map((d,i)=>`<div style="padding-top:${i*34}px">${im(d)}<p>${T(d)}</p>${mk(d)}</div>`).join('')}</div>`,st:()=>'--g:#000;--f:#fff'},
{id:'Capa do episódio',n:1,lo:3,im:1,ex:'A arte feita para aquele episódio, inteira',pq:'a arte é deste episódio e já traz texto; não se escreve por cima',ok:d=>A(d)&&O(d)&&d.tx>=.03,sc:76,h:([d])=>`${im(d)}<div class="p" style="padding-block:14px 24px">${h(d,d.tin>=.5?18:sz(d,24,336))}${mk(d)}</div>`,st:d=>st2(d.c)},
{id:'Vitrine',n:4,lo:3,im:1,same,ex:'Quatro artes do mesmo programa',pq:'cada episódio tem arte própria e juntas formam uma série',ok:d=>A(d)&&O(d)&&d.tx>=.03,sc:91,h:L=>`<div class="mosaic">${L.map(d=>im(d,'m','sq')).join('')}</div><div class="p" style="padding-block:14px 24px"><h3 style="font-size:23px;margin-bottom:10px">${esc(L[0].s)}</h3><ul class="ls">${L.map(row).join('')}</ul></div>`,st:d=>st2(d.c)},
{id:'Série',n:3,lo:2,same,ex:'Uma capa pequena e os títulos dos episódios',pq:'a capa é igual em todos; ela identifica, os títulos contam',ok:d=>A(d)&&marca(d),sc:80,h:L=>`<div class="p"><div style="display:grid;grid-template-columns:64px 1fr;gap:13px;align-items:center;margin-bottom:6px">${im(L[0])}<b style="font-size:16px">${esc(L[0].s)}</b></div>${L.map(d=>`<div class="ep">${h(d,Math.min(24,sz(d,24,336)))}<span class="pl">${d.du?mins(d.du):'Ouvir'}</span></div>`).join('')}</div>`,st:d=>st2(d.c)},
{id:'Prateleira',n:3,lo:2,ex:'Três programas diferentes, um episódio de cada',pq:'são três capas repetidas; juntas viram variedade',ok:d=>A(d)&&marca(d),all:L=>new Set(L.map(d=>d.s)).size==3,sc:77,h:L=>`<div class="p"><div class="shelf">${L.map(d=>im(d,'m','sq')).join('')}</div><div class="three">${L.map(d=>`<div><b>${T(d)}</b><span class="pl">${d.du?mins(d.du):'Ouvir'}</span></div>`).join('')}</div></div>`},
{id:'Voz',n:1,lo:2,ex:'O título fala mais alto que a capa repetida',pq:'a capa é sempre a mesma, então o título assume',ok:d=>A(d)&&marca(d)&&(d.gem||d.t.length>18)&&d.t.length<(d.gem?130:76),sc:63,h:([d])=>`<div class="p" style="padding-block:28px 24px">${h(d,sz(d,37,336),'line-height:1.02')}<div style="display:grid;grid-template-columns:48px 1fr;gap:12px;align-items:center;margin-top:18px">${im(d)}${mk(d)}</div></div>`,st:d=>st2(d.c)},
{id:'Faixa',n:1,lo:1,ex:'Uma linha de áudio para respirar',pq:'a capa é repetida e o ritmo pede algo leve',ok:d=>A(d)&&!O(d),sc:56,h:([d])=>`<div class="p" style="padding-block:15px;display:grid;grid-template-columns:${d.m?'64px ':''}1fr;gap:14px;align-items:center">${im(d)}<div>${h(d,18)}${mk(d)}</div></div>`,st:d=>st2(own(d))},
{id:'Leitura',n:1,lo:2,ex:'Texto longo sem imagem começa a ser lido ali mesmo',pq:'não há imagem e o texto é longo',ok:d=>X(d)&&sem(d)&&d.n>1500,sc:70,h:([d])=>`<div class="p" style="padding-block:28px">${h(d,sz(d,38,336),'line-height:1.02;margin-bottom:14px')}<p class="letter">${EX}</p>${mk(d)}</div>`},
{id:'Manchete',n:1,lo:2,ex:'Sem imagem, a letra faz o papel dela',pq:'não veio imagem; é a vez da tipografia',ok:d=>X(d)&&sem(d)&&(d.gem||d.t.length>14)&&d.t.length<(d.gem?160:90),sc:65,h:([d])=>`<div class="p" style="padding-block:30px 26px">${h(d,sz(d,46,336),'line-height:1')}${mk(d)}</div>`,st:d=>st2([PAL[hash(d.s)%PAL.length],'#fff'])},
{id:'Poema',n:4,lo:2,same,ex:'Títulos curtíssimos da mesma fonte',pq:'são quatro títulos curtos, sem imagem',ok:d=>X(d)&&sem(d)&&d.t.length<26,sc:88,h:L=>`<div class="p" style="padding-block:28px">${L.map((d,i)=>h(d,34,`font-weight:${i%2?400:800};text-align:${i%2?'right':'left'};margin-bottom:12px`)).join('')}${mk(L[0])}</div>`},
{id:'Notas',n:3,lo:1,ex:'Histórias sem imagem, juntas e curtas',pq:'três histórias sem imagem rendem mais juntas',ok:d=>X(d)&&sem(d),sc:67,h:L=>`<div class="p">${L.map(d=>`<div class="ep">${h(d,20)}${mk(d)}</div>`).join('')}</div>`},
{id:'Par pequeno',n:2,lo:2,im:1,ex:'Duas imagens pequenas dividem a largura',pq:'ampliadas ficariam ruins; em metade da largura ficam nítidas',ok:d=>X(d)&&peq(d)&&d.w>=240,all:([a,b])=>Math.abs(ar(a)-ar(b))<.35,sc:72,h:L=>`<div class="p two">${L.map(d=>`<div>${im(d,'m','mul')}${h(d,sz(d,19,155),'margin-top:9px')}${mk(d)}</div>`).join('')}</div>`},
{id:'Selo',n:1,lo:1,ex:'Imagem fraca fica pequena; o título conduz',pq:'a imagem não aguenta crescer',ok:d=>X(d)&&(peq(d)||d.j=='ruim'),sc:58,h:([d])=>`<div class="p" style="display:grid;grid-template-columns:112px 1fr;gap:16px;align-items:start">${im(d,'m','mul')}<div>${h(d,sz(d,23,208))}${mk(d)}</div></div>`},
{id:'Título e miniatura',n:1,lo:2,ex:'História em destaque com imagem fraca',pq:'a curadoria destacou a história, mas a imagem não aguenta crescer',ok:d=>d.gem&&!O(d)&&!marca(d)&&!!d.m,sc:62,h:([d])=>`<div class="p" style="padding-block:26px">${h(d,sz(d,35,336),'line-height:1.03;margin-bottom:16px')}${im(d,'m','mul','width:44%')}${mk(d)}</div>`},
{id:'Reserva',n:1,lo:2,ex:'Garante que nada fique sem lugar',pq:'as formas que serviam para ela acabaram de ser usadas',ok:()=>true,sc:20,h:([d])=>`<div class="p">${im(d)}${h(d,22,'margin-top:10px')}${mk(d)}</div>`}];
/* recorte: enquadra rosto ou assunto na proporção pedida */
/* imagem com texto dentro nunca é cortada */
const cut=(d,r,z=1,x='')=>{if(d.tx>=.03&&z!='rosto')return`<div class="int" style="${x.replace(/aspect-ratio:[\d.]+|clip-path:.*/,'')}">${im(d)}</div>`;const a=ar(d),mx=Math.min(1,r/a),f=[...(d.fc||[])].sort((p,q)=>q[2]*q[3]-p[2]*p[3])[0],b=f||d.sal||[.25,.25,.5,.5];
 const fw=z=='rosto'&&f?Math.min(mx,Math.max(f[2]/.42,300/d.w,.22)):mx/(z>1?z:1),fh=fw*a/r,cl=(v,m)=>Math.max(0,Math.min(m,v)),X0=cl(b[0]+b[2]/2-fw/2,1-fw),Y0=cl(b[1]+b[3]/2-fh*(f?.45:.5),1-fh);
 return`<div class="cut2" data-src="1" style="aspect-ratio:${r};${x}"><img src="${IMG[d.m]}" alt="" style="width:${(100/fw).toFixed(1)}%;left:${(-X0/fw*100).toFixed(1)}%;top:${(-Y0/fh*100).toFixed(1)}%"></div>`};
const any=(d,r,x='')=>(marca(d)||peq(d))&&(d.tx<.03||Math.abs(ar(d)-1)<.12&&r==1)?im(d,'m','sq',x):cut(d,r,1,x);
/* junta do mesmo assunto, uma fonte de cada vez enquanto houver */
const pick=(C,n,ok=()=>1,mxs=2)=>{const o=[],c={};for(let r=1;r<=mxs&&o.length<n;r++)for(const d of C)if(o.length<n&&!o.includes(d)&&(c[d.s]||0)<r&&ok(d)){o.push(d);c[d.s]=(c[d.s]||0)+1}return o.length==n?o:null};
const foto=d=>O(d)&&d.w>=560,cap=(d,p=17)=>`${h(d,p)}${mk(d)}`,curto=d=>d.t.length<95;
const NT={history:'História',arts:'Artes',science:'Ciência',stories:'Boas histórias',news:'Notícia',music:'Música',books:'Livros',technology:'Tecnologia',ideas:'Ideias',humour:'Humor',money:'Dinheiro',food:'Comida',nature:'Natureza',sport:'Esporte',people:'Gente',outdoors:'Viagem',film:'Cinema',games:'Jogos'};
const TF=[
{th:'news',id:'Primeira página',n:5,ex:'Uma foto abre, quatro manchetes acompanham. É onde o leitor quer passar os olhos.',pick:C=>{const a=C.find(d=>limpa(d)&&ar(d)>1&&!Sh(d));if(!a)return;const r=pick(C.filter(d=>d!=a&&d.s!=a.s&&curto(d)),4);return r&&[a,...r]},h:L=>`${cut(L[0],1.75)}<div class="p" style="padding-block:14px 24px">${h(L[0],sz(L[0],29,336))}${mk(L[0])}<div class="news">${L.slice(1).map(d=>`<div>${cap(d,17)}</div>`).join('')}</div></div>`},
{th:'food',id:'Mesa posta',n:3,ex:'As fotos viram pratos espalhados na mesa, saindo pela borda.',pick:C=>pick(C,3,d=>limpa(d)&&curto(d)&&!d.fc?.length),h:L=>`<div class="mesa">${L.map((d,i)=>`<div class="${i%2?'r':''}">${cut(d,1,1,'border-radius:50%')}<div>${cap(d,i?19:23)}</div></div>`).join('')}</div>`,st:()=>'--g:#e9b44c;--f:#000'},
{th:'books',id:'Estante',n:4,ex:'As capas ficam em pé, inteiras, cada uma na sua altura.',pick:C=>pick(C,4,d=>foto(d)&&ar(d)<1.05&&curto(d)),h:L=>{const t=L.reduce((s,d)=>s+Math.min(1,ar(d))**.7,0);return`<div class="est">${L.map(d=>`<div style="flex:${(Math.min(1,ar(d))**.7/t).toFixed(3)} 1 0">${im(d)}</div>`).join('')}</div><div class="p two" style="padding-top:16px;row-gap:14px">${L.map(d=>`<div>${cap(d,16)}</div>`).join('')}</div>`}},
{th:'music',id:'Caixa de discos',n:4,ex:'Cada capa é um disco saindo da caixa. Serve mesmo quando a capa se repete.',pick:C=>pick(C,4,d=>d.m&&curto(d)&&(d.tx<.03?ar(d)>.8&&ar(d)<1.9:Math.abs(ar(d)-1)<.12)),h:L=>`<div class="p disc">${L.map(d=>`<div><div class="dk">${any(d,1)}</div><div>${cap(d,18)}</div></div>`).join('')}</div>`,st:()=>'--g:#1f242e;--f:#fff'},
{th:'film',id:'Película',n:3,ex:'Quadros largos no escuro, um embaixo do outro, como fotogramas.',pick:C=>pick(C,3,d=>O(d)&&d.w>=560&&curto(d)),h:L=>`<div class="film">${L.map(d=>`${cut(d,2.1)}<div>${cap(d,18)}</div>`).join('')}</div>`,st:()=>'--g:#000;--f:#fff'},
{th:'people',id:'Retratos',n:4,ex:'O recorte procura o rosto. Quem fala é a imagem.',pick:C=>pick(C,4,d=>O(d)&&d.fc?.length&&d.w>=560,4)||pick(C,2,d=>O(d)&&d.fc?.length&&d.w>=560),h:L=>`<div class="two" style="gap:4px 4px">${L.map(d=>`<div>${cut(d,.86,'rosto')}<div style="padding:9px 10px 18px 14px">${cap(d,16)}</div></div>`).join('')}</div>`},
{th:'sport',id:'Lance a lance',n:3,ex:'Faixas inclinadas, com o corte rápido de uma transmissão.',pick:C=>pick(C,3,d=>foto(d)&&curto(d)),h:L=>`<div class="lance">${L.map((d,i)=>`${cut(d,1.9,1,`clip-path:polygon(${i%2?'0 12%,100% 0,100% 88%,0 100%':'0 0,100% 12%,100% 100%,0 88%'})`)}<div class="${i%2?'r':''}">${cap(d,20)}</div>`).join('')}</div>`,st:()=>'--g:#14532f;--f:#fff'},
{th:'outdoors',id:'Postais',n:3,ex:'Fotos com borda branca, largadas umas sobre as outras.',pick:C=>pick(C,3,d=>foto(d)&&curto(d)),h:L=>`<div class="post">${L.map(d=>`<div>${cut(d,1.5)}${cap(d,16)}</div>`).join('')}</div>`,st:()=>'--g:#c5d6dc;--f:#000'},
{th:'nature',id:'Horizonte',n:3,ex:'A paisagem toma a largura toda. As outras duas ficam rentes, embaixo.',pick:C=>{const g=C.filter(d=>limpa(d)&&d.w>=850),a=g.find(d=>!d.fc?.length)||g[0];if(!a)return;const r=pick(C.filter(d=>d!=a),2,d=>d.m&&curto(d));return r&&[a,...r]},h:L=>`${cut(L[0],1.05)}<div class="p" style="padding-block:14px 18px">${h(L[0],sz(L[0],27,336))}${mk(L[0])}</div><div class="two" style="gap:4px">${L.slice(1).map(d=>`<div>${any(d,1.2,'aspect-ratio:1.2')}<div style="padding:10px 10px 20px 18px">${cap(d,16)}</div></div>`).join('')}</div>`,st:()=>'--g:#e3eadb;--f:#000'},
{th:'science',id:'Lente',n:1,lo:3,sc:96,ex:'A foto inteira e uma lupa sobre o que há de curioso nela.',pick:C=>{const d=C.find(d=>limpa(d)&&d.w>=1000&&!d.fc?.length&&ar(d)>=.8&&ar(d)<1.9&&d.sal&&d.sal[2]*d.sal[3]<.75);return d&&[d]},h:([d])=>`<div class="lente">${im(d)}${cut(d,1,3.2,'')}<div>${h(d,sz(d,25,180))}${mk(d)}</div></div>`,st:()=>'--g:#101a2b;--f:#fff'},
{th:'science',id:'Caderno de campo',n:4,ex:'Quatro descobertas em linhas, com a imagem como amostra.',pick:C=>pick(C,4,d=>d.m&&!marca(d)&&d.j!='ruim'&&curto(d)),h:L=>`<div class="p cad">${L.map((d,i)=>`<div class="${i%2?'r':''}">${any(d,1.25,'aspect-ratio:1.25')}<div>${cap(d,18)}</div></div>`).join('')}</div>`},
{th:'technology',id:'Bancada',n:4,ex:'Peças lado a lado, do mesmo tamanho, para comparar.',pick:C=>pick(C,4,d=>O(d)&&d.w>=480&&curto(d)),h:L=>`<div class="p two" style="gap:18px 12px">${L.map(d=>`<div>${cut(d,1.12,1,'border-radius:14px;margin-bottom:9px')}${cap(d,16)}</div>`).join('')}</div>`,st:()=>'--g:#dfe2e8;--f:#000'},
{th:'arts',id:'Parede de galeria',n:3,ex:'Obras inteiras, sem corte, com a etiqueta ao lado.',pick:C=>pick(C,3,d=>foto(d)&&curto(d)&&ar(d)>.55&&ar(d)<1.8),h:L=>`<div class="gale">${L.map((d,i)=>`<div class="${i%2?'r':''}" style="--w:${ar(d)>1.2?62:ar(d)>.9?54:46}%">${im(d)}<div>${cap(d,16)}</div></div>`).join('')}</div>`,st:()=>'--g:#fff;--f:#000'},
{th:'history',id:'Álbum',n:3,ex:'Fotos coladas em página escura, com a legenda por baixo.',pick:C=>pick(C,3,d=>foto(d)&&curto(d)),h:L=>`<div class="alb"><div>${im(L[0])}${cap(L[0],21)}</div><div class="two">${L.slice(1).map(d=>`<div>${im(d)}${cap(d,16)}</div>`).join('')}</div></div>`,st:()=>'--g:#3a2a22;--f:#fff'},
{th:'ideas',id:'Pergunta puxa pergunta',n:3,ex:'O título é a ideia. A letra lidera e o rosto de quem pensa acompanha.',pick:C=>pick([...C].sort((a,b)=>/\?/.test(b.t)-/\?/.test(a.t)),3,d=>d.t.length<75),h:L=>`<div class="ide">${L.map((d,i)=>`<div class="${i%2?'r':''}">${d.m?(O(d)?cut(d,1,'rosto','border-radius:50%'):im(d,'m','sq')):''}<div>${h(d,sz(d,i?23:29,d.m?230:300))}${mk(d)}</div></div>`).join('')}</div>`,st:()=>'--g:#5b3f7c;--f:#fff'},
{th:'stories',id:'Era uma vez',n:4,ex:'Os títulos descem de tamanho, como quem baixa a voz para contar.',pick:C=>pick(C,4,d=>A(d)&&d.t.length<62),h:L=>`<div class="p" style="padding-block:28px">${L.map((d,i)=>`<div class="era">${h(d,sz(d,[38,29,23,19][i],336),'line-height:1.03')}${mk(d)}</div>`).join('')}</div>`,st:()=>'--g:#7c2419;--f:#fff'},
{th:'humour',id:'Tirinha',n:3,ex:'Três quadros. O título vira a fala e a capa vira o personagem.',pick:C=>pick(C,3,d=>d.m&&d.t.length<60),h:L=>`<div class="tira">${L.map((d,i)=>`<div style="background:${['#ffd23f','#ff8a5b','#7cc6d6'][i]}"><div class="fala">${h(d,sz(d,i==2?22:18,i==2?190:120))}</div>${any(d,1,'')}${mk(d)}</div>`).join('')}</div>`,st:()=>'--g:#fff;--f:#000'},
{th:'money',id:'Caderneta',n:5,ex:'Linhas curtas e alinhadas, boas de percorrer com o olho.',pick:C=>pick(C,5,curto),h:L=>`<div class="cadn">${L.map(d=>`<div><div>${cap(d,17)}</div>${d.m?any(d,1,''):''}</div>`).join('')}</div>`,st:()=>'--g:#e2efe0;--f:#000'},
{th:'games',id:'Escolha a fase',n:4,ex:'Uma tela grande e três menores, como o menu de um jogo.',pick:C=>{const a=C.find(d=>O(d)&&ar(d)>1.3&&d.w>=640);if(!a)return;const r=pick(C.filter(d=>d!=a),3,d=>d.m&&curto(d));return r&&[a,...r]},h:L=>`<div class="fase">${cut(L[0],1.78)}<div style="padding:10px 0 16px">${cap(L[0],23)}</div><div class="three" style="margin:0">${L.slice(1).map(d=>`<div>${any(d,1,'')}<p>${T(d)}</p>${mk(d)}</div>`).join('')}</div></div>`,st:()=>'--g:#2a1b52;--f:#fff'}
].map(f=>({lo:1,im:!['ideas','stories','humour'].includes(f.th),pq:'havia '+(f.n>1?f.n+' histórias':'uma boa foto')+' deste assunto',sc:92,ok:()=>true,...f}));
F.unshift(...TF);
/* ---- a linguagem: nomes, peças e valores ---- */
const KEY={'Primeira página':'front-page','Mesa posta':'plates','Estante':'shelf','Caixa de discos':'records','Película':'film-strip','Retratos':'portraits','Lance a lance':'slanted','Postais':'postcards','Horizonte':'horizon','Lente':'magnifier','Caderno de campo':'field-notes','Bancada':'bench','Parede de galeria':'gallery-wall','Álbum':'album','Pergunta puxa pergunta':'questions','Era uma vez':'fading-titles','Tirinha':'comic','Caderneta':'ledger','Escolha a fase':'level-select','Título por trás':'title-behind','Texto em volta':'text-around','Página inteira':'full-page','Foto que vira página':'melting-photo','Mordida':'bite','Coluna alta':'tall-column','Objeto na mesa':'object','Detalhe':'close-up','Ensaio':'photo-essay','Díptico':'diptych','Foto plena':'full-photo','Foto com margem':'framed-photo','Cinema':'cinema','Tira de quadros':'frames','Cartaz vertical':'tall-poster','Escada':'stairs','Capa do episódio':'episode-cover','Vitrine':'cover-mosaic','Série':'series','Prateleira':'three-covers','Voz':'voice','Faixa':'band','Leitura':'first-lines','Manchete':'headline','Poema':'poem','Notas':'notes','Par pequeno':'small-pair','Selo':'stamp','Título e miniatura':'title-and-thumb','Reserva':'fallback'};
const FORTE=/^(headline|voice|questions|fading-titles|comic)$/,LEVE=/^(notes|band|three-covers|stamp|small-pair|fallback|ledger|field-notes)$/;
F.forEach(f=>{f.key=KEY[f.id];f.en=LEVE.test(f.key)?.2:f.lo==3&&f.im&&f.n==1?1:f.th?.7:FORTE.test(f.key)?.6:f.im&&f.lo>=2?.65:.4;f.he=f.lo==3?.75:f.n>=3?(LEVE.test(f.key)?.4:.8):f.lo==2?.5:.2});
/* fatos de cada história: medidos no aparelho, nunca escritos na receita */
const SHOWS={food:/^(food|drink|fruit|vegetable|meal|dessert|baked|meat|seafood|tableware|bowl|plate)$/,animal:/^(animal|bird|mammal|insect|fish|dog|cat|feline|canine)$/,landscape:/^(land|mountain|hill|beach|forest|field|ocean|sky)$/,building:/^(structure|building|house|tower|bridge)$/,book:/^(book|bookshelf)$/,vehicle:/^(vehicle|car|motorcycle|bicycle|train|aircraft)$/};
const shows=(d,k)=>k=='face'?!!d.fc?.length:k=='text'?d.tx>=.03:(d.v||[]).some(l=>SHOWS[k]?.test(l));
const PIC={original:'own',marca:'repeated',sem:'none',ruim:'poor',pequena:'small',desenho:'drawing'},med=d=>A(d)?'podcast':X(d)?'article':'video';
const FACT={topic:(d,v)=>v.some(x=>d.th==x),media:(d,v)=>v.includes(med(d)),picture:(d,v)=>v.includes(PIC[d.j]),shape:(d,v)=>!!d.w&&v.includes(ar(d)<.9?'tall':ar(d)>1.2?'wide':'square'),shows:(d,v)=>v.some(x=>shows(d,x)),names:(d,v)=>v.some(x=>d.s.toLowerCase()==x.toLowerCase()),titleOver:(d,v)=>d.t.length>v,titleUnder:(d,v)=>d.t.length<v,longerThan:(d,v)=>(d.du||0)>v,all:(d,v)=>v.every(c=>bate(d,c)),any:(d,v)=>v.some(c=>bate(d,c)),not:(d,v)=>!bate(d,v)};
const bate=(d,c)=>Object.entries(c).every(([k,v])=>FACT[k](d,v));
/* a mesa mostra comida de verdade, venha da fonte que vier */
const by=k=>F.find(f=>f.key==k);
Object.assign(by('plates'),{th:0,livre:1,pick:C=>pick(C,3,d=>limpa(d)&&curto(d)&&shows(d,'food')&&!d.fc?.length),pq:'as três fotos mostram comida'});
Object.assign(by('portraits'),{th:0,livre:1,pick:C=>pick(C,4,d=>O(d)&&d.fc?.length==1&&d.w>=560&&d.fc[0][2]>.12&&d.t.length<110,4),pq:'as quatro fotos têm um rosto só'});
{const f=by('horizon');f.pick=C=>{const a=C.find(d=>limpa(d)&&d.w>=850&&!d.fc?.length&&(shows(d,'animal')||shows(d,'landscape')));if(!a)return;const r=pick(C.filter(d=>d!=a),2,d=>d.m&&curto(d));return r&&[a,...r]}}
/* peças combináveis: qualquer forma nova se escreve com elas */
const RAZ={'1:1':1,'4:5':.8,'3:2':1.5,'16:9':1.78,'2:1':2},TAM={small:17,medium:23,large:31,huge:42};
function peca(c){const p=c.picture===false?null:{shape:'own',focus:'subject',size:'full',frame:'none',...c.picture},t={place:'below',size:'medium',...c.title},n=c.count||1,w=c.arrange=='grid'?340/(c.columns||2)-14:c.arrange=='side'||c.arrange=='zigzag'?180:336;
 const img=d=>{if(!p||!d.m)return'';const fr={none:'',white:'border:7px solid #fff;',black:'border:3px solid #000;',shadow:'box-shadow:0 8px 20px #0005;',round:'border-radius:16px;'}[p.frame],x=fr+(p.tilt?`transform:rotate(${p.tilt}deg);`:'');return p.shape=='circle'?cut(d,1,p.focus=='face'?'rosto':1,'border-radius:50%'):p.shape=='own'||marca(d)||peq(d)?im(d,'m','',x):cut(d,RAZ[p.shape]||1.5,p.focus=='face'?'rosto':1,x)};
 const tit=(d,i,L)=>{const mx=Math.max(1,...L.map(d=>d.du||0)),px=t.size=='descending'?[36,27,22,18,17][Math.min(i,4)]:TAM[t.size]||23;return`${h(d,sz(d,px,w),t.align=='right'?'text-align:right':'')}${c.measure=='duration'&&d.du?`<i class="reg" style="width:${Math.max(4,d.du/mx*100).toFixed(0)}%"></i>`:''}${c.measure=='date'&&d.dt?`<p class="dt">${d.dt}</p>`:''}${mk(d)}`};
 const um=(d,i,L)=>t.place=='over'&&d.m&&d.tx<.03?`<div class="ov" style="--g:#000;--f:#fff">${img(d)}<div class="tx">${tit(d,i,L)}</div></div>`:t.place=='above'?`<div>${tit(d,i,L)}<div style="height:10px"></div>${img(d)}</div>`:`<div>${img(d)}<div style="${p&&d.m?'padding-top:10px':''}">${tit(d,i,L)}</div></div>`;
 return{n,h:(L,pi)=>{let o='',R=L;if(c.lead){o=`<div style="margin-bottom:20px">${um(L[0],0,L)}</div>`;R=L.slice(1)}
  const dois=(d,i)=>`<div class="z ${c.arrange=='zigzag'&&i%2?'r':''}" style="--z:${p?.size=='small'?'30%':p?.size=='half'?'50%':'42%'}">${p&&d.m?img(d):''}<div>${tit(d,i,L)}</div></div>`;
  const a=c.arrange;return`<div class="p pe" style="${c.bleed?'padding:0':''}">${o}${a=='grid'?`<div style="display:grid;grid-template-columns:repeat(${c.columns||2},1fr);gap:18px 14px;align-items:start">${R.map((d,i)=>um(d,i+1,L)).join('')}</div>`:a=='mural'?`<div class="mural">${R.map((d,i)=>um(d,i+1,L)).join('')}</div>`:a=='side'||a=='zigzag'?R.map(dois).join(''):a=='cascade'?`<div class="casc">${R.map((d,i)=>`<div style="margin-left:${i*(24/Math.max(1,n-1))}%">${um(d,i,L)}</div>`).join('')}</div>`:R.map((d,i)=>`<div class="lin">${um(d,i,L)}</div>`).join('')}</div>`}}}
const BG=c=>typeof c!='string'||c=='paper'?null:c=='black'?['#000','#fff']:c=='white'?['#fff','#000']:/^#[0-9a-f]{6}$/i.test(c)?[c,parseInt(c.slice(1,3),16)*.3+parseInt(c.slice(3,5),16)*.59+parseInt(c.slice(5),16)*.11>140?'#000':'#fff']:null;
function monta(key,c){const p=peca(c),need=c.needs||{};return{id:c.name||key,key,n:p.n,lo:c.energy>.8?3:c.energy<.3?1:2,im:c.picture!==false,sc:c.weight??82,en:c.energy??.45,he:p.n>=3?.75:.45,ex:'',pq:c.why||'as histórias serviam para esta forma',livre:1,mio:1,pick:C=>pick(C,p.n,d=>bate(d,need)&&(c.picture===false||!!d.m)&&(!['circle','4:5','3:2','2:1'].includes(c.picture?.shape)||d.tx<.03||marca(d)),p.n),h:p.h,st:c.background=='picture'?d=>st2(own(d)):BG(c.background)?()=>st2(BG(c.background)):null}}
/* formas da casa para material homogêneo, escritas na própria linguagem */
const CASA={
 'card':{name:'Cartão',arrange:'stack',count:1,picture:{shape:'16:9',frame:'round'},title:{size:'medium'},energy:.4,weight:30,why:'é o cartão padrão'},
 'lead-and-list':{name:'Uma puxa as outras',arrange:'stack',count:4,picture:false,title:{size:'descending'},energy:.5,weight:84,why:'os títulos criam a hierarquia que a imagem não dá',needs:{picture:['repeated','none','poor']}},
 'duration-bars':{name:'Régua de duração',arrange:'stack',count:4,picture:false,title:{size:'small'},measure:'duration',background:'picture',energy:.5,weight:86,why:'a duração é o que muda de um episódio para outro',needs:{media:['podcast'],longerThan:0}},
 'dates':{name:'Linha do tempo',arrange:'stack',count:4,picture:false,title:{size:'small'},measure:'date',energy:.2,weight:78,why:'a data dá ordem a histórias parecidas',needs:{picture:['repeated','none','poor']}},
 'title-columns':{name:'Duas colunas',arrange:'grid',columns:2,count:4,picture:false,title:{size:'small'},energy:.25,weight:80,why:'títulos curtos cabem lado a lado',needs:{picture:['repeated','none','poor'],titleUnder:70}},
 'mural':{name:'Mural',arrange:'mural',count:4,title:{size:'small'},energy:.6,weight:84,why:'cada foto mantém a sua proporção',needs:{picture:['own']}},
 'beside':{name:'Lado a lado',arrange:'zigzag',count:2,picture:{size:'half'},title:{size:'small'},energy:.4,weight:78,why:'a imagem em pé divide a largura',needs:{shape:['tall','square'],picture:['own']}},
 'tall-pair':{name:'Dois em pé',arrange:'grid',columns:2,count:2,title:{size:'small'},background:'black',energy:.7,weight:84,why:'são dois vídeos em pé',needs:{media:['video'],shape:['tall']}},
 'quiet-photo':{name:'Foto quieta',arrange:'stack',count:1,picture:{size:'full'},title:{size:'small'},energy:.35,weight:66,why:'depois de páginas fortes, a foto aparece sem efeito',needs:{picture:['own']}}};
for(const k in CASA)F.splice(-1,0,monta(k,CASA[k]));
by('card').pick=C=>C.length?[C[0]]:null;
/* ---- o visual, em números ---- */
const PADRAO={base:'magazine',image:.6,density:.5,boldness:.6,variety:.8,rhythm:{opening:1,rest:.4,settleAfter:4,peakEvery:7},sets:{reach:60}};
const VIS={'Revista':PADRAO,
 'Cartões de sempre':{base:'cards'},
 'Calma':{base:'magazine',image:.65,density:.35,boldness:.15,variety:.7,rhythm:{opening:.6,rest:.25,settleAfter:2,peakEvery:12},never:['comic','questions','slanted','headline']},
 'Compacta':{base:'magazine',image:.35,density:1,boldness:.4,variety:.7,rhythm:{opening:.6,rest:.3,settleAfter:1,peakEvery:9}},
 'Só imagem':{base:'magazine',image:1,density:.2,boldness:.8,variety:.8,rhythm:{opening:1,rest:.7,settleAfter:6,peakEvery:4}},
 'Regras minhas':{base:'cards',custom:{'faces':{name:'Rostos',arrange:'grid',columns:3,count:3,picture:{shape:'circle',focus:'face'},title:{size:'small'},background:'#f2c14e',energy:.6,needs:{shows:['face']}}},rules:[{when:{shows:['face'],picture:['own']},use:['faces']},{when:{media:['podcast']},use:['duration-bars','records']},{when:{topic:['books']},use:['shelf','object']}]}};
const CAMPOS={base:['cards','magazine'],image:1,density:1,boldness:1,variety:1,rhythm:{opening:1,rest:1,settleAfter:40,peakEvery:40},sets:{reach:120},forms:'w',never:'k',rules:'r',custom:'c'};
/* erro sempre diz o lugar e o que serve; nada é ignorado em silêncio */
function valida(L){const e=[],nomes=[...F.map(f=>f.key),...Object.keys(L.custom||{})];
 const num=(o,c,p)=>{for(const k in o){const q=p+k;if(!(k in c)){e.push(`${q}: não existe. Existem: ${Object.keys(c).join(', ')}.`);continue}const r=c[k],v=o[k];if(typeof r=='number'){if(typeof v!='number'||v<0||v>r)e.push(`${q}: precisa ser um número de 0 a ${r}.`)}else if(Array.isArray(r)){if(!r.includes(v))e.push(`${q}: use ${r.join(' ou ')}.`)}else if(typeof r=='object')num(v||{},r,q+'.')}};
 num(L,CAMPOS,'look.');const nm=(k,p)=>{if(!nomes.includes(k))e.push(`${p}: a forma "${k}" não existe.`)};
 const cond=(c,p)=>{for(const k in c)if(!FACT[k])e.push(`${p}.${k}: condição desconhecida. Existem: ${Object.keys(FACT).join(', ')}.`)};
 for(const k in L.forms||{}){nm(k,'look.forms');if(Math.abs(L.forms[k])>3)e.push(`look.forms.${k}: precisa ficar entre -3 e 3.`)}(L.never||[]).forEach(k=>nm(k,'look.never'));
 (L.rules||[]).forEach((r,i)=>{cond(r.when||{},`look.rules[${i}].when`);(r.use||[]).forEach(k=>nm(k,`look.rules[${i}].use`))});for(const k in L.custom||{})cond(L.custom[k].needs||{},`look.custom.${k}.needs`);return e}
/* quanto o material é igual: a parte do valor mais comum, por eixo */
const EIXO={fonte:d=>d.s,assunto:d=>d.th,formato:med,imagem:d=>PIC[d.j]};
const igual=P=>{const o={};for(const k in EIXO){const c={};P.forEach(d=>{const v=EIXO[k](d);c[v]=(c[v]||0)+1});o[k]=Math.max(0,...Object.values(c))/Math.max(1,P.length)}return o};
/* quanta força a página pode ter, conforme o quanto já se rolou */
const alvo=(t,L)=>{const r={...PADRAO.rhythm,...L.rhythm},b=.55+.75*(L.boldness??.6);if(t<r.settleAfter)return Math.min(1,r.opening*b);const u=t-r.settleAfter,q=(u%r.peakEvery)/r.peakEvery,desce=Math.max(0,1-u/6);return Math.min(1,(q>1-1/r.peakEvery&&r.peakEvery?r.opening*.95:r.rest+(r.opening-r.rest)*.5*desce)*b)};
const paint=(f,L,i=0,x='',m='')=>`<article class="pg" data-key="${f.key}" style="${f.st?(m?tom(f.st(L[0]),i):f.st(L[0])):''}" ${x}>${f.h(L,i)}</article>`;
/* título por trás: a última linha encosta no assunto, nunca some atrás dele */
const behind=r=>r.querySelectorAll('[data-beh]').forEach(e=>{const t=$('.t',e),p=$('.ph',e),i=$('img',p),H=e.clientWidth*i.naturalHeight/i.naturalWidth,y=+e.dataset.beh*H,lh=parseFloat($('h3',t).style.fontSize),th=t.offsetHeight,off=Math.max(0,th+14-y-lh*.1);t.style.top=(off?14:Math.max(14,Math.min(y+lh*.1-th,H*.2)))+'px';e.style.paddingTop=off+'px';if(off)i.classList.add('fade')});
function groups(f,W){
 const C=W.filter(f.ok),out=[];if(f.n==1)return C.map(d=>[d]);
 if(f.same){const m={};C.forEach(d=>(m[d.s]??=[]).push(d));for(const L of Object.values(m)){if(L.length<f.n)continue;const g=L.slice(0,f.n);if(!f.all||f.all(g))out.push(g)}return out}
 const go=(a,g)=>{if(out.length>30)return;if(g.length==f.n){if(!f.all||f.all(g))out.push(g);return}for(let i=a;i<C.length;i++)go(i+1,[...g,C[i]])};go(0,[]);return out}
const rng=s=>()=>{s|=0;s=s+0x6D2B79F5|0;let t=Math.imul(s^s>>>15,1|s);t=t+Math.imul(t^t>>>7,61|t)^t;return((t^t>>>14)>>>0)/4294967296};
/* a fila da curadoria, com as regras do motor do app: formatos se revezam, assuntos têm cota, cada fonte fala uma vez por volta */
const COTA={news:11,stories:17,science:17,history:17,ideas:17,books:23,arts:23,money:49,sport:49,games:86};
const kind=d=>A(d)?'audio':X(d)?'texto':'video';
function arrive(pool,seed){
 const R=rng(seed),q={},out=[],kt={},lt={},round={};let sub='';
 [...pool].sort((a,b)=>a.i-b.i).forEach(d=>(q[d.s]??={r:R(),L:[]}).L.push(d));
 const lane=d=>d.gem?'joia':d.th,ev=l=>l=='joia'?6:COTA[l]||34;
 while(out.length<pool.length){let best=null,bk;const t=out.length+1;
  for(const s in q){const d=q[s].L[0];if(!d)continue;const l=lane(d),k=[round[s]||0,kt[kind(d)]??-1,d.th==sub?1:0,-(t-(lt[l]??-ev(l)))/ev(l),q[s].r];
   if(!best||k.some((v,i)=>v<bk[i]&&k.slice(0,i).every((x,j)=>x==bk[j]))){best=d;bk=k}}
  q[best.s].L.shift();round[best.s]=(round[best.s]||0)+1;kt[kind(best)]=t;lt[lane(best)]=t;sub=best.th;out.push(best)}
 return out}
const alta=p=>p.L.length==1&&p.f.lo==3;
function edit(pool,seed,fila,look=PADRAO){
 const K={...PADRAO,...look,rhythm:{...PADRAO.rhythm,...look.rhythm}},Q=[...(fila||arrive(pool,seed))],ord=new Map(Q.map((d,i)=>[d,i])),out=[],pas=new Map(Q.map(d=>[d,0])),mono=igual(pool),umaFonte=mono.fonte>.7,capaIgual=mono.imagem>.7&&!pool.some(O);
 const nunca=new Set(K.never||[]),minhas=Object.entries(K.custom||{}).map(([k,c])=>monta(k,c)),emRegra=new Set((K.rules||[]).flatMap(r=>r.use));
 const FO=[...minhas,...F].filter(f=>!nunca.has(f.key)&&(K.base=='magazine'||f.key=='card'||f.key=='fallback'||f.mio&&minhas.includes(f)||emRegra.has(f.key)));let t=0;
 const regra=d=>(K.rules||[]).find(r=>bate(d,r.when)),lg=3+K.variety*10;
 while(Q.length){
  const W=Q.slice(0,K.sets?.reach||60),at=new Map(W.map((d,i)=>[d,i])),l=out.at(-1),l2=out.at(-2),c=[],q=alvo(t,K),cap=Math.floor(t/12);
  for(const f of FO){
   if(K.base=='cards'&&f.key=='fallback')continue;
   /* capa repetida não cresce em página de revista */
   const semCapa=f.key=='card'&&K.base=='magazine';
   let G;if(f.pick){const g=f.pick(f.livre?W:W.filter(d=>d.th==f.th));G=g?[g]:[]}else G=groups(f,W);if(!G.length)continue;
   const ix=out.findLastIndex(o=>o.f==f),ago=out.length-ix,uso=out.filter(o=>o.f==f).length;
   for(const L of G){if(semCapa&&!O(L[0]))continue;
    /* nos cartões, a fila manda: a página sempre começa pela próxima história */
    if(K.base=='cards'&&!L.includes(W[0]))continue;const why=[],p={f,L};let s=f.sc-uso*3+(K.forms?.[f.key]||0)*22;
    if(K.base=='magazine'){
     if(ix>=0){const v=Math.max(0,100-ago*100/lg)+(ago==1?90:0);if(v){s-=v;why.push('a mesma forma apareceu há '+(ago==1?'uma página':ago+' páginas'))}}
     const dif=Math.abs(f.en-q);s-=dif*(t<K.rhythm.settleAfter?150:75);if(dif>.35)why.push(f.en>q?'era forte demais para este ponto da leitura':'era quieta demais para este ponto da leitura');
     /* cada trecho tem suas formas favoritas, e as que nunca saíram estreiam nos picos */
     if((hash(f.key)+cap)%3==0)s+=9;if(!uso&&t>8&&q>.8)s+=14;
     s+=(K.image-.6)*70*(f.im?1:-1)+(K.density-.5)*80*(L.length>=3?1:alta(p)?-1:0);
     if(l){if(alta(p)&&alta(l)){s-=85*(1.3-K.density);why.push('seriam duas páginas altas seguidas')}
      if(L.length>=3&&alta(l))s+=t<K.rhythm.settleAfter?8:26;if(L.length>=3&&l.L.length>=3){s-=34*(1.4-K.density*.9);why.push('a página anterior já reunia várias')}
      if(L.length==1&&l.L.length==1&&l2?.L.length==1){s-=30;why.push('já eram duas páginas de uma história só')}
      if(!l.f.im&&!f.im){s-=40;why.push('a página anterior já estava sem foto')}
      if(!umaFonte&&l.L.some(a=>L.some(b=>a.s==b.s))){s-=40;why.push('a fonte acabou de aparecer')}
      if(mono.assunto<.7&&[l,l2].some(o=>o&&o.L.some(a=>L.some(b=>a.th==b.th)))){s-=22;why.push('o assunto acabou de aparecer')}
      if(!umaFonte&&f.st&&l.f.st&&f.st(L[0])==l.f.st(l.L[0])){s-=30;why.push('a cor de fundo se repetiria')}}
     /* capa igual em tudo: mostrar de vez em quando basta */
     if(capaIgual&&/^(series|voice|band|three-covers|records)$/.test(f.key)){const v=out.slice(-5).filter(o=>/^(series|voice|band|three-covers|records)$/.test(o.f.key)).length;s-=v*28;if(v)why.push('a mesma capa acabou de aparecer')}
    }
    for(const d of L){const r=regra(d);if(r){if(r.use.includes(f.key)){s+=300/L.length*(1)-(ago<3?30:0);why.push('uma regra sua pede esta forma')}else s-=60/L.length}}
    s+=Math.min(14,Math.max(...L.map(d=>pas.get(d)))/6)-Math.min(...L.map(d=>at.get(d)))*(K.base=='cards'?3:.12);
    if(!l&&K.base=='magazine'&&f.en<.6)s-=60;
    c.push({f,L,s,why})}}
  c.sort((a,b)=>b.s-a.s);const w=c[0]||{f:F.at(-1),L:[Q[0]],s:0,why:[]},key=new Set(w.L.map(d=>d.i));
  w.alt=c.filter(x=>x.f!=w.f&&x.f.key!='fallback'&&x.L.some(d=>key.has(d.i))).filter((x,i,a)=>a.findIndex(y=>y.f==x.f)==i).slice(0,4);
  W.slice(0,Math.max(...w.L.map(d=>at.get(d)))).forEach(d=>pas.set(d,pas.get(d)+1));
  w.pos=w.L.map(d=>ord.get(d)+1);w.t=t;w.q=q;t+=w.f.he;out.push(w);w.L.forEach(d=>Q.splice(Q.indexOf(d),1))}
 out.mono=umaFonte?pool[0].s:'';out.ig=mono;return out}
/* fonte única: a cor da capa vira três tons */
const cinza=g=>{if(!/^#[0-9a-f]{6}$/i.test(g))return 0;const v=[1,3,5].map(k=>parseInt(g.slice(k,k+2),16));return Math.max(...v)-Math.min(...v)<28};
const tom=(st,i)=>st.replace(/--g:(#[0-9a-f]{3,6});--f:([^;]+)/i,(m,g)=>{const q=g.length==4?'#'+[...g.slice(1)].map(c=>c+c).join(''):g;return cinza(q)&&q!='#000000'?`--g:${PAL[(i*2+1)%PAL.length]};--f:#fff`:m}).replace(/--g:([^;]+);--f:([^;]+)/,(m,g,f)=>i%3==0?m:i%3==1?`--g:color-mix(in oklab,${g} 45%,#000);--f:#fff`:`--g:color-mix(in oklab,${g} 22%,#fff);--f:#000`);
const SET={'Tudo misturado':d=>!d.mono,'Manual do Mundo':d=>d.mono&&d.s.startsWith('Manual'),'Rádio Novelo Apresenta':d=>d.mono&&d.s.startsWith('Rádio'),'NASA':d=>d.mono&&d.s.startsWith('NASA'),'Rascunho':d=>d.mono&&d.s.startsWith('Rascunho'),'Só podcasts':d=>!d.mono&&A(d),'Quase sem foto':d=>!d.mono&&!O(d)};
let cur='Tudo misturado',seed=4,E=[],LOOK=structuredClone(PADRAO),nome='Revista';
const verdict=d=>{const z=d.w?`${d.w} × ${d.h}`:'';
 if(d.j=='sem')return'Não veio imagem.';if(d.j=='ruim')return`Imagem de ${z}: só serve como sinal.`;
 if(d.j=='marca')return'A capa se repete em outros episódios: identifica o programa, não conta esta história.';
 if(d.j=='desenho')return`Desenho ou gráfico simples (${z}): fica inteiro e menor.`;
 if(d.j=='pequena')return`Imagem própria, mas de ${z}: não cresce.`;
 return`Imagem própria, ${z}${d.tx<.03?', sem texto dentro':d.tin>=.5?', e o título já está escrito nela':', com texto dentro'}${d.x?', com assunto recortável':''}${d.fc?.length?`, ${d.fc.length==1?'um rosto':d.fc.length+' rostos'}`:''}.`};
function show(i){const p=E[i];document.querySelectorAll('.scr .pg').forEach((e,j)=>e.classList.toggle('on',j==i));
 $('#why').innerHTML=`<h2>${p.f.id}</h2><p>Na receita, <code>${p.f.key}</code>. Escolhida porque ${p.f.pq}.</p><h4>O que chegou</h4><ul class="facts">${p.L.map((d,j)=>`<li><b>${T(d)}</b><br>${verdict(d)} Era a ${p.pos[j]}ª a chegar.</li>`).join('')}</ul>${p.alt.length?`<h4>O que ficou de fora</h4><ul class="facts">${p.alt.map(a=>`<li><b>${a.f.id}:</b> ${a.why.length?a.why.join('; '):'aproveitava menos este material'}.</li>`).join('')}</ul>`:''}`}
function run(){const P=D.filter(SET[cur]);E=edit(P,seed,null,LOOK);const m=E.mono;$('.scr').className='scr'+(m?' mono':'');$('#dono').textContent=m||'Feedmine';$('.scr').innerHTML=E.map((p,i)=>paint(p.f,p.L,i,`tabindex="0" role="button" aria-label="Por que ${p.f.id}" data-i="${i}"`,m)).join('');$('.scr').scrollTop=0;
 document.body.dataset.ok='';Promise.all([...document.querySelectorAll('.scr [data-beh] img')].map(i=>i.decode().catch(()=>{}))).then(()=>{behind($('.scr'));document.body.dataset.ok=1});show(0);
 const ig=Object.entries(E.ig).filter(x=>x[1]>.7).map(x=>x[0]);
 $('#sum').textContent=`${P.length} histórias em ${E.length} páginas e ${new Set(E.map(p=>p.f)).size} formas. ${ig.length?'Quase igual em: '+ig.join(', ')+'.':'Material variado.'}`;
 const usou=new Set(E.map(p=>p.f.key)),falta=(LOOK.rules||[]).map((r,i)=>r.use.some(k=>usou.has(k))?0:i+1).filter(Boolean);$('#sum').textContent+=falta.map(i=>` A regra ${i} não achou histórias suficientes neste material.`).join('');
 document.querySelectorAll('[data-s]').forEach(b=>b.setAttribute('aria-pressed',b.dataset.s==cur));document.querySelectorAll('[data-v]').forEach(b=>b.setAttribute('aria-pressed',b.dataset.v==nome))}
$('.scr').onclick=e=>{const a=e.target.closest('.pg');if(a)show(+a.dataset.i)};
$('.scr').onkeydown=e=>{if(e.key=='Enter'||e.key==' '){const a=e.target.closest('.pg');if(a){e.preventDefault();show(+a.dataset.i)}}};
$('#ctl').innerHTML=Object.keys(SET).map(k=>`<button data-s="${k}">${k}</button>`).join('');$('#vis').innerHTML=Object.keys(VIS).map(k=>`<button data-v="${k}">${k}</button>`).join('')+'<button class="go" id="new">Montar outra</button>';
const BOT=[['image','Peso da imagem',L=>L.image,(L,v)=>L.image=v],['density','Histórias por tela',L=>L.density,(L,v)=>L.density=v],['boldness','Ousadia',L=>L.boldness,(L,v)=>L.boldness=v],['variety','Variedade',L=>L.variety,(L,v)=>L.variety=v],['opening','Força da abertura',L=>L.rhythm.opening,(L,v)=>L.rhythm.opening=v],['rest','Força do meio',L=>L.rhythm.rest,(L,v)=>L.rhythm.rest=v]];
$('#kn').innerHTML=BOT.map(([k,n])=>`<label for="k-${k}"><span>${n}</span><input type="range" id="k-${k}" min="0" max="1" step=".05"></label>`).join('');
const cheio=L=>({...PADRAO,...L,rhythm:{...PADRAO.rhythm,...L.rhythm}});
function mostra(){$('#js').value=JSON.stringify({look:LOOK},null,2);const c=cheio(LOOK);BOT.forEach(([k,,g])=>{const e=$('#k-'+k);e.value=g(c);e.disabled=LOOK.base=='cards'});$('#err').textContent=''}
$('#kn').oninput=e=>{const b=BOT.find(b=>'k-'+b[0]==e.target.id);LOOK.rhythm={...PADRAO.rhythm,...LOOK.rhythm};b[3](LOOK,+e.target.value);nome='';$('#js').value=JSON.stringify({look:LOOK},null,2);$('#err').textContent='';clearTimeout(run.t);run.t=setTimeout(run,120)};
$('#js').oninput=()=>{let o;try{o=JSON.parse($('#js').value)}catch(x){$('#err').textContent='O texto não é um JSON completo. O visual anterior continua valendo.';return}
 const e=o.look&&typeof o.look=='object'?valida(o.look):['look: falta este bloco.'];if(e.length){$('#err').textContent=e.join('\n');return}LOOK=o.look;nome='';const c=cheio(LOOK);BOT.forEach(([k,,g])=>{$('#k-'+k).value=g(c);$('#k-'+k).disabled=LOOK.base=='cards'});$('#err').textContent='';run()};
$('#ctl').onclick=e=>{const b=e.target.closest('button');if(b){cur=b.dataset.s;run()}};
$('#vis').onclick=e=>{const b=e.target.closest('button');if(!b)return;if(b.id)seed++;else{nome=b.dataset.v;LOOK=structuredClone(VIS[nome]);mostra()}run()};
mostra();
document.fonts.ready.then(()=>run());
window.__t={F,D,SET,VIS,PADRAO,edit,groups,arrive,valida,alvo,igual,paint,shows,look:(L,c,s)=>{LOOK=structuredClone(L);cur=c;seed=s;run();return E},E:()=>E,set:(c,s)=>{cur=c;seed=s;run()}};
}
