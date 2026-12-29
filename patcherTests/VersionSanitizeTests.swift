//
//  VersionSanitizeTests.swift
//  patcherTests
//
//  sanitizedVersion: real versions survive, scraped junk is cleared.
//

import Testing
import Foundation

struct VersionSanitizeTests {

    @Test(arguments: [
        "1.2.3",
        "2024.10",
        "1.0.0-beta.2",
        "1.0+build.5",
        "6.0.3 GM (b6887, 1d60b527)",
        "3.1 (Build 42)",
    ])
    func keepsRealVersions(_ version: String) {
        #expect(sanitizedVersion(version) == version)
    }

    @Test func trimsWhitespace() {
        #expect(sanitizedVersion("  1.2.3\n") == "1.2.3")
    }

    @Test(arguments: [
        "",
        "   ",
        "<html><body>404</body></html>",
        "1.2.3\n4.5.6",
        "curl: (6) Could not resolve host; error",
        String(repeating: "1.", count: 25),
    ])
    func clearsJunk(_ raw: String) {
        #expect(sanitizedVersion(raw) == "")
    }
}
