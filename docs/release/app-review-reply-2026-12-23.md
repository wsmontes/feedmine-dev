# Reply to App Review, Guideline 2.1 (Information Needed), 2026-12-23

The same text goes in two places in App Store Connect: "Reply to App Review", with the recording attached, and the
Notes field of App Review Information (4,000 characters at most). The first paragraph and "in this build" suppose that
build 63 replaces build 60 in the version. Send nothing before the recording exists.

## Text

```text
Hello,

Thank you for the review. The information you asked for is below, and we attach a screen recording made on a physical iPhone. We have also replaced build 60 with build 63, which fixes podcasts whose publishers serve audio over http, fixes a screen that could stay loading after a filter change, improves search, and removes several sources with sexually explicit content from the catalog.

1. SCREEN RECORDING
Attached. It starts with launching the app and shows first-launch setup, the feed, an article, a podcast, a video, search, filters and saved items. The app has no accounts, no content posted by users and no paid features, so there are no such flows to show.

2. PURPOSE AND AUDIENCE
FeedMine is a reader for public RSS feeds, podcasts and YouTube channels. Good independent publications are hard to find and are spread over many sites and apps. FeedMine includes a catalog of more than 70,000 public sources, by country, language and topic, and puts text, audio and video in one feed that the reader controls with filters. It is for adults and older teenagers (rated 16+) who want to follow news, culture and independent creators from many countries. It is free.

3. SETUP AND MAIN FEATURES
No login, credentials or sample files are needed. An internet connection is required.
- First launch: tap "Start broad" to go straight to the feed, or "Shape my feed" to choose languages, topics and media types. The first page can take some seconds while sources answer.
- Feed: scroll, and tap a card to open the article or video page, or to play a podcast.
- Podcasts keep playing in the background, with controls on the Lock Screen.
- Search, bookmarks, filters and the More menu are at the top of the screen.
- Filters: choose media type, topic, country and language.
- More menu: Settings, sources and collections. Readers can turn off any source, hide items that contain chosen words, and import or export OPML files.

4. EXTERNAL SERVICES
- The public feeds, web pages, images and audio files of each publisher, requested directly by the device.
- YouTube: public channel feeds and thumbnails. Videos open on YouTube's own web page inside the app. YouTube sometimes refuses requests for its channel feeds (HTTP 503) from a given network. The app then shows fewer videos or, if there are none, a message that the site is not answering; videos return when YouTube answers again.
- Apple's iTunes Lookup API: finds the feed of a podcast when the reader adds an Apple Podcasts link.
There is no authentication service, payment processor, advertising, analytics or AI service, and we run no server that receives user data. Reading history and preferences stay on the device.
Because publishers choose their own addresses, and some still use http, the app allows such loads (NSAllowsArbitraryLoads) in this build.

5. REGIONAL DIFFERENCES
The features are the same in all regions. The interface is translated into the languages listed in the app. The device's country and language decide which sources are on at first, and the reader can change this. The app is not offered in mainland China.

6. REGULATED INDUSTRY AND THIRD-PARTY MATERIAL
The app is not in a regulated industry. It shows material that publishers make available in their own public feeds: title, excerpt, image and publisher name, with a link to the original page. Podcast audio is streamed from the address in the publisher's feed. The app does not sell this material, claim it as its own or bypass paywalls. We have no individual licenses from publishers. A publisher may ask to be removed from the catalog by writing to wawasoftbc@gmail.com.

7. IN-APP PURCHASE
None. The app is free and has nothing to buy.

Support: https://wawasoft.net/support/
Privacy policy: https://wawasoft.net/privacy/

Kind regards,
Wagner Montes
```
