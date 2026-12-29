#!/usr/bin/env python3
"""Writes the open recipe's JSON Schema: the hand-written explanations, with the vocabulary and the
counts taken from the bundled catalogue.

    scripts/recipe_schema.py           writes feedmine/Resources/recipe-1.schema.json
    scripts/recipe_schema.py --check   exits 1 when that file no longer matches the catalogue
"""
import re,glob,collections,html,os,json,sys
ROOT=os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
R=os.path.join(ROOT,'feedmine/Resources/Feeds')
OUT=os.path.join(ROOT,'feedmine/Resources/recipe-1.schema.json')
topics=collections.defaultdict(collections.Counter);langs=collections.Counter();countries=collections.Counter();tags=collections.Counter();vals=collections.defaultdict(collections.Counter);byLang=collections.defaultdict(collections.Counter);byKind=collections.defaultdict(collections.Counter)
slug=lambda s:re.sub(r'[^a-z0-9]+','-',s.lower()).strip('-')
# Sorted: ties in the counts keep the order they were first seen, and a directory lists
# in a different order on each file system.
for f in sorted(glob.glob(R+'/**/*.opml',recursive=True)):
    p=os.path.relpath(f,R).split('/')
    for m in re.finditer(r'<outline [^>]*xmlUrl=[^>]*>',open(f,encoding='utf-8',errors='ignore').read()):
        a={k:html.unescape(v) for k,v in re.findall(r' (\w+)="([^"]*)"',m.group())}
        topics[a['feedmineTopic']][a['feedmineSubcategory']]+=1
        lg={'in':'id','nb':'no'}.get(l:=a['language'].split('-')[0].lower(),l);lg='unstated' if lg=='und' else lg
        byKind[a['feedmineTopic']][a['feedmineMediaKind']]+=1;byKind[a['feedmineTopic'],a['feedmineSubcategory']][a['feedmineMediaKind']]+=1
        byLang[a['feedmineTopic']][lg]+=1;byLang[a['feedmineTopic'],a['feedmineSubcategory']][lg]+=1
        langs[a['language'].split('-')[0].lower()]+=1
        if p[0]=='90_countries':countries[p[1]]+=1
        for t in a.get('category','').split(','):
            t=t.strip()
            if t and ':' not in t:tags[t]+=1
        for k in('Nature','Activity','MediaKind'):vals[k][a['feedmine'+k]]+=1
total=sum(sum(c.values()) for c in topics.values())
n=lambda x:f'{x:,}'
notes={
'news-current-affairs':'Reporting and commentary on public life. High volume, so it dominates a feed unless its share is kept low.',
'arts-culture':'Books, visual arts, design, heritage.','entertainment':'Comedy, film, TV, celebrity, true crime. Mostly podcasts and video; loud. Pick subtopics instead of the whole topic when the reader wants cinema or series only.',
'technology-science':'Software, gadgets, space, earth and life sciences. Software is more than half of it: for "science" pick the science subtopics, not the whole topic.',
'business-industry':'Companies, entrepreneurship, work, farming.','health-wellness':'Medicine, mental health, fitness, nutrition.','sports':'Football (soccer) is more than half of it.',
'food-drink':'Cooking, recipes, drinks.','home-living':'Family and parenting, home and DIY, fashion and beauty.','travel-transport':'Travel, cars, aviation, ships.',
'education-knowledge':'Learning, history, law and ideas (philosophy lives here).','society-identity':'Personal voices, communities, identity.','religion-spirituality':'Mostly Christian sermons and Bible podcasts, plus esoterica. Include only when asked for.',
'games-hobbies':'Almost all of it is video games.','nature-animals':'Wildlife, nature, pets.','music-audio':'Music in every style.',
'general-interests':'NOT a theme: the drawer for sources nobody could classify, about a quarter of the catalogue. Never use it to mean "a bit of everything" (an empty `from` does that). To find something inside it, combine it with `tags`.'}
def L(key,k,short=False):
    if short:
        return 'Lang: '+', '.join(f'{l} {n(v)}' for l,v in byLang[key].most_common(2))+' Type: '+', '.join(f'{l} {n(v)}' for l,v in byKind[key].most_common(2))
    return 'Lang: '+', '.join(f'{l} {n(v)}' for l,v in byLang[key].most_common(k))+'. Type: '+', '.join(f'{l} {n(v)}' for l,v in byKind[key].most_common(3))+'.'
topicDefs=[]
for t,c in sorted(topics.items(),key=lambda x:-sum(x[1].values())):
    s=slug(t);topicDefs.append({'const':s,'title':t,'description':f'{n(sum(c.values()))} sources. {L(t,9)} {notes[s]}'})
    if len(c)>1:
        for u,k in c.most_common():topicDefs.append({'const':f'{s}/{slug(u)}','title':f'{t} > {u}','description':f'{n(k)} sources. {L((t,u),2,short=True)}'})
NAMES={'en':'English','es':'Spanish','pt':'Portuguese','fr':'French','de':'German','ar':'Arabic','ja':'Japanese','ru':'Russian','zh':'Chinese','it':'Italian','nl':'Dutch','sv':'Swedish','pl':'Polish','tr':'Turkish','da':'Danish','th':'Thai','el':'Greek','hu':'Hungarian','cs':'Czech','ro':'Romanian','uk':'Ukrainian','fi':'Finnish','vi':'Vietnamese','sk':'Slovak','he':'Hebrew','hi':'Hindi','ko':'Korean','bg':'Bulgarian','fa':'Persian'}
langs['id']+=langs.pop('in',0); langs['no']+=langs.pop('nb',0); NAMES|={'id':'Indonesian','no':'Norwegian'}
langText=', '.join(f'{k} {NAMES[k]} ({n(v)})' for k,v in langs.most_common() if k in NAMES)
V=vals
arr=lambda item,desc,mx=50,**k:{'type':'array','minItems':1,'maxItems':mx,'uniqueItems':True,'items':item,'description':desc,**k}
word={'type':'string','minLength':2,'maxLength':80}
cond={
 'type':'object','additionalProperties':False,
 'title':'Condition: what may enter',
 'description':'''A test each story must pass. Two kinds of field live here.
SOURCE fields (names, topic, tags, region, language, media, nature, activity, minQuality, sources) describe the publication, not the single story: a science magazine passes `topic: technology-science` even on the day it writes about cinema.
STORY fields (about, maxAgeHours) look at each story.
HOW FIELDS COMBINE: several values inside one list mean ANY of them. Several fields inside one object mean ALL of them. For anything else use `all`, `any`, `not`, nested up to 5 levels. A whole recipe holds at most 300 conditions.
 - Brazil AND news: {"region":["countries/brazil"],"topic":["news-current-affairs"]}
 - Brazil OR Portugal: {"region":["countries/brazil","countries/portugal"]}
 - science, or anything about whales: {"any":[{"topic":["technology-science/earth-life-sciences"]},{"about":["whale","whales"]}]}
 - science but no videos: {"topic":["technology-science"],"not":{"media":["video"]}}
An empty object {} accepts the whole catalogue.
SUPPLY: every field added shrinks the pool. Under roughly 30 sources a lane repeats the same names; prefer one or two fields that matter over six that sound precise. `about` is different: it reads the stories of every source the other fields allow, so few dedicated publications are enough.''',
 'examples':[{'topic':['technology-science/space-astronomy']},{'region':['countries/brazil'],'topic':['news-current-affairs'],'maxAgeHours':24},{'all':[{'any':[{'topic':['nature-animals']},{'tags':['ecology']}]},{'not':{'media':['video']}}]}],
 'properties':{
  'names':arr({'type':'string','minLength':2,'maxLength':120},'Publications, podcasts or channels called by NAME, as the person or you know them: ["Quanta Magazine", "99% Invisible"]. The app looks each one up in its catalogue, ignoring case, accents and whatever follows a separator in the title ("Aeon" finds "Aeon | a world of ideas"), and before saving shows the person which were found and which were not. This is the right field for every publication the PERSON names; you do not need its address. A name missing from the catalogue is not an error, but it brings nothing: a lane made only of missing names is an empty lane. So names that only YOU thought of, and that the person did not mention, must never carry a lane alone: put them in an `any` beside a topic or tags, or just suggest them outside of the JSON. Do not add `region` or `topic` beside `names`; the name is enough. Give the real, complete name, one entry each. To have named publications plus similar ones, give the named ones a lane of their own, FIRST, with a share that matches how much they matter, and put the similar ones in the next lanes. When the person also fixed proportions ("half comedy, half science"), take the share of a named publication out of the subject it belongs to: comedy 50, science 40, Radiolab 10.',200),
  'topic':arr({'$ref':'#/$defs/topic'},'The subject the publication was filed under by the editors. A topic includes all of its subtopics. Each source has exactly ONE topic, so two topics joined by `all` match nothing; list them together instead. Use the most specific value that fits the request. If no topic fits (for example "chess" or "vintage watches"), use `tags` or `about`.'),
  'tags':arr(word,f'Free, lower-case ENGLISH keywords attached to publications, even to those written in other languages: "artificial intelligence", not "inteligência artificial". Finer than topics and less consistent: {n(len(tags))} different ones exist and many sources lack the obvious one, so give 3 to 8 synonyms in one list. Matched as the whole tag, ignoring case and accents. An unknown tag matches nothing and is not an error; the app tells the reader when a lane came out empty. The most common ones, all of which exist: '+', '.join(t for t,_ in tags.most_common(220) if t not in('spanish','arabic','challenges'))+'.'),
  'region':arr({'$ref':'#/$defs/region'},'Where the publication is from, NOT what it writes about and NOT its language. For stories ABOUT Japan written anywhere, use `about`. For a subject typical of a country ("Colombian recipes", "French cinema") join both ways, because few headlines spell out the nationality: {"any":[{"region":["countries/colombia"],"topic":["food-drink"]},{"about":["cocina colombiana","ajiaco"]}]}. A few sources of a country may be filed under "global", so a `not` on a region removes nearly all of its media, not all. For Portuguese-language sources from anywhere, use `language`. "global" is every source not filed under a country, many of them American or British.'),
  'language':arr({'$ref':'#/$defs/language'},'Language of the publication, for this lane only. Normally leave it out and set `languages` at the top. Use it when one lane differs, for example a French lane inside an English feed.'),
  'media':arr({'$ref':'#/$defs/media'},'The format. Leave it out to mix formats, which is what most readers like. To avoid one format use `not`; to have less of it use `prefer`.'),
  'nature':arr({'$ref':'#/$defs/nature'},'How the content ages. The best field for "calm" (evergreen) or "what is happening now" (current-sensitive).'),
  'activity':arr({'$ref':'#/$defs/activity'},'How often the publication posts. Rarely needed.'),
  'minQuality':{'type':'integer','minimum':0,'maximum':100,'description':'Lowest accepted grade. The grade measures how well a feed is KEPT (regular, complete, with text and images). It is NOT a judgement of depth, truth or taste: a shouting channel can have 92 and a fine essay magazine 82. Half of the catalogue has 78 or more, 78% has 70 or more, 19% has 85 or more, 10% has 90 or more. 70 is a gentle filter, 85 a strict one. Above 90 good small publications vanish. For small subjects leave it out.','examples':[70,85]},
  'sources':arr({'type':'string','format':'uri','pattern':'^https?://'},'Exact addresses of RSS, Atom or JSON feeds, or YouTube channel feeds. Use ONLY addresses the reader gave you or that you verified in this conversation. NEVER guess or recall one from memory: invented addresses are the most common mistake, and the app will show them as failing. When you know a publication only by name, use `names`. Addresses outside the catalogue are checked by the app and need the reader\'s confirmation.',500),
  'about':arr(word,'Stories that mention a term in the title or summary. ANY term is enough. A publication DEDICATED to a term passes with all of its stories; dedicated means that the term is its whole name, or is in its name and also among its tags ("Chess Life", tagged chess, for "chess"). A publication that only writes about it now and then passes story by story. Being dedicated satisfies only this one `about`: the other fields, the other conditions in an `all` and the feed\'s languages still apply. This is how to follow a person, team, place, company or idea. Matching is LITERAL: whole words or phrases, ignoring case and accents, with no understanding of meaning (in scripts other than Latin, Greek and Cyrillic a term is found anywhere in the text). "Japan" finds "Japan\'s" but not "Japanese"; "AI" does not find "A.I.". So write what a headline would say, and include plurals, usual spellings and the translation into each of the feed\'s languages: ["whale","whales","baleia","baleias"]. Avoid words with several meanings ("apple", "mercury", "java"): make them specific ("iPhone") or combine them with a topic. General words such as "innovation", "discovery" or "game" match almost anything and belong here only inside an `all` with a precise term. To REQUIRE two ideas together, use two conditions in `all`: {"all":[{"about":["climate","clima"]},{"about":["Amazon","Amazônia"]}]}.',200),
  'maxAgeHours':{'type':'integer','minimum':1,'maximum':8760,'description':'Accept only stories published in the last so many hours. 24 to 48 suits news. Leave it out for essays, science, podcasts and small subjects: a good story from last month would be lost and the lane may run dry. The app already shows recent stories first.','examples':[24,48,168]},
  'all':arr({'$ref':'#/$defs/condition'},'Every condition in the list must pass.',20,uniqueItems=False),
  'any':arr({'$ref':'#/$defs/condition'},'At least one condition in the list must pass.',20,uniqueItems=False),
  'not':{'$ref':'#/$defs/condition','description':'The condition inside must FAIL. An object with several fields inside `not` is refused only when ALL of them match: {"not":{"topic":["sports"],"media":["video"]}} removes sports videos, not all sports and all videos. To remove both, use {"not":{"any":[{"topic":["sports"]},{"media":["video"]}]}}.'}}}
for k in('all','any'):cond['properties'][k].pop('uniqueItems')
exclude={'type':'object','additionalProperties':False,'minProperties':1,'description':'What must never appear, whichever lane it would come from. At the top of the recipe it covers the whole feed, so "never religion" is written once and not in every lane. `matching` removes by subject, country, format or publication; `words` removes by words in the story. Use `matching` first, it is far more reliable, and add a few words only for what slips through from general publications.','properties':{'matching':{'$ref':'#/$defs/condition','description':'Whatever passes this condition is dropped. Several fields inside it must ALL match, so to drop several different things use one list or `any`: {"any":[{"topic":["religion-spirituality"]},{"media":["video"]}]}. When one lane needs what the others refuse (video only in the football lane), leave it out here and put a `not` in the other lanes.'},'words':arr(word,'Looked for in the title and summary of the story, never in the name of the publication. It applies to every story, also those of named or dedicated publications. Only the exact form is found: "crime" does not drop "crimes". Whole words or phrases, ignoring case and accents, in every language of the feed; in scripts other than Latin, Greek and Cyrillic, anywhere in the text, even inside a word. Any one drops the story, even when it is only mentioned in passing, so avoid common words: "war" also drops "Star Wars" and reviews of war films. Every word costs good stories: "death" drops medicine and history, "president" drops club presidents. Five to fifteen precise words work better than fifty. For "no politics", put the topic in `matching`, pick lanes that are not general news, and add a few names or words.',200)},'examples':[{'words':['horoscope','horóscopo','promo code','cupom']},{'matching':{'topic':['religion-spirituality']}}]}
prefer={'type':'object','maxProperties':100,'additionalProperties':False,'description':'''Which sources go FIRST inside a lane. A soft push: it never removes anything and never changes a lane's share. Key = "kind:value", value = weight from -3 to 3.
Scale: 0.5 a nudge, 1.5 clearly more, 3 as strong as it gets; negatives mean less of it. 0 is the same as leaving it out. Two to six entries are plenty.
Keys: "topic:<topic>", "media:<media>", "nature:<nature>", "region:<region>" take the same values as in a condition. "editorial:reference" is well-known titles, "editorial:specialist" is deep single-subject ones, "editorial:distinctive" is independent and lesser-known voices.
IN PRACTICE a reader sees fewer of whatever has a negative weight, because it waits behind the rest of the lane, but the amount is not fixed. "Less video" said in passing = "media:video": -1.5. A precise amount ("one video in ten") = a lane of its own with that share, and `not` video in the others.
Choose the tool this way: must never appear = `exclude` or `not`; how much of the feed = `share`; which of the allowed ones first = `prefer`.''','patternProperties':{r'^(topic:[a-z0-9-]+(/[a-z0-9-]+)?|media:(text|audio|video|forum)|nature:(evergreen|periodic|current-sensitive|personal|archive)|region:(global|countries/[a-z_]+)|editorial:(reference|specialist|distinctive))$':{'type':'number','minimum':-3,'maximum':3}},'examples':[{'nature:evergreen':1.5,'media:video':-1,'editorial:distinctive':1}]}
langsProp=lambda d:arr({'$ref':'#/$defs/language'},d,30)
lane={'type':'object','title':'Lane','additionalProperties':False,'required':['name','share','from'],
 'description':'One ingredient of the feed. Lanes take turns while the reader scrolls: with shares 50/30/20, about 5 in 10 cards come from the first, 3 from the second and 2 from the third, interleaved and never in blocks. If a lane has nothing to show, its turns go to the others in proportion.\nORDER MATTERS: a story that fits two lanes belongs to the first one listed. Put the narrow lane before the broad one, or the broad one takes its stories.',
 'properties':{
  'name':{'type':'string','minLength':1,'maxLength':60,'description':'Short label the reader sees, in the reader\'s language: "Science", "Brasil". A label, not an explanation.'},
  'share':{'type':'number','exclusiveMinimum':0,'maximum':1000,'description':'Relative size of the lane. Shares need not add up to 100, but it is easiest to read when they do. Below about 5% a lane is a rare surprise (one card in twenty); two lanes of 40 with one of 20 feel balanced. "Mostly X" is 60 to 70, "some X" 20 to 30, "a little X" 5 to 10.'},
  'from':{'$ref':'#/$defs/condition'},
  'languages':langsProp('Replaces the feed\'s `languages` for this lane.'),
  'exclude':{'$ref':'#/$defs/exclude','description':'What never appears in this lane. The feed\'s own `exclude` still applies.'},
  'prefer':{'$ref':'#/$defs/prefer','description':'Preferences for this lane only, added to the feed\'s `prefer`.'},
  'discovery':{'type':'number','minimum':0,'maximum':1,'description':'Replaces the feed\'s `discovery` for this lane.'}}}
# How a feed is drawn. FormName.swift has the same names.
FORMS=[
('card','The plain card: picture, title below. 1 story of any kind.'),
('front-page','A wide photo opens, four headlines follow. 5 news stories, the first with its own wide photo.'),
('plates','Round photos on a table. 3 photos of food, no faces.'),
('shelf','Whole covers side by side. 4 book stories with upright or square pictures.'),
('records','Each cover is a record leaving its sleeve. 4 music stories; repeated covers will do.'),
('film-strip','Wide frames on black. 3 film stories with own pictures.'),
('portraits','Faces up close. 4 own photos with one face each.'),
('slanted','Slanted bands. 3 sports stories with own photos.'),
('postcards','White-bordered photos, scattered. 3 travel stories with own photos.'),
('horizon','A landscape, two stories below. 3 nature stories, the first with a large photo of animals or landscape.'),
('magnifier','A photo with a lens over its detail. 1 science story with a large photo and no face.'),
('field-notes','Rows with the picture as a specimen. 4 science stories with pictures.'),
('bench','Equal tiles to compare. 4 technology stories with own pictures.'),
('gallery-wall','Whole works, labelled. 3 arts stories with own pictures.'),
('album','Photos on a dark page, captioned. 3 history stories with own photos.'),
('questions','Large titles, questions first, small round faces. 3 stories of ideas with short titles.'),
('fading-titles','Titles that shrink down the page. 4 storytelling podcasts with short titles.'),
('comic','Panels with speech balloons. 3 humour stories with pictures and short titles.'),
('ledger','Short aligned lines. 5 money stories.'),
('level-select','One large screen, three small. 4 games stories, the first with a wide picture.'),
('title-behind','The title passes behind the subject. 1 photo of a clear subject, calm above; short title.'),
('text-around','The text flows around a cut-out object. 1 long article with a photo of one whole object.'),
('full-page','A photo fills the screen, title over its calm part. 1 large upright photo without text.'),
('melting-photo','The photo dissolves into the page. 1 large wide or square photo with a calm lower edge.'),
('bite','The title cuts a corner out of the photo. 1 own photo with a free lower corner.'),
('tall-column','A photo beside its title. 1 upright photo.'),
('object','A cover or poster, whole. 1 article with an upright picture with text in it.'),
('close-up','A detail, and the whole photo beside it. 1 article with a very large photo and no face.'),
('photo-essay','Three photos, each in its proportion. 3 own photos from one source.'),
('diptych','Two pictures side by side. 2 upright or square pictures from one source.'),
('full-photo','The photo edge to edge, with a caption. 1 own wide or square photo without text.'),
('framed-photo','Title first, then the photo with margins. 1 article with its own photo.'),
('cinema','The cover edge to edge on black. 1 video with its own cover.'),
('frames','The cover and three moments. 1 video that brings them.'),
('tall-poster','The poster fills the screen. 1 short upright video.'),
('stairs','Posters in steps, on black. 3 short upright videos.'),
('episode-cover','The art of that episode, whole. 1 podcast episode with its own art.'),
('cover-mosaic','Four covers. 4 episodes of one podcast, each with its own art.'),
('series','One small cover and the titles. 3 episodes of one podcast whose cover repeats.'),
('three-covers','Three covers in a row. 3 podcasts whose covers repeat.'),
('voice','The title larger than the cover. 1 podcast episode whose cover repeats.'),
('band','A thin strip, to rest. 1 podcast episode without its own picture.'),
('first-lines','The text starts right on the page. 1 long article without a picture.'),
('headline','Large type. 1 article without a picture, with a short title.'),
('poem','Titles set like verse. 4 articles from one source without pictures, with very short titles.'),
('notes','Short items together. 3 articles without pictures.'),
('small-pair','Two pictures share the width. 2 articles with small pictures.'),
('stamp','The picture stays small, the title leads. 1 article with a small or poor picture.'),
('title-and-thumb','A large title and a thumbnail. 1 featured story with a small or poor picture.'),
('lead-and-list','Titles that shrink, no pictures. 4 stories with repeated, poor or no pictures.'),
('duration-bars','Titles, each over a bar as long as its episode, not sorted. 4 podcast episodes.'),
('dates','Titles by day. 4 stories with repeated, poor or no pictures.'),
('title-columns','Short titles in two columns. 4 stories with repeated, poor or no pictures.'),
('mural','Photos fitted together, each in its proportion. 4 own pictures.'),
('beside','Picture and title side by side, changing sides. 2 own upright or square pictures.'),
('tall-pair','Two posters on black. 2 upright videos.'),
('quiet-photo','A photo and a small title, no effects. 1 own photo.'),
('fallback','Picture and title. 1 story of any kind, when nothing else fits.')]
GUIDE=[
('calm',{'base':'magazine','image':.65,'density':.35,'boldness':.15,'rhythm':{'opening':.6,'rest':.25,'settleAfter':2,'peakEvery':12},'never':['comic','questions','slanted','headline']}),
('dense',{'base':'magazine','image':.35,'density':1,'boldness':.4}),
('led by pictures',{'base':'magazine','image':1,'density':.2,'boldness':.8}),
('plain cards',{'base':'cards'}),
('podcasts as a list with bars by length, in their usual order',{'rules':[{'when':{'media':['audio']},'use':['duration-bars']}]}),
('a magazine but no comic',{'base':'magazine','never':['comic']}),
('plain cards, but faces in circles, three across',{'base':'cards','rules':[{'when':{'shows':['face'],'picture':['own']},'use':['faces']}],'custom':{'faces':{'arrange':'grid','columns':3,'count':3,'picture':{'shape':'circle','focus':'face'},'title':{'size':'small'},'background':'#f2c14e','needs':{'shows':['face']}}}})]
unit=lambda d:{'type':'number','minimum':0,'maximum':1,'description':d}
whole=lambda a,b,d:{'type':'integer','minimum':a,'maximum':b,'description':d}
oneOf=lambda values,d=None:{'enum':values.split()}|({'description':d} if d else {})
part=lambda props,d=None:{'type':'object','additionalProperties':False,'minProperties':1}|({'description':d} if d else {})|{'properties':props}
some=lambda values,d:{'type':'array','minItems':1,'uniqueItems':True,'items':{'enum':values.split()},'description':d}
formNames=lambda d,not_=None:{'type':'array','minItems':1,'uniqueItems':True,'items':{'type':'string'}|({'not':not_} if not_ else {}),'description':d}
weight={'type':'number','minimum':-3,'maximum':3}
FORM_NAME='^[a-z0-9-]{2,40}$'
story={'type':'object','additionalProperties':False,
 'description':'As `condition`, within the same limits; {} is every story. The phone works out what pictures show and may miss some.',
 'properties':{
  'topic':arr({'$ref':'#/$defs/topic'},'As in `condition`.'),
  'media':arr({'$ref':'#/$defs/media'},'A podcast is "audio".'),
  'picture':some('own repeated none small poor drawing','own: of this story. repeated: one cover for many stories. small, poor: cannot grow. drawing: a simple graphic.'),
  'shape':some('tall square wide','Of the picture.'),
  'shows':some('face food animal landscape building book vehicle text','Seen in the picture. text: writing inside it.'),
  'names':arr({'type':'string','minLength':2,'maxLength':120},'As in `condition`.',200),
  'titleOver':whole(1,500,'The title has more characters.'),
  'titleUnder':whole(1,500,'The title has fewer. 40 is short, 90 long. With titleOver, at least 2 above it.'),
  'longerThan':whole(0,1440,'Audio or video of more minutes. 0: any known duration.'),
  'all':{'type':'array','minItems':1,'maxItems':20,'items':{'$ref':'#/$defs/story'}},
  'any':{'type':'array','minItems':1,'maxItems':20,'items':{'$ref':'#/$defs/story'}},
  'not':{'$ref':'#/$defs/story'}}}
ownForm={'type':'object','additionalProperties':False,'properties':{
 'name':{'type':'string','minLength':1,'maxLength':80,'description':'In the reader\'s language.'},
 'arrange':oneOf('stack grid mural side zigzag cascade','stack: one below the other. grid: equal columns. mural: fitted together, uncut. side: picture beside title. zigzag: side, alternating. cascade: each further in.'),
 'count':whole(1,6,'Stories on the page.'),
 'columns':whole(1,3,'Only in a grid.'),
 'lead':{'type':'boolean','description':'The first story is larger.'},
 'picture':{'description':'false for none, or how it is drawn. A picture with text in it is never cut.','oneOf':[{'const':False},part({
  'shape':oneOf('own 1:1 4:5 3:2 16:9 2:1 circle','own: uncut.'),
  'focus':oneOf('subject face','What a cut keeps.'),
  'size':oneOf('small half full','Of the width.'),'frame':oneOf('none white black shadow round','white, black: a border. round: the corners.'),
  'tilt':{'type':'number','minimum':-10,'maximum':10,'description':'Degrees.'}})]},
 'title':part({'place':oneOf('above below over','over: on the picture, so not with "picture": false.'),'size':oneOf('small medium large huge descending','descending: each smaller.'),'align':oneOf('left center right')}),
 'background':{'type':'string','pattern':'^(paper|picture|black|white|#[0-9A-Fa-f]{6})$','description':'paper: the page. picture: a color from the picture. Or a color, "#f2c14e". The app keeps type readable.'},
 'measure':oneOf('duration date','duration: a bar as long as the episode; not if `needs` lets in only text or forum. date: the day.'),
 'energy':unit('Strength of the page. 0.2 rests, 0.5 normal, 1 opens the feed.'),
 'weight':{'type':'number','minimum':0,'maximum':100,'description':'Strength as a candidate. The app\'s own: 60 to 95.'},
 'needs':{'$ref':'#/$defs/story','description':'Only stories like this enter the form.'},
 'why':{'type':'string','minLength':1,'maxLength':200,'description':'Why the page is like this, for the reader.'}}}
look={'type':'object','additionalProperties':False,'minProperties':1,
 'description':"""How stories are drawn, never which ones enter: that is for `lanes`. What is left out stays as in the app.
Pages have 1 to 6 stories, each page in a FORM from `form` or `custom`. A form without its material (three food photos, four episodes) is never forced: the stories get another one, and the app says when a rule found nothing.
Grave news (death, war, disaster, disease) is never dressed up: always a sober form, on paper with the whole picture.

FROM A WISH TO A LOOK
"""+'\n'.join(f'- {wish}: {json.dumps(value,separators=(",",":"))}' for wish,value in GUIDE)+"""
Change only what was asked. Not at all = `never`; more or less often = `forms`; this kind of story like that = `rules`; a page the app does not have = `custom`.""",
 'properties':{
  'base':oneOf('cards magazine','cards: plain cards in order of arrival, other forms only by a rule; image, density, boldness, variety and rhythm change nothing. magazine: the app chooses among all forms.'),
  'image':unit('How much pictures lead. 0 type, 1 pictures.'),
  'density':unit('Stories per screen. 0 one at a time, 1 many.'),
  'boldness':unit('Strength of color, cuts and type. 0.15 quiet, 0.8 loud.'),
  'variety':unit('How long until a form returns. Only at the top.'),
  'rhythm':part({'opening':unit('Strength at the start.'),'rest':unit('Strength afterwards.'),'settleAfter':whole(0,40,'Screens until the opening ends.'),'peakEvery':whole(0,40,'Then a strong page every so many screens. 0: none.')},'Only at the top.'),
  'sets':part({'reach':whole(1,120,'Stories ahead to look through for a page. 60 is normal; less keeps the order of arrival.')},'Only at the top.'),
  'forms':{'type':'object','additionalProperties':False,'minProperties':1,'description':'Form to weight, -3 to 3: more or less often, never excluded. In a lane, 0 cancels the feed\'s weight. Example: {"plates": 1.5}.','patternProperties':{FORM_NAME:weight}},
  'never':formNames('Forms that must not appear, even if a rule asks; not card or fallback, the last way out.',not_={'enum':['card','fallback']}),
  'rules':{'type':'array','minItems':1,'maxItems':30,'description':'A story like `when` is drawn in a form of `use`. The first rule that fits counts: narrow ones first.','items':{'type':'object','additionalProperties':False,'required':['when','use'],'properties':{'when':{'$ref':'#/$defs/story'},'use':formNames('From `form` or `custom`, also the `custom` of the top; not all in `never`.')}}},
  'custom':{'type':'object','additionalProperties':False,'minProperties':1,'maxProperties':20,'description':'New forms, named unlike `form`: 2–40 lowercase letters, digits, hyphens. With cards they need a rule.','patternProperties':{FORM_NAME:ownForm}},
  'prefer':{'type':'object','additionalProperties':False,'minProperties':1,'description':'As `forms`, by trait: lead (picture/type), size (screen share), company (alone/grouped), tone (color and type strength).','patternProperties':{'^(lead:(picture|type)|size:(large|small)|company:(alone|grouped)|tone:(bold|quiet))$':weight}}}}
WHOLE_FEED={k:False for k in('variety','rhythm','sets')}
lane['properties']['look']={'$ref':'#/$defs/look','description':'It replaces only the fields it writes; `forms`, `custom` and `prefer` join the feed\'s, name by name; `never` or `rules` replaces the feed\'s whole list. `variety`, `rhythm` and `sets` are refused here.','properties':WHOLE_FEED}
one=lambda pairs:[{'const':a,'description':b} for a,b in pairs]
N=lambda k,v:n(V[k][v])+' sources. '
schema={
'$schema':'https://json-schema.org/draft/2020-12/schema','$id':'https://feedmine.app/schema/recipe-1.json','title':'FeedMine feed recipe',
'description':f'''A recipe is the complete algorithm of one feed in FeedMine, a news reader for iPhone. Whoever has this file has the whole feed: which publications and stories may enter, in what proportion, and what goes first. It is plain data: nothing in it runs as code.

WHAT FEEDMINE IS. The app carries a catalogue of {n(total)} public sources (articles, podcasts, YouTube channels, a few forums) from {len(countries)} countries and territories. It reads their feeds on the phone and shows them as one endless page, of plain cards or laid out like a magazine. It has no account and no server that ranks anything: this recipe does the ranking.

HOW A FEED IS MADE FROM A RECIPE.
1. Each lane selects its pool with `from`.
2. Whatever `exclude` names is dropped.
3. Inside each lane, `prefer` and `discovery` decide which sources go first; recent stories come before old ones.
4. Lanes take turns according to `share`.
5. The app always does the following by itself, so never try to write it: it does not repeat what was already seen, spreads different sources and formats, honours sources and words the reader blocked in the app, and gives an empty lane's turns to the others.

HOW TO WRITE A GOOD RECIPE FROM A REQUEST.
1. List what the person wants, wants less of, and refuses. "Wants" become lanes, "less" becomes a small share or a negative `prefer`, "refuses" becomes `exclude`, or `not` when it concerns one lane only. Named publications become `names`.
2. Use 2 to 6 lanes. One lane per intention, not one per keyword.
3. Set `languages` to those the person reads. The language they wrote in is a safe start.
4. Give shares according to how strongly each thing was asked for.
5. Prefer the simplest condition that does the job, then check: could this lane be empty? Would the first lane swallow the second?
6. Consider one small lane (5 to 15) of something nearby but unexpected, unless the person wants only one subject.
7. If the request is vague, make sensible choices and deliver; ask at most one question, and only when the answer would change the lanes.
8. When you are given an existing recipe to change, keep everything the person did not mention exactly as it is, including names, order and the proportion of the old lanes to each other.
9. How the feed looks goes in `look`, and only when the person asks for it.

HOW TO COMBINE RECIPES ("60% mine, 40% Ana's"). Nothing of one may leak into the other. For each recipe: (a) divide each lane's share by the sum of its own recipe's shares and multiply by that recipe's part, so lanes of 70 and 30 at 60% become 42 and 18; (b) move its top-level `languages`, `exclude`, `prefer` and `discovery` down into each of its lanes, joining them with what the lane already has (words are united, two `matching` go in an `any`, weights for the same key are added and, if a sum passes 3, scale all of that lane's weights together, a lane's own `languages` or `discovery` wins), and its top-level `look` too, filling only what the lane's own `look` does not say, then without the rules whose forms are all in that lane's `never`; (c) list all lanes, the more specific ones first. Leave at the top only what is identical in all of them, and the `rhythm`, `sets` and `variety` of the largest part (the first on a tie), which no lane can have; a `look` weight of 0 stays in its lane. Two different `custom` forms with one name are both kept: rename the second (`faces-2`, or the next free number), also in the `rules`, `forms` and `never` that name it. If one `look` still holds more than 20 `custom`, tell the person instead of cutting any. Keep lane names as they were. Give the result a new name.

WHAT A RECIPE CANNOT SAY. Tone or sentiment ("only positive news"), truthfulness, writing quality, political leaning, popularity, paywalls, time of day. Nor can it select stories by length: `look` can only draw them differently. Do not fake these with invented fields. Approximate honestly (calm = nature evergreen; in depth = editorial:specialist) and tell the person, outside of the JSON, what is only an approximation.

HOW TO ANSWER. One JSON object in a code block, valid against this schema, with no comments, no trailing commas and no extra fields: an unknown field makes the app refuse the recipe. The file holds only the feed's parameters. Reasons, sources of a choice and notes about the person never go in it; say them outside of the block, in one to three short sentences spoken to the person, in the language THEIR REQUEST was written in. That may differ from the languages of the feed and from this English text.''',
'type':'object','additionalProperties':False,'required':['format','version','name','lanes'],
'properties':{
 'format':{'const':'feedmine.recipe','description':'Always exactly this. It is how the app recognises the file.'},
 'version':{'const':1,'description':'Version of this format. Always 1.'},
 'name':{'type':'string','minLength':1,'maxLength':80,'description':'Name of the feed as the reader sees it, in their language. Short and concrete: "Quiet mornings", "Ciência e Brasil".'},
 'languages':langsProp('Languages the reader wants to read, as two-letter codes. Applies to every lane that does not set its own. Leave it out to accept all languages, which is rarely what a person wants. Do not add a language the person did not mention only to have more sources. About a third of the sources do not state a language; the app judges those by their country and by the text of the story.'),
 'lanes':{'type':'array','minItems':1,'maxItems':50,'items':{'$ref':'#/$defs/lane'},'description':'The ingredients, in order of priority for stories that fit more than one. A feed that follows a single subject has one lane.'},
 'prefer':{'$ref':'#/$defs/prefer'},
 'discovery':{'type':'number','minimum':0,'maximum':1,'default':0.5,'description':'How far the feed strays from `prefer` INSIDE the lanes. 0 keeps to the preferred sources, 1 almost ignores the preferences and gives every allowed source a chance. It never brings in anything a lane does not allow. 0.2 for "only what I like", 0.5 normal, 0.8 for "surprise me". No effect without `prefer`.'},
 'exclude':{'$ref':'#/$defs/exclude'},
 'look':{'$ref':'#/$defs/look'}},
'examples':[],
'$defs':{'lane':lane,'condition':cond,'exclude':exclude,'prefer':prefer,'look':look,'story':story,
 'form':{'description':'Closed list: what each looks like, then the material it needs.','oneOf':one(FORMS)},
 'topic':{'title':'Topics and subtopics','description':'Closed list. Use the counts by language to see whether a lane will have enough sources. "unstated" sources do not say their language; the app keeps those whose country or stories fit the feed. A language that is not in a line has fewer sources than those listed.','oneOf':topicDefs},
 'region':{'title':'Region','description':'Closed list. Country names are in English with underscores: "countries/united_kingdom", "countries/usa", "countries/south_korea", "countries/uae". A country missing here has no local sources; use `about` with its name.','enum':['global']+['countries/'+c for c in sorted(countries)]},
 'language':{'title':'Language code','type':'string','pattern':'^[a-z]{2,3}$','description':'ISO 639 code without country: "pt", never "pt-BR". Sources that state each of the larger ones: '+langText+'. Others work too and have fewer.','examples':['en','pt']},
 'media':{'title':'Format','oneOf':one([('text',N('MediaKind','text')+'Articles, news, blogs.'),('audio',N('MediaKind','audio')+'Podcasts.'),('video',N('MediaKind','video')+'YouTube channels.'),('forum',N('MediaKind','forum')+'Practically none: do not build a lane on it.')])},
 'nature':{'title':'How the content ages','oneOf':one([('periodic',N('Nature','periodic')+'Regular editions: weekly podcasts, columns, magazines.'),('current-sensitive',N('Nature','current-sensitive')+'News that is old tomorrow.'),('evergreen',N('Nature','evergreen')+'Still worth reading next year: essays, explanations, history.'),('personal',N('Nature','personal')+'One person\'s blog or diary.'),('archive',N('Nature','archive')+'Closed collections. Practically none.')])},
 'activity':{'title':'How often it posts','oneOf':one([('prolific',N('Activity','prolific')+'Several posts a day.'),('active',N('Activity','active')+'Posts regularly.'),('quiet',N('Activity','quiet')+'Posts now and then.'),('dormant',N('Activity','dormant')+'No recent posts when the catalogue was made. Its old stories may still be good.'),('unknown',N('Activity','unknown')+'Not known.')])}}}
ex=[
 {'format':'feedmine.recipe','version':1,'name':'Manhã sem barulho','languages':['pt','en'],'lanes':[
  {'name':'Baleias','share':10,'from':{'about':['baleia','baleias','whale','whales']}},
  {'name':'Ciência','share':50,'from':{'topic':['technology-science/earth-life-sciences','technology-science/space-astronomy'],'minQuality':70}},
  {'name':'Brasil','share':30,'from':{'region':['countries/brazil'],'not':{'any':[{'topic':['sports','entertainment/true-crime-mystery','entertainment/celebrity-gossip']},{'media':['video']}]}},'exclude':{'words':['homicídio','assassinato']}},
  {'name':'Fora da bolha','share':10,'from':{'topic':['arts-culture/architecture-design','arts-culture/mythology-folklore']}}],
  'prefer':{'nature:evergreen':1.5,'editorial:distinctive':0.5},'discovery':0.5,'exclude':{'matching':{'topic':['religion-spirituality']},'words':['horóscopo','cupom']}},
 {'format':'feedmine.recipe','version':1,'name':'Ideas, slowly','languages':['en'],'lanes':[
  {'name':'My favourites','share':35,'from':{'names':['Quanta Magazine','Aeon','99% Invisible']}},
  {'name':'Ideas and history','share':40,'from':{'any':[{'topic':['education-knowledge/law-ideas','education-knowledge/history']},{'tags':['philosophy','essays']}]}},
  {'name':'Design','share':25,'from':{'topic':['arts-culture/architecture-design']}}],
  'prefer':{'nature:evergreen':1.5,'editorial:specialist':1},'discovery':0.4},
 {'format':'feedmine.recipe','version':1,'name':'Climate and the Amazon','languages':['en','pt','es'],'lanes':[{'name':'Climate and the Amazon','share':100,'from':{'all':[{'about':['climate','clima','deforestation','desmatamento','deforestación']},{'about':['Amazon rainforest','Amazônia','Amazonía']}]}}]},
 {'format':'feedmine.recipe','version':1,'name':'World news, fast','languages':['en'],'lanes':[
  {'name':'World','share':60,'from':{'topic':['news-current-affairs/world-news'],'media':['text'],'maxAgeHours':24}},
  {'name':'Economy','share':25,'from':{'topic':['news-current-affairs/economy-markets'],'maxAgeHours':48}},
  {'name':'A French view','share':15,'languages':['fr'],'from':{'region':['countries/france'],'topic':['news-current-affairs'],'maxAgeHours':48}}],
  'prefer':{'editorial:reference':1.5},'discovery':0.3}]
schema['examples']=ex
text=json.dumps(schema,ensure_ascii=False,indent=2)
if '--check' in sys.argv[1:]:
    if not os.path.exists(OUT) or open(OUT,encoding='utf-8').read()!=text:
        sys.exit(f'{os.path.relpath(OUT,ROOT)} does not match the catalogue: run scripts/recipe_schema.py')
else:
    open(OUT,'w',encoding='utf-8').write(text)
    print('bytes',len(text.encode()),'compact',len(json.dumps(schema,ensure_ascii=False,separators=(',',':'))),'topics',len(topicDefs),'countries',len(countries))
