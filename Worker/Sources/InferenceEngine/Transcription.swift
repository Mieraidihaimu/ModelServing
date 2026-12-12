import Foundation
import WhisperKit

package struct AlignedTranscription: Encodable, Sendable {
    package struct Word: Encodable, Sendable {
        package let text: String
        package let start: Double?
        package let end: Double?
        package let probability: Double?
    }

    package struct Segment: Encodable, Sendable {
        package let text: String
        package let start: Double?
        package let end: Double?
        package let words: [Word]?
    }

    package let text: String
    package let duration: Double
    package let segments: [Segment]

    init(text: String, duration: Double, results: [TranscriptionResult]) {
        self.text = text
        self.duration = duration
        segments = results.flatMap(\.segments).map { segment in
            let (start, end) = Self.timing(segment.start, segment.end, duration: duration)
            let words = segment.words.map { alignment in
                alignment.map { word in
                    let (start, end) = Self.timing(word.start, word.end, duration: duration)
                    return Word(text: word.word.trimmingCharacters(in: .whitespacesAndNewlines),
                                start: start, end: end,
                                probability: word.probability.isFinite ? Double(word.probability) : nil)
                }
            }
            return Segment(text: segment.text, start: start, end: end, words: words)
        }
    }

    private static func timing(_ start: Float, _ end: Float, duration: Double) -> (Double?, Double?) {
        let lower = Double(start)
        let upper = min(Double(end), duration)
        // A decoder window can be padded past the end of the source file.
        guard start.isFinite, end.isFinite, lower >= 0, upper > lower else { return (nil, nil) }
        return (lower, upper)
    }
}
