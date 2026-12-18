import Foundation
import XCTest
@testable import FluidPushToTalk

final class AppConfigCommandProviderTests: XCTestCase {
    func testDefaultCommandProviderIsOpenAI() throws {
        let config = try JSONDecoder().decode(AppConfig.self, from: Data("{}".utf8))

        XCTAssertEqual(config.commandProvider, .openAI)
        let encoded = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any]
        )
        XCTAssertEqual(encoded["command_provider"] as? String, "openai")
    }

    func testCommandProviderDecodesCerebras() throws {
        let config = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"command_provider":"cerebras"}"#.utf8)
        )

        XCTAssertEqual(config.commandProvider, .cerebras)
    }

    func testCommandProviderDecodesLocalMLX() throws {
        let config = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"command_provider":"mlx","command_auth":"local","command_model":"mlx-community/Qwen4-35B-A3B-4bit-text"}"#.utf8)
        )

        XCTAssertEqual(config.commandProvider, .mlx)
        XCTAssertEqual(config.commandAuth, .local)
        XCTAssertEqual(config.effectiveCommandModel, "mlx-community/Qwen4-35B-A3B-4bit-text")
        XCTAssertEqual(config.mlxEndpoint, "http://127.0.0.1:8080/v1/chat/completions")
        XCTAssertEqual(config.commandProvider.resolveAPIKey(configURL: URL(fileURLWithPath: "/tmp/config.json")), "")
    }

    func testLocalMLXDefaultsModelWhenMissing() throws {
        let config = try JSONDecoder().decode(
            AppConfig.self,
            from: Data(#"{"command_provider":"mlx","command_auth":"local"}"#.utf8)
        )

        XCTAssertEqual(config.effectiveCommandModel, MLXChatCompletionsClient.defaultModel)
    }

    func testLocalMLXRejectsMismatchedAuthentication() {
        for json in [
            #"{"command_provider":"mlx","command_auth":"api_key"}"#,
            #"{"command_provider":"mlx"}"#,
            #"{"command_provider":"openai","command_auth":"local"}"#,
        ] {
            XCTAssertThrowsError(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8)), json)
        }
    }

    func testLocalMLXRejectsNonLoopbackEndpoint() {
        let json = #"{"command_provider":"mlx","command_auth":"local","mlx_endpoint":"https://api.example.com/v1/chat/completions"}"#
        XCTAssertThrowsError(try JSONDecoder().decode(AppConfig.self, from: Data(json.utf8)))
    }
}
