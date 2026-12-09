import XCTest
@testable import BandwidthRTC

/// The version the SDK reports is the one in the VERSION file, the single source of truth for
/// releases.
final class SDKVersionTests: XCTestCase {

    func testTheVersionConstantMatchesTheVersionFile() throws {
        // This file is Tests/BandwidthRTCTests/SDKVersionTests.swift; VERSION is at the package root
        let versionFile = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("VERSION")
        let version = try String(contentsOf: versionFile, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(version.isEmpty, "VERSION is empty")
        XCTAssertEqual(SDKVersion.current, "\(version)-ios", "SDKVersion.swift must be updated together with VERSION")
    }
}
