import AppKit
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

    func testRelaunchTimeoutKeepsInstalledAppAndCleansUp() throws {
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("更新 '\(UUID().uuidString)")
        defer { try? manager.removeItem(at: directory) }
        let target = directory.appendingPathComponent("MarkPeak.app")
        let work = directory.appendingPathComponent("work")
        let newApp = work.appendingPathComponent("unpacked/MarkPeak.app")
        for url in [target, newApp] { try manager.createDirectory(at: url, withIntermediateDirectories: true) }
        try Data("旧版".utf8).write(to: target.appendingPathComponent("version"))
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        // 当前进程不会退出，等同于用户一直停在保存提示
        process.arguments = ["-c", Updater.relaunchScript(pid: ProcessInfo.processInfo.processIdentifier, target: target,
                                                          newApp: newApp, work: work, attempts: 2)]
        try process.run()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 1)
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("version")), Data("旧版".utf8))
        XCTAssertFalse(manager.fileExists(atPath: work.path))
        XCTAssertFalse(manager.fileExists(atPath: target.path + ".old"))
    }

    @MainActor func testLoginItemStateFollowsSystemSettings() {
        _ = NSApplication.shared
        var system = true
        let item = LaunchAtLogin(status: { system })
        XCTAssertTrue(item.isEnabled)
        system = false
        NotificationCenter.default.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        XCTAssertFalse(item.isEnabled)
        system = true
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        XCTAssertTrue(item.isEnabled)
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
