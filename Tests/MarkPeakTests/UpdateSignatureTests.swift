import CryptoKit
import XCTest
@testable import MarkPeak

final class UpdateSignatureTests: XCTestCase {
    @MainActor func testDailyChecksRetryAndSkip() async throws {
        let domain = UUID().uuidString
        let defaults = UserDefaults(suiteName: domain)!
        defer { defaults.removePersistentDomain(forName: domain) }
        let scheduler = UpdateSchedule(prefix: "Test", defaults: defaults)
        let now = Date()
        XCTAssertTrue(scheduler.enabled)
        XCTAssertEqual(scheduler.delay(at: now), 0)
        scheduler.complete(success: true, now: now)
        XCTAssertEqual(scheduler.delay(at: now), 86400)
        let restarted = UpdateSchedule(prefix: "Test", defaults: defaults)
        XCTAssertEqual(restarted.delay(at: now.addingTimeInterval(86401)), 0)
        restarted.complete(success: false, now: now)
        XCTAssertEqual(restarted.delay(at: now), 3600)
        scheduler.skip("1.2.3")
        XCTAssertFalse(restarted.shouldPrompt("1.2.3", manual: false))
        XCTAssertTrue(restarted.shouldPrompt("1.2.3", manual: true))
        XCTAssertTrue(restarted.shouldPrompt("1.2.4", manual: false))
        defaults.set(false, forKey: UpdateSchedule.enabledKey)
        XCTAssertFalse(restarted.shouldPrompt("1.2.4", manual: false))
    }

    @MainActor func testReleaseSeparatesHostedAndStandaloneAssets() async throws {
        let base = "https://github.com/Conlin-Git/MarkPeak/releases/download/v1.3.0/"
        let archive = "MarkPeak-1.3.0.zip"
        let hosted = "Otoha-MarkPeak-1.3.0.zip"
        func feed(_ names: [String]) throws -> Data {
            try JSONSerialization.data(withJSONObject: [
                "draft": false, "prerelease": false, "tag_name": "v1.3.0", "html_url": base,
                "assets": names.map { ["name": $0, "browser_download_url": base + $0] }
            ])
        }
        let complete = try feed([hosted, hosted + ".sig", archive, archive + ".sig"])
        let incomplete = try feed([hosted, hosted + ".sig", archive])
        XCTAssertEqual(try ReleaseInfo.decode(complete).archive?.name, archive)
        XCTAssertNil(try ReleaseInfo.decode(incomplete).archive)
    }

    func testOnlyAuthenticArchiveIsAccepted() throws {
        let key = Curve25519.Signing.PrivateKey()
        let publicKey = key.publicKey.rawRepresentation.base64EncodedString()
        let data = Data("release".utf8)
        let signature = try key.signature(for: data).base64EncodedString() + "\n"
        try UpdateSignature.verify(data, signature: signature, publicKey: publicKey)
        XCTAssertThrowsError(try UpdateSignature.verify(data + [0], signature: signature, publicKey: publicKey))
        XCTAssertThrowsError(try UpdateSignature.verify(data, signature: "", publicKey: publicKey))
        let other = Curve25519.Signing.PrivateKey().publicKey.rawRepresentation.base64EncodedString()
        XCTAssertThrowsError(try UpdateSignature.verify(data, signature: signature, publicKey: other))
    }
}
