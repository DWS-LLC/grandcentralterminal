import XCTest
@testable import Common

final class SSHCommandTests: XCTestCase {
    private func dest(_ line: String) -> String? {
        SSHCommand.dest(line.split(separator: " ").map(String.init))
    }

    func testKeepsWhatDecidesWhereItGoes() {
        XCTAssertEqual(dest("ssh box"), "box")
        XCTAssertEqual(dest("/usr/bin/ssh me@box"), "me@box")
        XCTAssertEqual(dest("ssh -p 2222 -i key -J bastion me@box"), "-p 2222 -i key -J bastion me@box")
        XCTAssertEqual(dest("ssh -o User=me -l root box"), "-o User=me -l root box")
        XCTAssertEqual(dest("ssh box -p 2222"), "-p 2222 box")
    }

    func testDropsTheRunningSessionsOwn() {
        XCTAssertEqual(dest("ssh -tA -L 80:x:80 -D 1080 -N box"), "box")
        XCTAssertEqual(dest("ssh box htop -p 12"), "box")
        XCTAssertEqual(dest("ssh -o RemoteCommand=tmux -o LocalForward=1 box"), "box")
        XCTAssertEqual(dest("ssh -- box ls"), "box")
    }

    func testBundledLetters() {
        XCTAssertEqual(dest("ssh -tp2222 box"), "-p 2222 box")
        XCTAssertEqual(dest("ssh -4Ap 2222 box"), "-4 -p 2222 box")
    }

    func testNotADestination() {
        XCTAssertNil(dest("sshd box"))
        XCTAssertNil(dest("ssh"))
        XCTAssertNil(dest("ssh -p"))
        XCTAssertNil(SSHCommand.dest(["ssh", "-o", "ProxyCommand nc %h", "box"]))
        // "--" ends the options, so this would be a host that reads as one.
        XCTAssertNil(SSHCommand.dest(["ssh", "--", "-oProxyCommand=x"]))
    }
}
