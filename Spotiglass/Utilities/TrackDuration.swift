import Foundation
import os

/// The one place a track length becomes text.
///
/// Two files built `"\(minutes):\(seconds)"` by hand, with a fixed colon and
/// Western digits regardless of language, and the result was then parsed back
/// into milliseconds elsewhere. That round trip breaks the moment a locale
/// presents the value differently, so the number is now carried as a number and
/// only formatted at the edge (#159).
enum TrackDuration {
    static func text(milliseconds: Int) -> String {
        text(seconds: max(0, milliseconds) / 1_000)
    }

    static func text(seconds: Int) -> String {
        text(seconds: seconds, locale: .current)
    }

    /// `seconds` as the listing shows it in `locale`. Each text is formatted once per locale: a
    /// new format style per song cost about 5 µs, a millisecond and more of opening a page with a
    /// few hundred songs (#910). Lengths up to ``cachedSecondsLimit`` are kept, a few thousand
    /// short strings at most.
    static func text(seconds: Int, locale: Locale) -> String {
        let seconds = max(0, seconds)
        guard seconds < cachedSecondsLimit else { return format(seconds: seconds, locale: locale) }
        let identifier = locale.identifier
        if let cached = cache.withLock({ $0.identifier == identifier ? $0.texts[seconds] : nil }) {
            return cached
        }
        let text = format(seconds: seconds, locale: locale)
        cache.withLock { cache in
            if cache.identifier != identifier { cache = Cache(identifier: identifier) }
            cache.texts[seconds] = text
        }
        return text
    }

    /// Lengths from here on aren't kept: long episodes, each one of a kind.
    static let cachedSecondsLimit = 3 * 60 * 60

    private struct Cache {
        /// The locale the texts are in: a change of the language drops them.
        var identifier: String
        var texts: [Int: String] = [:]
    }

    private static let cache = OSAllocatedUnfairLock(initialState: Cache(identifier: ""))

    private static func format(seconds: Int, locale: Locale) -> String {
        // No leading zero on minutes, which is what a track listing uses.
        Duration.seconds(seconds).formatted(
            .time(pattern: .minuteSecond(padMinuteToLength: 1)).locale(locale)
        )
    }

    /// Shown when an item carries no length, for example an unavailable track.
    static var unknownText: String {
        SpotiglassL10n.string("browser.duration.unknown")
    }
}
