// The part of XCTest that Tests/TinycapCoreTests uses, for Macs with only the Command
// Line Tools: XCTest and `xctest` come with Xcode. scripts/test.sh builds this as a module
// named XCTest when Xcode isn't there, so the same test files run unchanged.
import Foundation
import ObjectiveC

@objcMembers
open class XCTestCase: NSObject {
    public override required init() { super.init() }
    open func setUp() {}
    open func tearDown() {}
}

public struct XCTUnwrapError: LocalizedError {
    public var errorDescription: String? { "XCTUnwrap found nil" }
}

/// Runs every `test…` method of every XCTestCase subclass in the program, as `xctest` does.
public enum TestRunner {
    nonisolated(unsafe) fileprivate static var failures = 0

    public static func runAll() -> Never {
        setvbuf(stdout, nil, _IONBF, 0)
        var tests = 0, failedTests = 0
        for type in testCases() {
            for selector in testMethods(of: type) {
                let before = failures
                let test = type.init()
                test.setUp()
                run(selector, on: test)
                test.tearDown()
                tests += 1
                let failed = failures > before
                if failed { failedTests += 1 }
                print("\(failed ? "FAILED" : "passed")  \(type).\(name(of: selector))")
            }
        }
        // No tests found means the runner is broken, not that everything passed.
        if tests == 0 { print("No tests found") }
        print("Executed \(tests) tests, with \(failedTests) failed (XCTest stand-in: Xcode not installed)")
        exit(tests > 0 && failures == 0 ? 0 : 1)
    }

    /// Only this program's own classes: touching every class in the process crashes on some.
    private static func testCases() -> [XCTestCase.Type] {
        var count: UInt32 = 0
        guard let image = class_getImageName(XCTestCase.self),
              let names = objc_copyClassNamesForImage(image, &count) else { return [] }
        defer { free(names) }
        return (0..<Int(count)).compactMap { objc_getClass(names[$0]) as? XCTestCase.Type }
            .filter { $0 != XCTestCase.self }
            .sorted { "\($0)" < "\($1)" }
    }

    private static let throwingSuffix = "AndReturnError:"

    private static func testMethods(of type: XCTestCase.Type) -> [Selector] {
        var count: UInt32 = 0
        guard let methods = class_copyMethodList(type, &count) else { return [] }
        defer { free(methods) }
        return (0..<Int(count)).map { method_getName(methods[$0]) }
            .filter { selector in
                let text = NSStringFromSelector(selector)
                guard text.hasPrefix("test") else { return false }
                if !text.contains(":") || text.hasSuffix(throwingSuffix) { return true }
                // An async test would be skipped silently otherwise.
                fail("\(type).\(text): this kind of test isn't supported by the stand-in", #filePath, #line)
                return false
            }
            .sorted { NSStringFromSelector($0) < NSStringFromSelector($1) }
    }

    private static func name(of selector: Selector) -> String {
        NSStringFromSelector(selector).replacingOccurrences(of: throwingSuffix, with: "")
    }

    private static func run(_ selector: Selector, on test: XCTestCase) {
        let implementation = test.method(for: selector)
        if NSStringFromSelector(selector).hasSuffix(throwingSuffix) {
            typealias Throwing = @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>) -> Bool
            var error: NSError?
            if !unsafeBitCast(implementation, to: Throwing.self)(test, selector, &error) {
                fail("threw \(error?.localizedDescription ?? "an error")", #filePath, #line)
            }
        } else {
            typealias Plain = @convention(c) (AnyObject, Selector) -> Void
            unsafeBitCast(implementation, to: Plain.self)(test, selector)
        }
    }

    fileprivate static func fail(_ message: String, _ file: StaticString, _ line: UInt) {
        failures += 1
        print("\(file):\(line): error: \(message)")
    }
}

// MARK: - Assertions

private func check(_ name: String, _ message: () -> String, _ file: StaticString, _ line: UInt, _ body: () throws -> String?) {
    let problem: String?
    do { problem = try body() } catch { problem = "threw \(error)" }
    if let problem { TestRunner.fail("\(name) failed: \(problem) \(message())", file, line) }
}

public func XCTFail(_ message: String = "", file: StaticString = #filePath, line: UInt = #line) {
    TestRunner.fail("failed: \(message)", file, line)
}

public func XCTAssertTrue(_ value: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                          file: StaticString = #filePath, line: UInt = #line) {
    check("XCTAssertTrue", message, file, line) { try value() ? nil : "false" }
}

public func XCTAssertFalse(_ value: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String = "",
                           file: StaticString = #filePath, line: UInt = #line) {
    check("XCTAssertFalse", message, file, line) { try value() ? "true" : nil }
}

public func XCTAssertNil(_ value: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "",
                         file: StaticString = #filePath, line: UInt = #line) {
    check("XCTAssertNil", message, file, line) { try value().map { "\($0) is not nil" } }
}

public func XCTAssertNotNil(_ value: @autoclosure () throws -> Any?, _ message: @autoclosure () -> String = "",
                            file: StaticString = #filePath, line: UInt = #line) {
    check("XCTAssertNotNil", message, file, line) { try value() == nil ? "nil" : nil }
}

public func XCTUnwrap<T>(_ value: @autoclosure () throws -> T?, _ message: @autoclosure () -> String = "",
                         file: StaticString = #filePath, line: UInt = #line) throws -> T {
    guard let value = try value() else { throw XCTUnwrapError() }
    return value
}

public func XCTAssertEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                         _ message: @autoclosure () -> String = "",
                                         file: StaticString = #filePath, line: UInt = #line) {
    check("XCTAssertEqual", message, file, line) {
        let (a, b) = (try a(), try b())
        return a == b ? nil : "\(a) is not equal to \(b)"
    }
}

public func XCTAssertNotEqual<T: Equatable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                            _ message: @autoclosure () -> String = "",
                                            file: StaticString = #filePath, line: UInt = #line) {
    check("XCTAssertNotEqual", message, file, line) {
        let (a, b) = (try a(), try b())
        return a != b ? nil : "\(a) is equal to \(b)"
    }
}

public func XCTAssertEqual<T: Comparable & Numeric>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T, accuracy: T,
                                             _ message: @autoclosure () -> String = "",
                                             file: StaticString = #filePath, line: UInt = #line) {
    check("XCTAssertEqual", message, file, line) {
        let (a, b) = (try a(), try b())
        return a == b || (a > b ? a - b : b - a) <= accuracy ? nil : "\(a) is not equal to \(b) ± \(accuracy)"
    }
}

private func compare<T: Comparable>(_ name: String, _ a: () throws -> T, _ b: () throws -> T, _ message: () -> String,
                                    _ file: StaticString, _ line: UInt, _ holds: (T, T) -> Bool) {
    check(name, message, file, line) {
        let (a, b) = (try a(), try b())
        return holds(a, b) ? nil : "\(a) and \(b)"
    }
}

public func XCTAssertLessThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                             _ message: @autoclosure () -> String = "",
                                             file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertLessThan", a, b, message, file, line, <)
}

public func XCTAssertLessThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                                    _ message: @autoclosure () -> String = "",
                                                    file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertLessThanOrEqual", a, b, message, file, line, <=)
}

public func XCTAssertGreaterThan<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                                _ message: @autoclosure () -> String = "",
                                                file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertGreaterThan", a, b, message, file, line, >)
}

public func XCTAssertGreaterThanOrEqual<T: Comparable>(_ a: @autoclosure () throws -> T, _ b: @autoclosure () throws -> T,
                                                       _ message: @autoclosure () -> String = "",
                                                       file: StaticString = #filePath, line: UInt = #line) {
    compare("XCTAssertGreaterThanOrEqual", a, b, message, file, line, >=)
}
