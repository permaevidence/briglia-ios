import XCTest

/// Requirements a test states, recorded twice: as an XCTest issue (for its
/// message and line) and in a list the test **throws** at its end.
///
/// Why (slice 5, round 1, the "R1 oddity"): in this suite XCTest was seen
/// dropping issues recorded by the test body of an async test, at random
/// (`XCTFail` and `XCTAssert*` alike: `testRun.failureCount` did not grow,
/// nothing reached the log or the result bundle; not an assertion in a
/// detached task, a closure or after the test's end; reruns of the same
/// test lost different ones, or none; the cause inside XCTest is not found).
/// The mitigation: an unmet requirement is also kept here and thrown by
/// `done()`, and a thrown error is recorded by XCTest's own invocation of the
/// test method, not by the body. Shown to work, not proved: on `d8dab2e` the
/// thrown list carried a requirement whose body-side issue was lost, and a
/// positive control fails through it (slice 5, round 2). Which tests use it:
/// the link layer's slice-5 tests (SliceFiveFileTests, SliceFiveAckTests,
/// SliceFiveRoundOneTests, SliceFiveRoundTwoTests). Plain XCTAssert remains in
/// the synchronous model tests (BrigliaModelTests, SliceFiveRoundOneModelTests
/// among them) and in the earlier slices' suites.
struct Checks {
    struct Failed: Error, CustomStringConvertible {
        let failures: [String]
        var description: String { "requirements not met: " + failures.joined(separator: " | ") }
    }
    private(set) var failures: [String] = []

    mutating func require(_ condition: Bool, _ message: @autoclosure () -> String, file: StaticString = #filePath, line: UInt = #line) {
        guard !condition else { return }
        let text = message()
        failures.append("line \(line): \(text)")
        XCTFail(text, file: file, line: line)
    }

    /// Waits until the condition holds (as `until`), a requirement when it
    /// never does.
    mutating func eventually(
        _ what: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line,
        _ condition: () async -> Bool
    ) async {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if await condition() { return }
            try? await Task.sleep(nanoseconds: 5_000_000)
        }
        require(false, "did not happen in \(timeout) s: \(what)", file: file, line: line)
    }

    // The XCTAssert forms, as requirements (a throwing operand is a failed
    // requirement, as in XCTest).
    private mutating func check(_ body: () throws -> Bool, _ say: (String) -> String, _ message: () -> String, file: StaticString, line: UInt) {
        do {
            let ok = try body()
            require(ok, say(message()), file: file, line: line)
        } catch {
            require(false, "threw \(error): \(message())", file: file, line: line)
        }
    }
    mutating func isTrue(_ a: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        check({ try a() }, { "is not true: \($0)" }, m, file: file, line: line)
    }
    mutating func isFalse(_ a: @autoclosure () throws -> Bool, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        check({ try !a() }, { "is not false: \($0)" }, m, file: file, line: line)
    }
    mutating func equal<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        var shown = ""
        check({ let x = try a(), y = try b(); shown = "(\(x)) is not equal to (\(y))"; return x == y }, { "\(shown) \($0)" }, m, file: file, line: line)
    }
    mutating func notEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        var shown = ""
        check({ let x = try a(), y = try b(); shown = "(\(x)) is equal to (\(y))"; return x != y }, { "\(shown) \($0)" }, m, file: file, line: line)
    }
    mutating func lessThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        var shown = ""
        check({ let x = try a(), y = try b(); shown = "(\(x)) is not less than (\(y))"; return x < y }, { "\(shown) \($0)" }, m, file: file, line: line)
    }
    mutating func greaterOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        var shown = ""
        check({ let x = try a(), y = try b(); shown = "(\(x)) is less than (\(y))"; return x >= y }, { "\(shown) \($0)" }, m, file: file, line: line)
    }
    mutating func isNil<T>(_ a: @autoclosure () throws -> T?, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        var shown = ""
        check({ let x = try a(); shown = "(\(String(describing: x))) is not nil"; return x == nil }, { "\(shown) \($0)" }, m, file: file, line: line)
    }
    mutating func notNil<T>(_ a: @autoclosure () throws -> T?, _ m: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line) {
        check({ try a() != nil }, { "is nil: \($0)" }, m, file: file, line: line)
    }

    /// At the end of the test.
    func done() throws {
        if !failures.isEmpty { throw Failed(failures: failures) }
    }
}

