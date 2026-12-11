import XCTest
@testable import Hierogram

final class SessionTests: XCTestCase {
    private func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.sortedKeys]
        return e
    }
    private func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    func testSessionStateRoundTrip() throws {
        var s = Settings.poster
        s.cols = 123
        s.word = "LOOM"
        let state = SessionState(settings: s, sourcePath: "/tmp/x.png",
                                 overrides: ["42": "#", "7": " "],
                                 altText: "a cat", recipeName: "r",
                                 savedAt: Date(timeIntervalSince1970: 1_700_000_000))
        let data = try encoder().encode(state)
        let back = try decoder().decode(SessionState.self, from: data)
        XCTAssertEqual(back.settings, s)
        XCTAssertEqual(back.overrides, state.overrides)
        XCTAssertEqual(back.altText, "a cat")
        XCTAssertEqual(back.sourcePath, "/tmp/x.png")
        XCTAssertEqual(back.recipeName, "r")
        XCTAssertEqual(back.savedAt, state.savedAt)
        XCTAssertEqual(try encoder().encode(back), data, "re-encode must be byte-identical")
    }

    func testEveryJobDefaultSurvivesTheSessionFile() throws {
        for job in [Job.poster, .banner, .reaction] {
            let state = SessionState(settings: Settings.defaults(for: job), sourcePath: nil,
                                     overrides: [:], altText: "", recipeName: nil, savedAt: Date())
            let back = try decoder().decode(SessionState.self, from: encoder().encode(state))
            XCTAssertEqual(back.settings, Settings.defaults(for: job), "\(job.rawValue) defaults must round-trip")
        }
    }

    func testOverrideKeysMapBackToCells() {
        let raw = ["42": "#", "7": " ", "bad": "x", "9": ""]
        var ov: [Int: Character] = [:]
        for (k, v) in raw {
            if let i = Int(k), let ch = v.first { ov[i] = ch }
        }
        XCTAssertEqual(ov, [42: "#", 7: " "])
    }
}