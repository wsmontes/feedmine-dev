import Foundation

/// The names of the forms the app brings. What each looks like and what it needs is told in the schema, under `form`.
///
/// A name is good to read before the app can draw it: such a form is never a candidate.
public enum FormName {
    /// What a story gets when nothing else fits, so no look can ban them.
    static let always: Set<String> = ["card", "fallback"]

    public static let all: Set<String> = [
        // Made for a subject.
        "front-page", "plates", "shelf", "records", "film-strip", "portraits", "slanted", "postcards", "horizon",
        "magnifier", "field-notes", "bench", "gallery-wall", "album", "questions", "fading-titles", "comic", "ledger",
        "level-select",
        // For what a picture can bear.
        "title-behind", "text-around", "full-page", "melting-photo", "bite", "tall-column", "object", "close-up",
        "photo-essay", "diptych", "full-photo", "framed-photo", "small-pair", "stamp", "title-and-thumb",
        // For video and podcasts.
        "cinema", "frames", "tall-poster", "stairs", "episode-cover", "cover-mosaic", "series", "three-covers", "voice",
        "band",
        // Without a picture.
        "first-lines", "headline", "poem", "notes",
        // Made of pieces, for any subject.
        "card", "lead-and-list", "duration-bars", "dates", "title-columns", "mural", "beside", "tall-pair", "quiet-photo",
        "fallback",
    ]
}
