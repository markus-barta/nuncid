import Foundation

enum ProcessExecutionPolicy {
    static let timeout: TimeInterval = 3
    static let terminationGraceNanoseconds: UInt64 = 125_000_000
    static let killGraceNanoseconds: UInt64 = 125_000_000
}
