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

    // Same number: 127.0.0.1 and localhost are different origins, leave it be.
    func testATunnelOnTheSamePortLeavesTheURLAlone() {
        let url = URL(string: "http://127.0.0.1:3000/app")!
        XCTAssertEqual(PaneLink.tunneled(url, localPort: 3000), url)
        XCTAssertEqual(PaneLink.tunneled(URL(string: "http://0.0.0.0:3000/")!, localPort: 3000)?.absoluteString,
                       "http://localhost:3000/")
        XCTAssertEqual(PaneLink.tunneled(URL(string: "http://[::1]:3000/")!, localPort: 3000)?.absoluteString,
                       "http://localhost:3000/")
    }

    func testSignInPagesNameTheirWayBack() {
        func port(_ s: String) -> UInt16? { PaneLink.callbackPort(URL(string: s)!) }
        XCTAssertEqual(port("https://idp.dev/auth?a=1&redirect_uri=http%3A%2F%2Flocalhost%3A8085%2Fcb"), 8085)
        XCTAssertEqual(port("https://idp.dev/auth?redirect_uri=http%3A%2F%2F127.0.0.1%3A9999"), 9999)
        XCTAssertNil(port("https://idp.dev/auth?redirect_uri=https%3A%2F%2Fapp.dev%2Fcb"))
        XCTAssertNil(port("https://idp.dev/auth"))
        XCTAssertNil(port("http://localhost:3000/?next=http%3A%2F%2Flocalhost%3A1"))
    }

    func testShellWords() {
        XCTAssertEqual(ShellWord.quote("/tmp/a-b_c.png"), "/tmp/a-b_c.png")
        XCTAssertEqual(ShellWord.quote("/tmp/my shot.png"), "'/tmp/my shot.png'")
        XCTAssertEqual(ShellWord.quote("it's"), #"'it'\''s'"#)
        XCTAssertEqual(ShellWord.quote("$(rm -rf ~)"), "'$(rm -rf ~)'")
        XCTAssertEqual(ShellWord.quote(""), "''")
    }
}
