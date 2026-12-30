import Foundation

enum GeminiTranslationError: LocalizedError {
    case service(status: Int, message: String?)
    case timedOut
    case blocked(reason: String)
    case invalidResponse
    case lineCountMismatch
    case emptyInput

    var errorDescription: String? {
        switch self {
        case .service(let status, _):
            switch status {
            case 429: return "Gemini's usage limit was reached. Try again later."
            case 401, 403: return "Gemini rejected the API key (HTTP \(status))."
            case 500...: return "Gemini is overloaded or down right now (HTTP \(status)). Try again soon."
            default: return "Gemini rejected the request (HTTP \(status))."
            }
        case .timedOut:
            return "Gemini took too long to respond."
        case .blocked(let reason):
            return "Gemini declined to translate this song (\(reason))."
        case .invalidResponse:
            return "Gemini returned a response the app couldn't read."
        case .lineCountMismatch:
            return "Gemini returned the wrong number of lyric lines."
        case .emptyInput:
            return "There weren't any lyric lines to translate."
        }
    }

    /// Whether another attempt, on a different model, could plausibly work.
    var isRetryable: Bool {
        switch self {
        case .service(let status, _): return status == 404 || status == 429 || status >= 500
        case .timedOut, .blocked, .invalidResponse, .lineCountMismatch: return true
        case .emptyInput: return false
        }
    }
}

/// Batched, LLM-based translation of lyric text into English — one request
/// per song rather than per line, both to stay well within the free tier's
/// rate limit and because the model translates more coherently with
/// full-song context than it would translating each line in isolation.
final class GeminiTranslationClient {
    /// Tried in order. The lite model is a separate capacity pool that tends
    /// to stay up when the main one returns 503 "high demand".
    private static let attemptModels = ["gemini-3.6-flash", "gemini-3.5-flash-lite", "gemini-3.5-flash-lite"]
    /// An overloaded model can also hang instead of returning an error.
    private static let requestTimeout: TimeInterval = 25
    private let session: URLSession
    private let finalRetryDelay: Duration
    private let apiKeyProvider: () throws -> String

    init(
        session: URLSession = .shared,
        finalRetryDelay: Duration = .seconds(2),
        apiKeyProvider: @escaping () throws -> String = { try AppConfig.value(for: "GeminiAPIKey") }
    ) {
        self.session = session
        self.finalRetryDelay = finalRetryDelay
        self.apiKeyProvider = apiKeyProvider
    }

    /// Translates each segment independently but in one request. The
    /// returned array is guaranteed either to throw or to be exactly
    /// `segments.count` long — callers must not trust a mismatched count,
    /// since that would desync translated text from the original timing.
    func translate(segments: [String]) async throws -> [String] {
        guard !segments.isEmpty else { throw GeminiTranslationError.emptyInput }
        let apiKey = try apiKeyProvider()

        var attempt = 0
        while true {
            let model = Self.attemptModels[attempt]
            attempt += 1
            let startedAt = Date()
            do {
                let translated = try await requestTranslation(segments: segments, model: model, apiKey: apiKey)
                TimingLogger.log("gemini_translate_ok model=\(model) attempt=\(attempt) ms=\(TimingLogger.elapsedMS(since: startedAt)) segments=\(segments.count)")
                return translated
            } catch let error as GeminiTranslationError {
                TimingLogger.log("gemini_translate_failed model=\(model) attempt=\(attempt) ms=\(TimingLogger.elapsedMS(since: startedAt)) segments=\(segments.count) error=\(error)")
                guard error.isRetryable, attempt < Self.attemptModels.count else { throw error }
            }
            if attempt == Self.attemptModels.count - 1 {
                try await Task.sleep(for: finalRetryDelay)
            }
        }
    }

    private func requestTranslation(segments: [String], model: String, apiKey: String) async throws -> [String] {
        guard let url = URL(string: "https://generativelanguage.googleapis.com/v1beta/models/\(model):generateContent?key=\(apiKey)") else {
            throw GeminiTranslationError.invalidResponse
        }

        let body: [String: Any] = [
            "contents": [["parts": [["text": Self.buildPrompt(segments: segments)]]]],
            "generationConfig": [
                "responseMimeType": "application/json",
                "responseSchema": [
                    "type": "ARRAY",
                    "items": ["type": "STRING"]
                ]
            ]
        ]

        var request = URLRequest(url: url, timeoutInterval: Self.requestTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch let error as URLError where error.code == .timedOut {
            throw GeminiTranslationError.timedOut
        }
        guard let http = response as? HTTPURLResponse else {
            throw GeminiTranslationError.invalidResponse
        }
        guard http.statusCode == 200 else {
            let message = (try? JSONDecoder().decode(GeminiErrorResponse.self, from: data))?.error.message
            throw GeminiTranslationError.service(status: http.statusCode, message: message.map { String($0.prefix(300)) })
        }

        guard let decoded = try? JSONDecoder().decode(GeminiResponse.self, from: data) else {
            throw GeminiTranslationError.invalidResponse
        }
        if let reason = decoded.promptFeedback?.blockReason {
            throw GeminiTranslationError.blocked(reason: reason)
        }
        let candidate = decoded.candidates?.first
        let text = (candidate?.content?.parts ?? [])
            .filter { $0.thought != true }
            .compactMap(\.text)
            .joined()
        guard let translated = try? JSONDecoder().decode([String].self, from: Data(text.utf8)) else {
            if let reason = candidate?.finishReason, reason != "STOP" {
                throw GeminiTranslationError.blocked(reason: reason)
            }
            throw GeminiTranslationError.invalidResponse
        }

        guard translated.count == segments.count else {
            TimingLogger.log("gemini_translate_count_mismatch expected=\(segments.count) got=\(translated.count)")
            throw GeminiTranslationError.lineCountMismatch
        }
        return translated
    }

    private static func buildPrompt(segments: [String]) -> String {
        let numbered = segments.enumerated()
            .map { "\($0.offset): \($0.element)" }
            .joined(separator: "\n")
        return """
        Translate the following song lyric lines into natural, idiomatic \
        English, preserving tone and meaning rather than translating \
        word-for-word. Return ONLY a JSON array of strings, exactly \
        \(segments.count) elements, one translated line per input line, in \
        the same order. Do not merge, split, number, or add commentary to \
        any line, even if an input line is short, blank, or repeats an \
        earlier one.

        \(numbered)
        """
    }
}

private struct GeminiErrorResponse: Decodable {
    let error: Detail

    struct Detail: Decodable {
        let message: String?
    }
}

/// Everything is optional because Gemini omits fields when it blocks or
/// truncates a reply.
private struct GeminiResponse: Decodable {
    let candidates: [Candidate]?
    let promptFeedback: PromptFeedback?

    struct PromptFeedback: Decodable {
        let blockReason: String?
    }

    struct Candidate: Decodable {
        let content: Content?
        let finishReason: String?
    }

    struct Content: Decodable {
        let parts: [Part]?
    }

    struct Part: Decodable {
        let text: String?
        let thought: Bool?
    }
}
