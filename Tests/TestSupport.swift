import Darwin
import Foundation

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func require(_ condition: Bool, _ message: String = "Requirement failed", file: String = #fileID, line: UInt = #line) throws {
    if !condition { throw TestFailure(description: "\(file):\(line): \(message)") }
}

func reportTestFailure(_ error: Error) -> Never {
    FileHandle.standardError.write(Data("FAIL: \(error)\n".utf8))
    Darwin.exit(EXIT_FAILURE)
}
