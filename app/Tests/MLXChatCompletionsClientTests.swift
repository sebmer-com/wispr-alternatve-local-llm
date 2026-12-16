import Foundation
import XCTest
@testable import FluidPushToTalk

final class MLXChatCompletionsClientTests: XCTestCase {
    override func setUp() {
        super.setUp()
        URLProtocolStub.reset()
    }

    override func tearDown() {
        URLProtocolStub.reset()
        super.tearDown()
    }

    func testCompleteSendsLocalRequestWithoutCredentialsAndThinkingDisabled() async throws {
        URLProtocolStub.enqueue(status: 200, body: Self.successBody("Done"))

        _ = try await makeClient().complete(systemPrompt: "System rules", userPrompt: "User command", imageURLs: [])

        let request = try XCTUnwrap(URLProtocolStub.requests.first)
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:8080/v1/chat/completions")
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(request.value(forHTTPHeaderField: "User-Agent"), "fluid-push-to-talk/\(AppInfo.version)")
        let json = try requestJSON(request)
        XCTAssertEqual(json["model"] as? String, "mlx-community/Qwen4-35B-A3B-4bit-text")
        XCTAssertEqual(json["temperature"] as? Double, 0.2)
        XCTAssertEqual(json["max_tokens"] as? Int, 4_096)
        let kwargs = try XCTUnwrap(json["chat_template_kwargs"] as? [String: Any])
        XCTAssertEqual(kwargs["enable_thinking"] as? Bool, false)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        XCTAssertEqual(messages[0]["role"] as? String, "system")
        XCTAssertEqual(messages[0]["content"] as? String, "System rules")
    }

    func testCompleteUsesConfiguredModel() async throws {
        URLProtocolStub.enqueue(status: 200, body: Self.successBody("Done"))

        _ = try await makeClient(model: "mlx-community/Qwen4-35B-A3B-oQ5e-mtp")
            .complete(systemPrompt: "S", userPrompt: "U", imageURLs: [])

        let json = try requestJSON(XCTUnwrap(URLProtocolStub.requests.first))
        XCTAssertEqual(json["model"] as? String, "mlx-community/Qwen4-35B-A3B-oQ5e-mtp")
    }

    func testCompletePreservesOrderOfFiveImages() async throws {
        let fixture = try makeImages(count: 5)
        defer { fixture.urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        URLProtocolStub.enqueue(status: 200, body: Self.successBody("Seen all"))

        _ = try await makeClient().complete(systemPrompt: "S", userPrompt: "U", imageURLs: fixture.urls)

        let images = try imageParts(from: XCTUnwrap(URLProtocolStub.requests.first))
        XCTAssertEqual(
            images.compactMap { ($0["image_url"] as? [String: Any])?["url"] as? String },
            fixture.dataURLs
        )
    }

    func testRejectsNonLoopbackEndpointWithoutSendingRequest() async {
        do {
            _ = try await makeClient(endpoint: URL(string: "https://api.example.com/v1/chat/completions")!)
                .complete(systemPrompt: "S", userPrompt: "U", imageURLs: [])
            XCTFail("Expected non-local endpoint failure")
        } catch {
            XCTAssertEqual(error as? MLXChatCompletionsError, .nonLocalEndpoint)
        }
        XCTAssertEqual(URLProtocolStub.requests.count, 0)
    }

    func testStripsReasoningAndNeverDeliversUnterminatedReasoning() async {
        XCTAssertEqual(MLXChatCompletionsClient.stripReasoning("<think>private</think>\n Answer "), "Answer")
        XCTAssertEqual(MLXChatCompletionsClient.stripReasoning("<think>private and unfinished"), "")
        await assertResponseFailure(
            #"{"choices":[{"finish_reason":"stop","message":{"content":"<think>private"}}]}"#,
            expected: .emptyResponse
        )
    }

    func testPartialAnswerAtTokenLimitIsNotDelivered() async {
        await assertResponseFailure(
            #"{"choices":[{"finish_reason":"length","message":{"content":"unfinished answer"}}]}"#,
            expected: .completionLimitExceeded
        )
    }

    func testConnectionRefusedReportsServerNotRunningWithoutRetry() async {
        URLProtocolStub.enqueue(error: URLError(.cannotConnectToHost))

        do {
            _ = try await makeClient().complete(systemPrompt: "S", userPrompt: "U", imageURLs: [])
            XCTFail("Expected server unreachable")
        } catch {
            XCTAssertEqual(
                error as? MLXChatCompletionsError,
                .serverUnreachable(model: "mlx-community/Qwen4-35B-A3B-4bit-text")
            )
            XCTAssertTrue(error.localizedDescription.contains("mlx_lm.server --model"))
        }
        XCTAssertEqual(URLProtocolStub.requests.count, 1)
    }

    func testCompleteRetriesServerErrorOnce() async throws {
        URLProtocolStub.enqueue(status: 503, body: Self.errorBody("unavailable"))
        URLProtocolStub.enqueue(status: 200, body: Self.successBody("Recovered"))

        let result = try await makeClient().complete(systemPrompt: "S", userPrompt: "U", imageURLs: [])

        XCTAssertEqual(result, "Recovered")
        XCTAssertEqual(URLProtocolStub.requests.count, 2)
    }

    func testClientErrorPropagatesWithoutRetry() async {
        URLProtocolStub.enqueue(status: 404, body: Self.errorBody("model not found"))

        do {
            _ = try await makeClient().complete(systemPrompt: "S", userPrompt: "U", imageURLs: [])
            XCTFail("Expected provider error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("model not found"))
        }
        XCTAssertEqual(URLProtocolStub.requests.count, 1)
    }

    func testDiagnosticsAreSafe() async throws {
        let capture = ProviderLogCapture()
        let fixture = try makeImages(count: 1)
        defer { fixture.urls.forEach { try? FileManager.default.removeItem(at: $0) } }
        URLProtocolStub.enqueue(status: 200, body: Self.successBody("Done"))

        _ = try await makeClient(logger: capture.logger)
            .complete(systemPrompt: "System", userPrompt: "User", imageURLs: fixture.urls)

        let logs = capture.joined
        XCTAssertTrue(logs.contains("provider=mlx"))
        XCTAssertTrue(logs.contains("model=mlx-community/Qwen4-35B-A3B-4bit-text"))
        XCTAssertTrue(logs.contains("image_count=1"))
        XCTAssertTrue(logs.contains("outcome=success"))
        assertDiagnosticsAreSafe(
            logs,
            apiKey: "unused-local-key",
            rawBase64: fixture.dataURLs[0].components(separatedBy: ",").last ?? ""
        )
    }

    private func assertResponseFailure(_ body: String, expected: MLXChatCompletionsError) async {
        URLProtocolStub.enqueue(status: 200, body: Data(body.utf8))
        do {
            _ = try await makeClient().complete(systemPrompt: "S", userPrompt: "U", imageURLs: [])
            XCTFail("Expected response failure")
        } catch {
            XCTAssertEqual(error as? MLXChatCompletionsError, expected)
        }
    }

    private func makeClient(
        model: String = MLXChatCompletionsClient.defaultModel,
        endpoint: URL = MLXChatCompletionsClient.defaultEndpoint,
        maxRetries: Int = 1,
        logger: @escaping @Sendable (String) -> Void = { _ in }
    ) -> MLXChatCompletionsClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [URLProtocolStub.self]
        return MLXChatCompletionsClient(
            model: model,
            endpoint: endpoint,
            session: URLSession(configuration: configuration),
            requestTimeout: 1,
            maxRetries: maxRetries,
            logger: logger
        )
    }

    private func assertDiagnosticsAreSafe(_ logs: String, apiKey: String, rawBase64: String) {
        XCTAssertFalse(logs.contains(apiKey))
        XCTAssertFalse(logs.localizedCaseInsensitiveContains("authorization"))
        XCTAssertFalse(logs.contains("data:image"))
        if !rawBase64.isEmpty {
            XCTAssertFalse(logs.contains(rawBase64))
        }
    }

    private func assertFailureContains(_ expected: String) async {
        do {
            _ = try await makeClient().complete(systemPrompt: "S", userPrompt: "U", imageURLs: [])
            XCTFail("Expected request to fail")
        } catch {
            XCTAssertTrue(error.localizedDescription.localizedCaseInsensitiveContains(expected))
        }
    }

    private func requestJSON(_ request: URLRequest) throws -> [String: Any] {
        let data = try XCTUnwrap(request.httpBody ?? bodyStreamData(request))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    private func imageParts(from request: URLRequest) throws -> [[String: Any]] {
        let json = try requestJSON(request)
        let messages = try XCTUnwrap(json["messages"] as? [[String: Any]])
        let content = try XCTUnwrap(messages[1]["content"] as? [[String: Any]])
        return content.filter { $0["type"] as? String == "image_url" }
    }

    private func bodyStreamData(_ request: URLRequest) -> Data? {
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4_096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }

    private func makeImages(count: Int) throws -> (urls: [URL], dataURLs: [String]) {
        var urls: [URL] = []
        var dataURLs: [String] = []
        for index in 0..<count {
            let data = Data([0x89, 0x50, 0x4E, UInt8(index)])
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("mlx-ordered-\(index)-\(UUID().uuidString)")
                .appendingPathExtension("png")
            try data.write(to: url)
            urls.append(url)
            dataURLs.append("data:image/png;base64,\(data.base64EncodedString())")
        }
        return (urls, dataURLs)
    }

    private static func successBody(_ text: String) -> Data {
        try! JSONSerialization.data(withJSONObject: [
            "choices": [["message": ["role": "assistant", "content": text]]],
        ])
    }

    private static func errorBody(_ message: String) -> Data {
        try! JSONSerialization.data(withJSONObject: ["error": ["message": message]])
    }
}
