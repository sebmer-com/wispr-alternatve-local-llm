import Foundation

/// Local command provider: an OpenAI-compatible MLX server (`mlx_lm.server`, or
/// `mlx_vlm.server` for multimodal models) running on this Mac. No API key, no
/// cloud traffic. The endpoint must be a loopback address.
final class MLXChatCompletionsClient: CommandLLMClient, @unchecked Sendable {
    static let defaultEndpoint = URL(string: "http://127.0.0.1:8080/v1/chat/completions")!
    static let defaultModel = "mlx-community/Qwen4-35B-A3B-4bit-text"
    static let temperature = 0.2
    static let maxTokens = 4_096
    static let maximumImages = 5
    // The first request after server start loads the weights into memory.
    static let defaultRequestTimeout: TimeInterval = 120
    static let userAgent = "fluid-push-to-talk/\(AppInfo.version)"
    static let loopbackHosts: Set<String> = ["127.0.0.1", "localhost", "::1", "[::1]"]

    private let model: String
    private let requestURL: URL
    private let session: URLSession
    private let requestTimeout: TimeInterval
    private let maxRetries: Int
    private let logger: @Sendable (String) -> Void

    var displayName: String {
        "Local MLX \(model)"
    }

    init(
        model: String = MLXChatCompletionsClient.defaultModel,
        endpoint: URL = MLXChatCompletionsClient.defaultEndpoint,
        session: URLSession = .shared,
        requestTimeout: TimeInterval = MLXChatCompletionsClient.defaultRequestTimeout,
        maxRetries: Int = 1,
        logger: @escaping @Sendable (String) -> Void = log
    ) {
        self.model = model
        requestURL = endpoint
        self.session = session
        self.requestTimeout = requestTimeout
        self.maxRetries = max(0, maxRetries)
        self.logger = logger
    }

    static func isLoopback(_ url: URL) -> Bool {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = url.host?.lowercased() else {
            return false
        }
        return loopbackHosts.contains(host)
    }

    /// `…/v1/chat/completions` → `…/v1/models`, used by `config doctor`.
    static func modelsURL(for endpoint: URL) -> URL {
        endpoint.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("models")
    }

    func complete(systemPrompt: String, userPrompt: String, imageURLs: [URL] = []) async throws -> String {
        guard imageURLs.count <= Self.maximumImages else {
            throw MLXChatCompletionsError.tooManyImages(maximum: Self.maximumImages)
        }
        guard Self.isLoopback(requestURL) else {
            throw MLXChatCompletionsError.nonLocalEndpoint
        }

        let requestID = UUID().uuidString
        let buildStartedAt = Date()
        let attachments = try CommandRequestDiagnostics.loadAttachments(from: imageURLs)
        let request = try makeRequest(
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            attachments: attachments
        )
        CommandRequestDiagnostics.logRequest(
            logger: logger,
            requestID: requestID,
            provider: "mlx",
            model: model,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            attachments: attachments,
            timeout: requestTimeout,
            payloadBytes: request.httpBody?.count ?? 0,
            buildDuration: Date().timeIntervalSince(buildStartedAt)
        )

        let maximumAttempts = maxRetries + 1
        for attempt in 1...maximumAttempts {
            CommandRequestDiagnostics.logAttemptStart(
                logger: logger,
                requestID: requestID,
                provider: "mlx",
                attempt: attempt,
                maximumAttempts: maximumAttempts
            )
            let attemptStartedAt = Date()
            var responseMetadata: CommandHTTPResponseMetadata?
            do {
                let (data, response) = try await sendRequest(request)
                guard let httpResponse = response as? HTTPURLResponse else {
                    throw MLXChatCompletionsError.nonHTTPResponse
                }
                responseMetadata = CommandRequestDiagnostics.responseMetadata(data: data, response: httpResponse)
                let content = try decodeResponse(data: data, response: httpResponse)
                CommandRequestDiagnostics.logAttemptResult(
                    logger: logger,
                    requestID: requestID,
                    provider: "mlx",
                    attempt: attempt,
                    maximumAttempts: maximumAttempts,
                    outcome: "success",
                    duration: Date().timeIntervalSince(attemptStartedAt),
                    response: responseMetadata
                )
                return content
            } catch {
                CommandRequestDiagnostics.logAttemptResult(
                    logger: logger,
                    requestID: requestID,
                    provider: "mlx",
                    attempt: attempt,
                    maximumAttempts: maximumAttempts,
                    outcome: "failure",
                    duration: Date().timeIntervalSince(attemptStartedAt),
                    response: responseMetadata,
                    error: error
                )
                guard attempt < maximumAttempts, let retryReason = retryReason(for: error) else {
                    CommandRequestDiagnostics.logTerminalFailure(
                        logger: logger,
                        requestID: requestID,
                        provider: "mlx",
                        error: error
                    )
                    throw error
                }
                CommandRequestDiagnostics.logRetry(
                    logger: logger,
                    requestID: requestID,
                    provider: "mlx",
                    reason: retryReason
                )
            }
        }
        preconditionFailure("MLX request attempt loop exhausted unexpectedly")
    }

    private func sendRequest(_ request: URLRequest) async throws -> (Data, URLResponse) {
        do {
            return try await session.data(for: request)
        } catch let error as URLError where error.code == .cannotConnectToHost || error.code == .cannotFindHost {
            throw MLXChatCompletionsError.serverUnreachable(model: model)
        }
    }

    private func makeRequest(
        systemPrompt: String,
        userPrompt: String,
        attachments: [CommandImageAttachment]
    ) throws -> URLRequest {
        var userContent: [MLXChatRequest.Content] = [.text(userPrompt)]
        userContent.append(contentsOf: attachments.map { attachment in
            .imageURL(attachment.dataURL)
        })
        let payload = MLXChatRequest(
            model: model,
            messages: [
                .init(role: "system", content: .plainText(systemPrompt)),
                .init(role: "user", content: .parts(userContent)),
            ],
            temperature: Self.temperature,
            maxTokens: Self.maxTokens,
            // Dictation commands need a fast answer, not a reasoning trace.
            chatTemplateKwargs: .init(enableThinking: false)
        )

        var request = URLRequest(url: requestURL)
        request.httpMethod = "POST"
        request.timeoutInterval = requestTimeout
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONEncoder().encode(payload)
        return request
    }

    private func decodeResponse(data: Data, response httpResponse: HTTPURLResponse) throws -> String {
        guard (200..<300).contains(httpResponse.statusCode) else {
            throw MLXChatCompletionsError.http(
                statusCode: httpResponse.statusCode,
                message: errorSummary(from: data)
            )
        }

        let payload: MLXChatResponse
        do {
            payload = try JSONDecoder().decode(MLXChatResponse.self, from: data)
        } catch {
            throw MLXChatCompletionsError.invalidResponse
        }
        guard let choice = payload.choices.first else {
            throw MLXChatCompletionsError.emptyResponse
        }
        // Never deliver a partial answer or the model's private reasoning.
        guard choice.finishReason != "length" else {
            throw MLXChatCompletionsError.completionLimitExceeded
        }
        let content = Self.stripReasoning(choice.message.content ?? "")
        guard !content.isEmpty else {
            throw MLXChatCompletionsError.emptyResponse
        }
        return content
    }

    /// Removes a `<think>…</think>` block if the server ignored `enable_thinking: false`.
    /// An unterminated reasoning block yields no answer text rather than leaking reasoning.
    static func stripReasoning(_ text: String) -> String {
        var result = text
        if let end = result.range(of: "</think>") {
            result = String(result[end.upperBound...])
        } else if result.contains("<think>") {
            return ""
        }
        return result.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func retryReason(for error: Error) -> String? {
        if case let MLXChatCompletionsError.http(statusCode, _) = error {
            return (500..<600).contains(statusCode) ? "http_5xx" : nil
        }
        let nsError = error as NSError
        return nsError.domain == NSURLErrorDomain && nsError.code == NSURLErrorTimedOut
            ? "timeout"
            : nil
    }

    private func errorSummary(from data: Data) -> String {
        if let payload = try? JSONDecoder().decode(MLXErrorResponse.self, from: data),
           !payload.error.message.isEmpty {
            return CommandRequestDiagnostics.sanitizedProviderMessage(payload.error.message)
        }
        if let payload = try? JSONDecoder().decode(MLXDirectErrorResponse.self, from: data),
           !payload.message.isEmpty {
            return CommandRequestDiagnostics.sanitizedProviderMessage(payload.message)
        }
        return "request failed"
    }
}

enum MLXChatCompletionsError: Error, LocalizedError, Equatable {
    case nonLocalEndpoint
    case tooManyImages(maximum: Int)
    case serverUnreachable(model: String)
    case nonHTTPResponse
    case http(statusCode: Int, message: String)
    case invalidResponse
    case emptyResponse
    case completionLimitExceeded

    var errorDescription: String? {
        switch self {
        case .nonLocalEndpoint:
            return "mlx_endpoint must be a loopback address (127.0.0.1, localhost or ::1)"
        case let .tooManyImages(maximum):
            return "Local MLX accepts at most \(maximum) screenshots per command"
        case let .serverUnreachable(model):
            return "Local MLX server is not running. Start it with: mlx_lm.server --model \(model)"
        case .nonHTTPResponse: return "Local MLX server returned a non-HTTP response"
        case let .http(statusCode, message):
            return "Local MLX Chat Completions request failed with HTTP \(statusCode): \(message)"
        case .invalidResponse: return "Local MLX server returned an invalid Chat Completions payload"
        case .emptyResponse: return "Local MLX server returned no answer text"
        case .completionLimitExceeded:
            return "Local MLX model exhausted the token budget before finishing the answer"
        }
    }
}

private struct MLXChatRequest: Encodable {
    let model: String
    let messages: [Message]
    let temperature: Double
    let maxTokens: Int
    let chatTemplateKwargs: ChatTemplateKwargs

    enum CodingKeys: String, CodingKey {
        case model, messages, temperature
        case maxTokens = "max_tokens"
        case chatTemplateKwargs = "chat_template_kwargs"
    }

    struct ChatTemplateKwargs: Encodable {
        let enableThinking: Bool

        enum CodingKeys: String, CodingKey {
            case enableThinking = "enable_thinking"
        }
    }

    struct Message: Encodable {
        let role: String
        let content: MessageContent
    }

    enum MessageContent: Encodable {
        case plainText(String)
        case parts([Content])

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            switch self {
            case let .plainText(text): try container.encode(text)
            case let .parts(parts): try container.encode(parts)
            }
        }
    }

    enum Content: Encodable {
        case text(String)
        case imageURL(String)

        enum CodingKeys: String, CodingKey {
            case type, text
            case imageURL = "image_url"
        }

        enum ImageURLCodingKeys: String, CodingKey {
            case url
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case let .text(text):
                try container.encode("text", forKey: .type)
                try container.encode(text, forKey: .text)
            case let .imageURL(url):
                try container.encode("image_url", forKey: .type)
                var imageContainer = container.nestedContainer(
                    keyedBy: ImageURLCodingKeys.self,
                    forKey: .imageURL
                )
                try imageContainer.encode(url, forKey: .url)
            }
        }
    }
}

private struct MLXChatResponse: Decodable {
    let choices: [Choice]
    struct Choice: Decodable {
        let message: Message
        let finishReason: String?

        enum CodingKeys: String, CodingKey {
            case message
            case finishReason = "finish_reason"
        }
    }
    struct Message: Decodable { let content: String? }
}

private struct MLXErrorResponse: Decodable {
    let error: APIError
    struct APIError: Decodable { let message: String }
}

private struct MLXDirectErrorResponse: Decodable {
    let message: String
}
