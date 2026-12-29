//
//  LabelValidationTests.swift
//  patcherTests
//

import Foundation
import Testing

struct LabelValidationTests {

    private let good = """
    foo)
        name="Foo"
        type="dmg"
        downloadURL="https://example.com/Foo.dmg"
        expectedTeamID="ABCDE12345"
        ;;

    """

    private func problem(_ text: String, label: String = "foo") -> LabelValidation.Problem? {
        LabelValidation.problem(label: label, data: Data(text.utf8))
    }

    @Test func aWellFormedLabelPasses() {
        #expect(problem(good) == nil)
    }

    @Test func aLabelWithoutATrailingNewlinePasses() {
        #expect(problem(String(good.dropLast())) == nil)
    }

    @Test func aTrailingCommentIsFine() {
        // The runner puts "; esac" on its own line, so a last-line comment can't swallow it.
        #expect(problem(good + "# a note at the end") == nil)
    }

    @Test func multiLinePatternsAndAliasesMatch() {
        let text = """
        foo-install|\\
        foo|\\
        foo-update)
            name="Foo"
            ;;
        """
        #expect(problem(text) == nil)
        #expect(problem(text, label: "foo-update") == nil)
    }

    @Test func aPatternWithACommentMatches() {
        #expect(problem("foo) # the Foo app\n    name=\"Foo\"\n    ;;\n") == nil)
    }

    @Test func aGlobPatternMatches() {
        #expect(problem("foo*)\n    name=\"Foo\"\n    ;;\n", label: "foobar") == nil)
    }

    @Test func aPatternForAnotherLabelIsInvalid() {
        #expect(problem(good, label: "foobar") == .patternMismatch(["foo"]))
    }

    @Test func aFileWithoutACasePatternIsInvalid() {
        #expect(problem("name=\"Foo\"\n;;\n") == .noCasePattern)
    }

    @Test func anEmptyOrCommentOnlyFileIsInvalid() {
        #expect(problem("") == .empty)
        #expect(problem("# nothing here\n\n") == .empty)
    }

    @Test func aMissingFinalTerminatorIsInvalid() {
        #expect(problem("foo)\n    name=\"Foo\"\n") == .noFinalTerminator)
    }

    @Test func windowsLineEndingsAreInvalid() {
        #expect(problem(good.replacingOccurrences(of: "\n", with: "\r\n")) == .windowsLineEndings)
    }

    @Test func nonUTF8IsInvalid() {
        #expect(LabelValidation.problem(label: "foo", data: Data([0x66, 0x6f, 0xff, 0xfe])) == .notUTF8)
    }

    @Test func aSyntaxErrorIsInvalid() {
        let text = "foo)\n    name=\"Foo\n    ;;\n"
        guard case .syntax = problem(text) else {
            Issue.record("expected a syntax problem, got \(String(describing: problem(text)))")
            return
        }
    }

    @Test func aStrayEsacIsASyntaxError() {
        let text = "foo)\n    name=\"Foo\"\n    ;;\nesac\n;;\n"
        guard case .syntax = problem(text) else {
            Issue.record("expected a syntax problem, got \(String(describing: problem(text)))")
            return
        }
    }

    @Test func evalTextPutsEsacOnItsOwnLine() {
        #expect(LabelValidation.evalText("foo)\n  a=1\n  ;;\n# end\n\n")
                == "case \"$label\" in foo)\n  a=1\n  ;;\n# end\n; esac")
    }

    // MARK: - Cache

    private func tempCacheURL() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("label_validation_\(UUID().uuidString).json")
    }

    @Test func theCacheChecksAFileOnlyOncePerVersion() throws {
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var checks = 0
        let countingCheck: (String) -> String? = { _ in checks += 1; return nil }

        let cache = LabelValidation.Cache(fileURL: url)
        #expect(cache.problem(label: "foo", data: Data(good.utf8), syntaxError: countingCheck) == nil)
        #expect(cache.problem(label: "foo", data: Data(good.utf8), syntaxError: countingCheck) == nil)
        #expect(checks == 1)
        try cache.saveIfNeeded()

        // A new process reads the saved result instead of checking again.
        let reloaded = LabelValidation.Cache(fileURL: url)
        #expect(reloaded.problem(label: "foo", data: Data(good.utf8), syntaxError: countingCheck) == nil)
        #expect(checks == 1)

        // A changed file is checked again.
        let changed = good.replacingOccurrences(of: "foo)", with: "bar)")
        #expect(reloaded.problem(label: "foo", data: Data(changed.utf8), syntaxError: countingCheck)
                == LabelValidation.Problem.patternMismatch(["bar"]).description)
    }

    @Test func pruningDropsLabelsThatAreGone() throws {
        let url = tempCacheURL()
        defer { try? FileManager.default.removeItem(at: url) }
        var checks = 0
        let countingCheck: (String) -> String? = { _ in checks += 1; return nil }

        let cache = LabelValidation.Cache(fileURL: url)
        _ = cache.problem(label: "foo", data: Data(good.utf8), syntaxError: countingCheck)
        cache.prune(keeping: [])
        _ = cache.problem(label: "foo", data: Data(good.utf8), syntaxError: countingCheck)
        #expect(checks == 2)
    }
}
