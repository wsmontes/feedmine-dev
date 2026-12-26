#!/usr/bin/env python3
"""Writes the feedmine.app site: the pages in English and Portuguese, and the list the finder searches.

    python3 website/build.py [destination]        default: website/feedmine.app

The names in the mark come from `editorial/showcase`, and the finder's list from the catalogue the app ships.
Once the app is on the App Store, put its address in STORE and build again.
"""
import csv, html, json, math, re, sqlite3, sys
from pathlib import Path
from urllib.parse import urlsplit

HERE = Path(__file__).resolve().parent
REPO = HERE.parent
OUT = Path(sys.argv[1]) if len(sys.argv) > 1 else HERE / "feedmine.app"
CATALOG = REPO / "feedmine/Resources/FeedEngine/catalog.sqlite"
STORE = ""  # https://apps.apple.com/app/id6793279758 once it is released
MAIL = "wawasoftbc@gmail.com"

# The zigzag of the brand's symbol, open at the ends so that it runs off the page.
ZIGZAG = [(-160, 40), (307, 635), (440, 389), (584, 635), (718, 410), (819, 533), (870, 595)]

T = {
    "en": dict(
        lang="en", path="", other="pt/", other_name="Português",
        title="Feedmine", description="A free iPhone reader for independent articles, podcasts and videos.",
        h1="Good things to read, hear and watch, from people you have not met yet",
        lead="Feedmine is a free iPhone app. It brings articles, podcasts and videos from {n} public sources into one feed, "
             "straight from the people who make them.",
        soon="Coming soon to the App Store", get="Get Feedmine on the App Store", find_link="Is your work in it?",
        mark="Some of the sources chosen by hand",
        how="One feed for everything you follow",
        rows=[
            ("feed", "It starts well", "The first feed is made of sources we picked by hand, with science next to cooking next to "
             "history. Turn Higher Quality off and the whole catalogue comes in."),
            ("filters", "You decide what comes", "Choose languages, countries, topics, and whether you want to read, listen or watch. "
             "Add any site, podcast or channel of your own."),
            ("saved", "It stays with you", "No account, no ads of ours, and we never see what you read. Your history and saved stories "
             "stay on your iPhone."),
        ],
        find="Is your work in Feedmine?",
        find_lead="Look for your site, podcast or channel by name or address.",
        label="Name or address", button="Search", all="Browse the whole catalogue", loading="Loading the list of sources",
        none="Nothing found for “{q}”. Send us the address and we will take a look.", failed="The list did not load. Check your connection and search again.",
        one="1 found", found="{n} found", more="Showing the first {n}. Add another word to narrow it down.", short="Type at least 2 letters.",
        in_="Your work stays yours", in_text="Every card shows who made it and leads to your own page. Podcasts play from your own "
            "server, so your downloads count, and videos open on YouTube. Feedmine sells nothing around them.",
        ask_in="Suggest a source", ask_out="Ask to leave", ask_text="To add your work or take it out, one e-mail is enough.",
        privacy="Privacy", support="Support", code="Source code", by="Made by Wawasoft in Victoria, Canada",
    ),
    "pt": dict(
        lang="pt-BR", path="pt/", other="", other_name="English",
        title="Feedmine", description="Um leitor gratuito para iPhone com artigos, podcasts e vídeos independentes.",
        h1="Coisas boas para ler, ouvir e ver, de gente que você ainda não conhece",
        lead="O Feedmine é um app gratuito para iPhone. Ele reúne artigos, podcasts e vídeos de {n} fontes públicas num só feed, "
             "direto de quem faz.",
        soon="Em breve na App Store", get="Baixar o Feedmine na App Store", find_link="Seu trabalho está nele?",
        mark="Algumas das fontes escolhidas à mão",
        how="Um só feed para tudo o que você acompanha",
        rows=[
            ("feed", "Começa bem", "O primeiro feed é feito de fontes que escolhemos à mão, com ciência ao lado de cozinha ao lado de "
             "história. Desligue Maior qualidade e entra o catálogo inteiro."),
            ("filters", "Você decide o que chega", "Escolha idiomas, países, assuntos e se quer ler, ouvir ou ver. Adicione "
             "qualquer site, podcast ou canal seu."),
            ("saved", "Fica com você", "Sem conta, sem anúncios nossos, e nós nunca vemos o que você lê. Seu histórico e o que você salvou "
             "ficam no seu iPhone."),
        ],
        find="Seu trabalho está no Feedmine?",
        find_lead="Procure seu site, podcast ou canal pelo nome ou endereço.",
        label="Nome ou endereço", button="Procurar", all="Explorar o catálogo inteiro", loading="Carregando a lista de fontes",
        none="Nada encontrado para “{q}”. Mande o endereço e nós olhamos.", failed="A lista não carregou. Confira a conexão e procure de novo.",
        one="1 encontrada", found="{n} encontradas", more="Mostrando as primeiras {n}. Acrescente outra palavra para chegar mais perto.", short="Digite ao menos 2 letras.",
        in_="Seu trabalho continua seu", in_text="Todo card mostra quem fez e leva à sua página. Os podcasts tocam do seu próprio "
            "servidor, então seus downloads contam, e os vídeos abrem no YouTube. O Feedmine não vende nada em volta deles.",
        ask_in="Sugerir uma fonte", ask_out="Pedir para sair", ask_text="Para entrar ou sair, basta um e-mail.",
        privacy="Privacidade", support="Ajuda", code="Código-fonte", by="Feito pela Wawasoft em Victoria, Canadá",
    ),
}


def names(file):
    seen = []
    for row in csv.DictReader(open(REPO / f"editorial/showcase/{file}.csv", encoding="utf-8")):
        name = row["title"].strip()
        # Titles cut by a comma, sections of a newspaper and feed jargon say nothing in a drawing.
        if '"' in name or "|" in name or ">" in name or "RSS" in name or not 4 <= len(name) <= 30 or name in seen:
            continue
        seen.append(name)
    return seen


def lanes(chosen, count=6):
    """The names dealt to parallel lines, so that neighbours come from different themes."""
    step = 37
    while len(chosen) % step == 0:
        step += 2
    dealt = [chosen[(i * step) % len(chosen)] for i in range(len(chosen))]
    return [dealt[i::count] for i in range(count)]


def beside(points, away):
    """The line that runs `away` from the zigzag all along it, bends included."""
    out = []
    normals = []
    for (x0, y0), (x1, y1) in zip(points, points[1:]):
        long = math.hypot(x1 - x0, y1 - y0)
        normals.append((-(y1 - y0) / long, (x1 - x0) / long))
    for i, (x, y) in enumerate(points):
        a, b = normals[max(i - 1, 0)], normals[min(i, len(normals) - 1)]
        scale = away / (1 + a[0] * b[0] + a[1] * b[1])
        out.append((x + (a[0] + b[0]) * scale, y + (a[1] + b[1]) * scale))
    return out


def mark(lang):
    pt = names("pt")
    en = names("en")
    chosen = en if lang == "en" else [n for pair in zip(pt, en) for n in pair]
    out = []
    all_lanes = lanes(chosen)
    for i, lane in enumerate(all_lanes):
        d = "M" + " L".join(f"{x:.1f} {y:.1f}" for x, y in beside(ZIGZAG, ((len(all_lanes) - 1) / 2 - i) * 22))
        text = "   ".join(lane)
        out.append(f'<path id="l{i}" d="{d}"/><text><textPath href="#l{i}">{html.escape(text)}</textPath></text>')
    d = "M" + " L".join(f"{x} {y}" for x, y in ZIGZAG)
    return f"""<svg class="mark" viewBox="0 130 1024 590" preserveAspectRatio="xMidYMid slice" role="img" aria-label="{html.escape(T[lang]['mark'])}">
<defs><linearGradient id="g" x1="0" y1="200" x2="950" y2="700" gradientUnits="userSpaceOnUse"><stop offset="0" stop-color="#ee5f38"/><stop offset="1" stop-color="#d9352b"/></linearGradient>
<mask id="m" maskUnits="userSpaceOnUse" x="-300" y="-100" width="1400" height="1000"><path d="{d}" stroke="#fff" stroke-width="150" stroke-linecap="round" stroke-linejoin="round" fill="none"/></mask></defs>
<path d="{d}" stroke="url(#g)" stroke-width="150" stroke-linecap="round" stroke-linejoin="round" fill="none"/>
<circle cx="905" cy="345" r="60" fill="#d9352b"/>
<g class="names" mask="url(#m)">{''.join(out)}</g></svg>"""


def page(lang, total):
    t = T[lang]
    up = "../" if t["path"] else ""
    e = html.escape
    n = f"{total // 1000}.000" if lang == "pt" else f"{total // 1000},000"
    action = (f'<a class="button" href="{STORE}">{e(t["get"])}</a>' if STORE else f'<p class="soon">{e(t["soon"])}</p>')
    rows = "".join(
        f'<li><img src="{up}img/{image}.webp" width="540" height="1172" alt="" loading="lazy"><h3>{e(title)}</h3><p>{e(text)}</p></li>'
        for image, title, text in t["rows"])
    words = {k: t[k] for k in ("loading", "none", "failed", "one", "found", "more", "short")}
    return f"""<!doctype html>
<html lang="{t['lang']}">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>{e(t['title'])}</title>
<meta name="description" content="{e(t['description'])}">
<link rel="canonical" href="https://feedmine.app/{t['path']}">
<link rel="alternate" hreflang="en" href="https://feedmine.app/">
<link rel="alternate" hreflang="pt" href="https://feedmine.app/pt/">
<meta property="og:title" content="{e(t['title'])}">
<meta property="og:description" content="{e(t['description'])}">
<meta property="og:image" content="https://feedmine.app/img/icon.png">
<link rel="icon" href="{up}img/icon.png">
<link rel="apple-touch-icon" href="{up}img/icon.png">
<link rel="stylesheet" href="{up}site.css">
</head>
<body>
<header>
<a class="brand" href="./"><img src="{up}img/symbol.svg" width="44" height="44" alt="">Feedmine</a>
<a href="{up}{t['other'] or './'}" hreflang="{'pt' if lang == 'en' else 'en'}">{t['other_name']}</a>
</header>
<main>
<section class="hero">
<div class="say">
<h1>{e(t['h1'])}</h1>
<p>{e(t['lead'].format(n=n))}</p>
<div class="act">{action}<a href="#find">{e(t['find_link'])}</a></div>
</div>
{mark(lang)}
</section>
<section class="how">
<h2>{e(t['how'])}</h2>
<ul>{rows}</ul>
</section>
<section class="find" id="find">
<div>
<h2>{e(t['find'])}</h2>
<p>{e(t['find_lead'])}</p>
<form id="finder" role="search"><label for="q">{e(t['label'])}</label>
<div><input id="q" name="q" type="search" autocomplete="off" autocapitalize="off" spellcheck="false"><button>{e(t['button'])}</button></div></form>
<p id="said" role="status"></p>
<ul id="hits"></ul>
<p class="mails"><a href="https://wawasoft.net/catalog/">{e(t['all'])}</a></p>
</div>
<div class="yours">
<h2>{e(t['in_'])}</h2>
<p>{e(t['in_text'])}</p>
<p>{e(t['ask_text'])}</p>
<p class="mails"><a href="mailto:{MAIL}?subject=Feedmine%3A%20{e(t['ask_in']).replace(' ', '%20')}">{e(t['ask_in'])}</a><a href="mailto:{MAIL}?subject=Feedmine%3A%20{e(t['ask_out']).replace(' ', '%20')}">{e(t['ask_out'])}</a></p>
</div>
</section>
</main>
<footer>
<p>{e(t['by'])}</p>
<nav><a href="https://wawasoft.net/privacy/">{e(t['privacy'])}</a><a href="https://wawasoft.net/support/">{e(t['support'])}</a><a href="https://github.com/wawasoft/feedmine">{e(t['code'])}</a><a href="mailto:{MAIL}">{MAIL}</a></nav>
</footer>
<script id="words" type="application/json">{json.dumps({**words, 'list': up + 'sources.txt', 'locale': t['lang']}, ensure_ascii=False)}</script>
<script src="{up}find.js"></script>
</body>
</html>
"""


def main():
    db = sqlite3.connect(f"file:{CATALOG}?mode=ro", uri=True)
    rows = db.execute("select title, request_url from catalog_source").fetchall()
    lines = set()
    for title, url in rows:
        parts = urlsplit(url)
        host = parts.netloc.lower().removeprefix("www.")
        title = re.sub(r"\s+", " ", html.unescape(title or "")).strip()[:90]
        # A channel's address is a number to its owner: the name is what they will type.
        host = "YouTube" if "youtube.com" in host else host
        lines.add(f"{title or host}\t{host}")
    (OUT / "pt").mkdir(parents=True, exist_ok=True)
    (OUT / "sources.txt").write_text("\n".join(sorted(lines, key=str.casefold)), encoding="utf-8")
    for lang in T:
        (OUT / T[lang]["path"] / "index.html").write_text(page(lang, len(rows)), encoding="utf-8")
    print(f"{OUT}: {len(rows)} sources, {len(lines)} lines in the finder")


main()
