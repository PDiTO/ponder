import Foundation

enum TranscriptionError: LocalizedError {
    case invalidEndpoint(String)
    case wrongService(String)
    case httpError(Int, String)
    case localUnavailable(String)

    var errorDescription: String? {
        switch self {
        case .invalidEndpoint(let msg): return msg
        case .wrongService(let msg): return msg
        case .httpError(let code, let body): return "Server returned HTTP \(code): \(body)"
        case .localUnavailable(let msg): return msg
        }
    }
}

/// Immutable after `init`, so safe to share with the tasks that run file pieces.
final class TranscriptionClient: @unchecked Sendable {
    private let session: URLSession
    /// File pieces only. They carry their own limits (`FileTranscription.pieceTimeout`), so the
    /// 30 s cap on every dictation request does not apply to them, and dictation's limits stay as
    /// they are.
    private let fileSession: URLSession

    init() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 15
        cfg.timeoutIntervalForResource = 30
        session = URLSession(configuration: cfg)

        let fileCfg = URLSessionConfiguration.ephemeral
        fileCfg.timeoutIntervalForRequest = FileTranscription.pieceIdleTimeout
        fileCfg.timeoutIntervalForResource = 24 * 3600
        fileSession = URLSession(configuration: fileCfg)
    }

    func normalizeBaseURL(_ raw: String) -> URL? {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if !s.hasPrefix("http://") && !s.hasPrefix("https://") {
            s = "http://" + s
        }
        while s.hasSuffix("/") { s.removeLast() }
        return URL(string: s)
    }

    func checkHealth(urlString: String) async -> EndpointStatus {
        guard let base = normalizeBaseURL(urlString) else {
            return .error("Invalid URL format.")
        }
        let healthURL = base.appendingPathComponent("health")
        var req = URLRequest(url: healthURL)
        req.timeoutInterval = 2.0

        let start = CFAbsoluteTimeGetCurrent()
        do {
            let (data, response) = try await session.data(for: req)
            let pingMs = Int(((CFAbsoluteTimeGetCurrent() - start) * 1000.0).rounded())
            guard let http = response as? HTTPURLResponse else {
                return .error("Non-HTTP response.")
            }
            guard (200...299).contains(http.statusCode) else {
                return .error("HTTP \(http.statusCode) from \(healthURL.absoluteString)")
            }
            guard let health = try? JSONDecoder().decode(HealthResponse.self, from: data) else {
                return .error("Endpoint responded, but not a Ponder ASR server.")
            }
            guard health.ok && health.service == "ponder-asr" else {
                return .error("Unexpected service '\(health.service)' (expected ponder-asr).")
            }
            return .connected(health, pingMs: pingMs)
        } catch {
            return .error(error.localizedDescription)
        }
    }

    func fetchVocab(baseURL: URL) async throws -> VocabConfig {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/vocab"))
        req.timeoutInterval = 2.5
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw TranscriptionError.httpError((resp as? HTTPURLResponse)?.statusCode ?? 0, "Failed to fetch vocab")
        }
        return try JSONDecoder().decode(VocabConfig.self, from: data)
    }

    func pushVocab(_ vocab: VocabConfig, baseURL: URL) async throws {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/vocab"))
        req.httpMethod = "PUT"
        req.timeoutInterval = 2.5
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONEncoder().encode(vocab)
        let (_, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw TranscriptionError.httpError((resp as? HTTPURLResponse)?.statusCode ?? 0, "Failed to update vocab")
        }
    }

    /// Tells the server a dictation is starting so a server that freed its GPU memory while idle
    /// can reload the model while the user is still speaking. Errors are ignored: the real
    /// transcription request reports any problem.
    func warm(baseURL: URL) async {
        var req = URLRequest(url: baseURL.appendingPathComponent("v1/warm"))
        req.httpMethod = "POST"
        req.timeoutInterval = 3
        _ = try? await session.data(for: req)
    }

    func postPCM16(
        _ pcm16: Data,
        baseURL: URL,
        timeout: TimeInterval,
        cleanup: CleanupMode = .fast
    ) async throws -> TranscribeResponse {
        try await post(pcm16, baseURL: baseURL, timeout: timeout, cleanup: cleanup, session: session)
    }

    /// One piece of a transcribed file. `timeout` bounds the whole request, upload included.
    func postFilePiece(
        _ pcm16: Data,
        baseURL: URL,
        timeout: TimeInterval,
        cleanup: CleanupMode
    ) async throws -> TranscribeResponse {
        let session = fileSession
        let idle = min(timeout, FileTranscription.pieceIdleTimeout)
        return try await FileTranscription.withTimeout(timeout) { [self] in
            try await self.post(pcm16, baseURL: baseURL, timeout: idle, cleanup: cleanup, session: session)
        }
    }

    private func post(
        _ pcm16: Data,
        baseURL: URL,
        timeout: TimeInterval,
        cleanup: CleanupMode,
        session: URLSession
    ) async throws -> TranscribeResponse {
        let endpoint = baseURL.appendingPathComponent("v1/transcribe")
        var components = URLComponents(url: endpoint, resolvingAgainstBaseURL: false)
        components?.queryItems = [URLQueryItem(name: "cleanup", value: cleanup.rawValue)]
        let url = components?.url ?? endpoint

        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeout
        req.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        req.httpBody = pcm16

        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw TranscriptionError.invalidEndpoint("Invalid HTTP response")
        }
        guard (200...299).contains(http.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw TranscriptionError.httpError(http.statusCode, body)
        }
        return try JSONDecoder().decode(TranscribeResponse.self, from: data)
    }
}
