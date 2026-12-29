//
//  LabelValidation.swift
//  patcher
//
//  Basic checks that a label file can work before patcher runs it.
//

import CryptoKit
import Darwin
import Foundation

/// Checks that a label file is something process_label.sh can load: one Installomator
/// `case` arm for the label its file is named after, ending in `;;`, that zsh can parse.
///
/// A label that fails is skipped and logged, never run, so it isn't marked broken. Nothing
/// tries to repair it, and an invalid managed label doesn't fall back to the Installomator
/// label of the same name. Results are kept per label with the file's SHA-256, so a file
/// is checked again only once it changes.
enum LabelValidation {

    /// Why a label file can't be used.
    enum Problem: Equatable {
        case notUTF8
        case empty
        case windowsLineEndings
        case noCasePattern
        case patternMismatch([String])
        case noFinalTerminator
        case syntax(String)

        var description: String {
            switch self {
            case .notUTF8:            return "it isn't UTF-8 text"
            case .empty:              return "it has no label in it"
            case .windowsLineEndings: return "it has Windows (CRLF) line endings"
            case .noCasePattern:      return "it doesn't start with a case pattern such as \"name)\""
            case .patternMismatch(let patterns):
                return "it defines \(patterns.joined(separator: "|")), not the label its file is named after"
            case .noFinalTerminator:  return "its last line doesn't end with ;;"
            case .syntax(let message): return "zsh can't parse it (\(message))"
            }
        }
    }

    /// The text process_label.sh evals for a label file. `$(cat)` drops trailing newlines,
    /// so `; esac` goes on a line of its own: a last line that is a comment would
    /// otherwise swallow it.
    static func evalText(_ contents: String) -> String {
        var text = contents
        while text.hasSuffix("\n") { text.removeLast() }
        return "case \"$label\" in " + text + "\n; esac"
    }

    /// The problem with a label file's contents, or nil when it can be used.
    /// - Parameter syntaxError: zsh's complaint about a script, or nil when it parses.
    static func problem(label: String, data: Data,
                        syntaxError: (String) -> String? = zshSyntaxError) -> Problem? {
        guard let text = String(data: data, encoding: .utf8) else { return .notUTF8 }
        // Checked on the bytes: Swift treats "\r\n" as one Character.
        if data.contains(0x0D) { return .windowsLineEndings }

        let code = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
        guard !code.isEmpty else { return .empty }

        guard let patterns = casePatterns(code) else { return .noCasePattern }
        guard patterns.contains(where: { matches(pattern: $0, label: label) }) else {
            return .patternMismatch(patterns)
        }
        guard code[code.count - 1].hasSuffix(";;") else { return .noFinalTerminator }
        if let message = syntaxError(evalText(text)) { return .syntax(message) }
        return nil
    }

    /// The alternatives of the label's case pattern (`a|b|c)`), which may run over several
    /// lines ending in `\`. Nil when the first code line doesn't open one.
    static func casePatterns(_ code: [String]) -> [String]? {
        var header = ""
        for line in code {
            if let close = line.firstIndex(of: ")") {
                header += line[..<close]
                let patterns = header.split(separator: "|").map {
                    $0.trimmingCharacters(in: .whitespaces)
                        .trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
                }
                return patterns.contains(where: \.isEmpty) || patterns.isEmpty ? nil : patterns
            }
            guard line.hasSuffix("\\") else { return nil }
            header += line.dropLast()
        }
        return nil
    }

    /// Whether a case pattern alternative matches the label, globs included.
    static func matches(pattern: String, label: String) -> Bool {
        pattern == label || fnmatch(pattern, label, 0) == 0
    }

    /// zsh's first complaint when parsing `script` without running it, or nil when it parses.
    static func zshSyntaxError(_ script: String) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/zsh")
        process.arguments = ["-f", "-n"]
        let input = Pipe(), errors = Pipe()
        process.standardInput = input
        process.standardOutput = FileHandle.nullDevice
        process.standardError = errors
        do { try process.run() } catch { return nil }
        input.fileHandleForWriting.write(Data(script.utf8))
        try? input.fileHandleForWriting.close()
        let stderr = errors.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus != 0 else { return nil }
        let message = String(decoding: stderr, as: UTF8.self)
            .split(separator: "\n").first.map(String.init)?
            .replacingOccurrences(of: "zsh: ", with: "") ?? ""
        return message.isEmpty ? "exit \(process.terminationStatus)" : message
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Results kept per file

    /// The result for each label, kept with the SHA-256 of the file it was found for.
    final class Cache: @unchecked Sendable {
        struct Entry: Codable, Equatable {
            var sha256: String
            /// Problem.description, or nil when the file was fine.
            var problem: String?
        }

        let fileURL: URL
        private let lock = NSLock()
        private var entries: [String: Entry]
        private var dirty = false

        init(fileURL: URL) {
            self.fileURL = fileURL
            entries = (try? Data(contentsOf: fileURL))
                .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        }

        /// The problem with this version of the label's file, checking it if it's new.
        func problem(label: String, data: Data,
                     syntaxError: (String) -> String? = LabelValidation.zshSyntaxError) -> String? {
            let hash = LabelValidation.sha256(data)
            lock.lock(); defer { lock.unlock() }
            if let entry = entries[label], entry.sha256 == hash { return entry.problem }
            let problem = LabelValidation.problem(label: label, data: data, syntaxError: syntaxError)?.description
            entries[label] = Entry(sha256: hash, problem: problem)
            dirty = true
            return problem
        }

        /// Drops labels that no longer have a file.
        func prune(keeping labels: Set<String>) {
            lock.lock(); defer { lock.unlock() }
            let before = entries.count
            entries = entries.filter { labels.contains($0.key) }
            if entries.count != before { dirty = true }
        }

        func saveIfNeeded() throws {
            lock.lock(); defer { lock.unlock() }
            guard dirty else { return }
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(entries).write(to: fileURL, options: .atomic)
            dirty = false
        }
    }

    static let shared = Cache(fileURL: AppConstants.labelValidationFileURL)

    /// Why the label file can't be used, or nil when it can. Unreadable files count as
    /// fine here: the label run reports them as it always has.
    static func problem(label: String, fileURL: URL) -> String? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let problem = shared.problem(label: label, data: data)
        save()
        return problem
    }

    /// Every invalid label among `files`, with its problem. Also forgets labels whose
    /// files are gone.
    static func problems(files: [URL]) -> [String: String] {
        var invalid: [String: String] = [:]
        var labels: Set<String> = []
        for url in files {
            let label = url.deletingPathExtension().lastPathComponent
            labels.insert(label)
            guard let data = try? Data(contentsOf: url) else { continue }
            if let problem = shared.problem(label: label, data: data) { invalid[label] = problem }
        }
        shared.prune(keeping: labels)
        save()
        return invalid
    }

    private static func save() {
        do { try shared.saveIfNeeded() } catch {
            Logger.log("⚠️ Couldn't save label validation results: \(error.localizedDescription) — they'll be checked again next time")
        }
    }
}
