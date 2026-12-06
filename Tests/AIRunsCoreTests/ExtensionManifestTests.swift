import CryptoKit
import XCTest
@testable import AIRunsCore

/// The browser extension and the app are versioned and identified in two
/// places each. Nothing else checks that they still agree.
final class ExtensionManifestTests: XCTestCase {
    private let repository = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    private func manifest() throws -> [String: Any] {
        let data = try Data(contentsOf: repository.appendingPathComponent("BrowserExtension/manifest.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    /// Chromium derives an extension's ID from its public key: the first 16 bytes
    /// of the key's SHA-256, each hex digit written as a letter from a to p.
    /// Native messaging admits only that ID, so a new key without a new
    /// `WebBridge.extensionID` would leave the extension unable to reach the app.
    func testTheExtensionIDFollowsFromTheManifestKey() throws {
        let key = try XCTUnwrap(manifest()["key"] as? String)
        let bytes = try XCTUnwrap(Data(base64Encoded: key))
        let letters = Array("abcdefghijklmnop")
        let id = SHA256.hash(data: bytes).prefix(16)
            .map { String([letters[Int($0 >> 4)], letters[Int($0 & 0x0F)]]) }.joined()
        XCTAssertEqual(id, WebBridge.extensionID)
    }

    /// A release bumps both, and the app bundle takes its version from `VERSION`.
    func testTheExtensionVersionMatchesTheAppVersion() throws {
        let version = try String(contentsOf: repository.appendingPathComponent("VERSION"), encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(try manifest()["version"] as? String, version)
    }
}
