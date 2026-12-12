import Foundation

extension ModelServingClient {
    public struct DetailedTranscription: Codable, Sendable {
        public struct Word: Codable, Sendable {
            public let text: String
            public let start: Double?
            public let end: Double?
            public let probability: Double?
        }

        public struct Segment: Codable, Sendable {
            public let text: String
            public let start: Double?
            public let end: Double?
            /// Nil when WhisperKit did not provide a word alignment for this segment.
            public let words: [Word]?
        }

        public let text: String
        /// Original audio duration in seconds, including silence.
        public let duration: Double
        public let segments: [Segment]
        /// WhisperKit's words in file order, including repeated occurrences.
        public let words: [Word]
    }

    public struct DetailedSpeech: Codable, Sendable {
        public struct Word: Codable, Sendable {
            public let text: String
            public let start: Double?
            public let end: Double?
        }

        /// Signed 16-bit mono WAV at 24 kHz, including the RIFF header.
        public let audio: Data
        public let duration: Double
        /// Kokoro's tokens in reading order, with times relative to this WAV.
        public let words: [Word]
    }
}
