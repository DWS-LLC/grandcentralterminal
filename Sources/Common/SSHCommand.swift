// The machine behind an `ssh` someone typed into a pane, as a destination we
// can dial again for a tunnel or a file.
//
//   ssh -t -p 2222 -L 80:x:80 me@box htop  ─►  "-p 2222 me@box"
//
// Only what decides where and as whom it connects is kept. The rest (its
// forwards, its tty, its command) belongs to the session already running.

import Foundation

public enum SSHCommand {
    private static let program = "ssh"
    private static let endOfOptions = "--"
    // From ssh(1): the letters that take a value.
    private static let valued = Set("BbcDEeFIiJLlmOoPpQRSWw")
    private static let keptValued = Set("BbcFIiJlmopS")
    private static let keptPlain = Set("46")
    // -o settings that would replay the running session's side effects.
    private static let sessionOptions: Set<String> = [
        "localforward", "remoteforward", "dynamicforward", "remotecommand", "requesttty",
        "localcommand", "permitlocalcommand", "forkafterauthentication", "sessiontype", "stdinnull",
    ]

    /// Nil when argv isn't ssh going somewhere, or when a kept value has a
    /// space in it: destinations are split on whitespace further down.
    public static func dest(_ argv: [String]) -> String? {
        guard let name = argv.first, (name as NSString).lastPathComponent == program else { return nil }

        var kept = [String]()
        var host: String?
        var i = 1
        while i < argv.count {
            let word = argv[i]
            i += 1

            guard word.hasPrefix("-"), word != "-", word != endOfOptions else {
                // Options may follow the host; a second plain word is the command.
                guard host == nil else { break }
                if word == endOfOptions { continue }
                host = word
                continue
            }

            // "-tp2222", "-tp 2222": plain letters, then maybe one with a value.
            let letters = Array(word.dropFirst())
            for (at, letter) in letters.enumerated() {
                guard valued.contains(letter) else {
                    if keptPlain.contains(letter) { kept.append("-\(letter)") }
                    continue
                }

                var value = String(letters[(at + 1)...])
                if value.isEmpty {
                    guard i < argv.count else { return nil }
                    value = argv[i]
                    i += 1
                }
                if keeps(letter, value) { kept += ["-\(letter)", value] }
                break
            }
        }

        guard let host, !host.hasPrefix("-") else { return nil }
        let words = kept + [host]
        guard words.allSatisfy({ !$0.isEmpty && !$0.contains(where: \.isWhitespace) }) else { return nil }

        return words.joined(separator: " ")
    }

    private static func keeps(_ letter: Character, _ value: String) -> Bool {
        guard letter == "o" else { return keptValued.contains(letter) }

        let key = value.prefix { $0 != "=" && !$0.isWhitespace }
        return !sessionOptions.contains(key.lowercased())
    }
}
