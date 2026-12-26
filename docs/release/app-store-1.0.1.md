# FeedMine 1.0.1: texts for App Store Connect

Written 2026-12-25 from the code on `feat/1.0.1`. Drafts: nothing here has been sent to Apple.

## What's New, en-US

```text
- Your feed now opens with sources chosen by hand, mixed by subject. Turn off Higher Quality in Filters to see everything.
- Ask Siri for today's news, find a story, or hear what you saved. Shortcuts for Claude and ChatGPT are in Settings.
- Open podcasts in Apple Podcasts, videos in YouTube and articles in your browser, if you prefer.
- Search looks through more sources and keeps going when you ask it to.
- The list of sources updates without a new version of the app.
- Report a source from any card.
- Faster opening, smoother scrolling, and sources you import now stay in your list.
```

## What's New, pt-BR

```text
- O feed agora abre com fontes escolhidas à mão, com assuntos variados. Desligue Maior qualidade nos Filtros para ver tudo.
- Peça à Siri as notícias de hoje, procure uma história ou ouça o que você salvou. Os atalhos para Claude e ChatGPT estão nos Ajustes.
- Abra podcasts no Apple Podcasts, vídeos no YouTube e artigos no seu navegador, se preferir.
- A busca procura em mais fontes e continua quando você pede.
- A lista de fontes se atualiza sem precisar de uma nova versão do app.
- Denuncie uma fonte em qualquer card.
- Abertura mais rápida, rolagem mais lisa, e as fontes que você importa agora ficam na sua lista.
```

## Review notes

Replaces the Notes of 1.0, whose item 4 says there is no AI service and does not mention the catalog download.

```text
FeedMine is a reader for public RSS feeds, podcasts and YouTube channels. No login, credentials or sample files are needed. An internet connection is required. On first launch, tap "Start broad" to go straight to the feed.

NEW IN 1.0.1, AND WHERE TO FIND IT
1. Hand-picked start. With no filter, the feed opens with sources from our editorial selection. Filters > Higher Quality turns this off.
2. Siri, Spotlight and Shortcuts. "Siri, today's news in FeedMine", "find stories in FeedMine", "my saved stories in FeedMine", "stories I opened in FeedMine". They read what is already stored on the device.
3. Shortcuts for Claude and ChatGPT. Settings > Talk to your news > Add shortcut. The app has no AI of its own and contacts no AI service. It hands the reader a signed Apple shortcut. When the reader runs it, Shortcuts passes the question and up to 12 matching stories (title, source, excerpt, link) to the assistant app that the reader has installed. An alert says this and asks for agreement before the shortcut is added. Nothing is sent if the reader does not add and run it.
4. Open elsewhere. Touch and hold a card, or use Settings, to open podcasts in Apple Podcasts, videos in YouTube and articles in the default browser.
5. Catalog updates. The app downloads its list of public sources (OPML files: names, addresses, topics) from our public GitHub repository, https://github.com/wawasoft/feed-repository. The list is signed and the app rejects one whose signature does not match. It contains data only, no code, and does not change the app's features.
6. Report a source. Touch and hold a card > Report This Source opens an e-mail to us with the source already named. Settings also turns any source off.
7. Settings > Privacy now links to the policy on the web.

CATALOG
We reviewed the catalog again for this version and removed sources that offered unlicensed films, sport streams, music, books or cracked software. Publishers may ask to be removed by writing to wawasoftbc@gmail.com.

EXTERNAL SERVICES
- Each publisher's public feeds, pages, images and audio, requested directly by the device. Some publishers still use http, so the app allows such loads (NSAllowsArbitraryLoads).
- YouTube: public channel feeds and thumbnails. Videos open on YouTube's own page. YouTube sometimes refuses channel feeds (HTTP 503) from a network; the app then shows fewer videos.
- Apple's iTunes Search and Lookup APIs, for podcast addresses.
- GitHub, for the list of sources.
The app has no accounts, purchases, analytics or tracking, and no advertising of its own. Publishers may show their own ads in their pages, episodes and videos. We run no server that receives user data. Reading history and preferences stay on the device.

Background audio plays podcasts. Background fetch refreshes feeds.

Support: https://wawasoft.net/support/
Privacy policy: https://wawasoft.net/privacy/
```

## App Privacy answers

Still Data Not Collected and no tracking: the developer receives nothing. Reports and feedback are e-mails that the
reader writes and sends.
