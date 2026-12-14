import Foundation

// MARK: - Groq Request
//
// The one place an authenticated request to the OpenAI-compatible endpoint (Groq by default,
// `apiBaseURL` in Settings) is built — transcription, chat, streaming, the model catalog and
// the key check all share it, so a change to the base URL or auth header is a one-line edit.

enum GroqRequest {

    /// The base URL from Settings, falling back to Groq's if it can't form a URL.
    static func url(_ path: String) -> URL {
        URL(string: "\(AppSettings.shared.apiBaseURL)/\(path)")
            ?? URL(string: "https://api.groq.com/openai/v1/\(path)")!
    }

    /// A request to `path` carrying the bearer `key`. POST by default; `accept` and
    /// `contentType` are set only when given (multipart bodies set their own boundary).
    static func make(_ path: String, key: String, timeout: TimeInterval, method: String = "POST",
                     contentType: String? = nil, accept: String? = nil) -> URLRequest {
        var request = URLRequest(url: url(path))
        request.httpMethod = method
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        if let contentType { request.setValue(contentType, forHTTPHeaderField: "Content-Type") }
        if let accept { request.setValue(accept, forHTTPHeaderField: "Accept") }
        request.timeoutInterval = timeout
        return request
    }
}
