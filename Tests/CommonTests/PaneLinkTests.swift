import XCTest
@testable import Common

final class PaneLinkTests: XCTestCase {
    private let files: Set<String> = ["/repo/src/a.swift", "/repo/odd:12", "/home/me/notes.md", "/etc/hosts"]

    private func resolve(_ raw: String) -> String? {
        PanePath.resolve(raw, cwd: "/repo", home: "/home/me", exists: files.contains)
    }

    func testRelativePathsStartAtThePaneCwd() {
        XCTAssertEqual(resolve("src/a.swift"), "/repo/src/a.swift")
        XCTAssertEqual(resolve("./src/../src/a.swift"), "/repo/src/a.swift")
        XCTAssertEqual(resolve("/etc/hosts"), "/etc/hosts")
        XCTAssertEqual(resolve("~/notes.md"), "/home/me/notes.md")
        XCTAssertNil(resolve("src/nope.swift"))
        XCTAssertNil(resolve(""))
    }

    func testLineAndColumnAreNotPartOfTheName() {
        XCTAssertEqual(resolve("src/a.swift:12"), "/repo/src/a.swift")
        XCTAssertEqual(resolve("src/a.swift:12:3"), "/repo/src/a.swift")
        XCTAssertEqual(resolve("src/a.swift:12:"), "/repo/src/a.swift")
        // Unless a file really is called that.
        XCTAssertEqual(resolve("odd:12"), "/repo/odd:12")
    }

    func testOnlyRealSchemesAreURLs() {
        XCTAssertEqual(PaneLink.parse("https://x.dev/a"), .url(URL(string: "https://x.dev/a")!))
        XCTAssertEqual(PaneLink.parse("mailto:me@x.dev"), .url(URL(string: "mailto:me@x.dev")!))
        XCTAssertEqual(PaneLink.parse("main.swift:12"), .path("main.swift:12"))
        XCTAssertEqual(PaneLink.parse("src/a.swift"), .path("src/a.swift"))
        XCTAssertEqual(PaneLink.parse("file:///etc/hosts"), .path("/etc/hosts"))
    }

    func testLoopbackWebURLsNeedATunnel() {
        XCTAssertEqual(PaneLink.loopbackPort(URL(string: "http://localhost:3000/x")!), 3000)
        XCTAssertEqual(PaneLink.loopbackPort(URL(string: "http://127.0.0.1:8080")!), 8080)
        XCTAssertEqual(PaneLink.loopbackPort(URL(string: "http://[::1]:5173/")!), 5173)
        XCTAssertEqual(PaneLink.loopbackPort(URL(string: "http://0.0.0.0:8000")!), 8000)
        XCTAssertEqual(PaneLink.loopbackPort(URL(string: "https://localhost/")!), 443)
        XCTAssertNil(PaneLink.loopbackPort(URL(string: "https://x.dev:3000")!))
        XCTAssertNil(PaneLink.loopbackPort(URL(string: "ssh://localhost:22")!))
    }

    func testTunneledKeepsEverythingButTheAuthority() {
        let url = URL(string: "http://127.0.0.1:3000/app?q=1#top")!
        XCTAssertEqual(PaneLink.tunneled(url, localPort: 54321)?.absoluteString,
                       "http://localhost:54321/app?q=1#top")
    }

    func testShellWords() {
        XCTAssertEqual(ShellWord.quote("/tmp/a-b_c.png"), "/tmp/a-b_c.png")
        XCTAssertEqual(ShellWord.quote("/tmp/my shot.png"), "'/tmp/my shot.png'")
        XCTAssertEqual(ShellWord.quote("it's"), #"'it'\''s'"#)
        XCTAssertEqual(ShellWord.quote("$(rm -rf ~)"), "'$(rm -rf ~)'")
        XCTAssertEqual(ShellWord.quote(""), "''")
    }
}
