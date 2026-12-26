# FeedMine 1.0.1: texts for App Store Connect

**Plan of 2026-12-25 (the owner agreed):** 1.0.1 (74) replaces 1.0 (63) in review and is the first public version.
Order: the recording is of 73 (74 changes only the list of sources); 1.0 (63) leaves the queue, the version number becomes
1.0.1, build 74, the texts, the pictures and the recording go in, and it is sent only on the owner's final yes.
Release stays manual. A first version has no "What's New": those texts below are for an update, if 63 is approved first.

Written 2026-12-25 from the code on `feat/1.0.1`. **Sent to Apple on 2026-12-25 at 11:47 PM (Vancouver):** 1.0 (63) removed, 1.0.1 (74) submitted with this
description, these notes, the four pictures and the recording. "What's New" was not used: this is a first version.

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

## Description, en-US (first public version)

```text
Feedmine is a free, open-source reader for the web. It brings articles, podcasts and videos from 77,000+ public sources into one feed, straight from the people who make them.

No account, no ads of ours, and we never see what you read.

• Start with sources chosen by hand, mixed by subject, or open the whole catalog
• Read articles, play podcasts and watch videos in one place
• Choose by topic, format, language and country
• Search sources and stories, and follow a term as a feed of its own
• Build collections and save what you want to keep
• Add any feed address or import OPML
• Ask Siri for today's news, or use the shortcuts for Claude and ChatGPT
• Open podcasts in Apple Podcasts, videos in YouTube and articles in your browser, if you prefer
• Your reading history and preferences stay on your device

Feedmine is maintained by Wawasoft. Publishers and creators keep all rights to their work, and may show their own ads in it. To add or remove a source, write to wawasoftbc@gmail.com.
```

Promotional text, keywords and addresses stay as they are in App Store Connect.

## Pictures

`screenshots-1.0.1/`, 1320 x 2868, in this order: feed, search, filters, source page. They replace the three of 1.0.

## Review notes (first public version)

```text
We removed 1.0 (63) from the queue and replaced it with 1.0.1 (74). The attached recording was made on a physical iPhone with 1.0.1 (73). Build 74 has the same features; only the list of sources changed. The recording has two cuts: an article page where the publisher showed its own gambling ad, and the Mail app's account setup, because that iPhone has no mail account.

FeedMine is a free reader for public RSS feeds, podcasts and YouTube channels, for adults and older teenagers (16+). No login, credentials or sample files are needed. An internet connection is required. The app has no accounts, no purchases and no content posted by users.

HOW TO TRY IT
1. First launch: tap "Start broad" to go straight to the feed. The first page can take some seconds while sources answer.
2. Tap a card to read, watch or play. Podcasts keep playing in the background, with Lock Screen controls.
3. Search, bookmarks, filters and the More menu are at the top. With no filter, the feed opens with our editorial selection; Filters > Higher Quality turns it off.
4. Touch and hold a card > Report This Source opens an e-mail to us naming the source. Any source can also be turned off.
5. Siri and Spotlight: "today's news in FeedMine", "find stories in FeedMine". They read what is already on the device.
6. Shortcuts for Claude and ChatGPT: Settings > Talk to your news > Add shortcut. The app has no AI of its own and contacts no AI service. When the reader runs the shortcut, Apple's Shortcuts app passes the question and up to 12 matching stories (title, source, excerpt, link) to the assistant app the reader has installed. An alert says this and asks for agreement first.
7. Settings > Open in Other Apps: podcasts, videos and articles can open in Apple Podcasts, YouTube and the default browser.

EXTERNAL SERVICES
- Each publisher's public feeds, pages, images and audio, requested directly by the device. Some publishers still use http, so the app allows such loads (NSAllowsArbitraryLoads).
- YouTube: public channel feeds and thumbnails. Videos open on YouTube's own page. YouTube sometimes refuses channel feeds (HTTP 503) from a network; the app then shows fewer videos.
- Apple's iTunes Search and Lookup APIs, for podcast addresses.
- GitHub: the app's list of public sources, https://github.com/wawasoft/feed-repository. The list is signed, holds data only and no code, and does not change the app's features.
No analytics, tracking or advertising of our own. Publishers may show their own ads in their pages, episodes and videos. We run no server that receives user data. Reading history and preferences stay on the device.

THIRD-PARTY MATERIAL
The app shows what publishers offer in their public feeds: title, excerpt, image and name, with a link to the original. Podcasts stream from the publisher's address. The app does not sell this material, claim it or bypass paywalls. We have no individual licenses. We removed from the catalog sources offering unlicensed films, sport streams, music, books or cracked software, or promoting gambling. Publishers may ask to be removed: wawasoftbc@gmail.com.

Features are the same in all regions; the device's language and country decide which sources are on at first. Not offered in mainland China.

Support: https://wawasoft.net/support/
Privacy: https://wawasoft.net/privacy/
```

## App Privacy answers

Still Data Not Collected and no tracking: the developer receives nothing. Reports and feedback are e-mails that the
reader writes and sends.
