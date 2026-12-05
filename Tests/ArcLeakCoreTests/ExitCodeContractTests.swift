import AnalyzerTestKit
import Foundation
import Testing

@Suite(.serialized) struct ExitCodeContractTests {
    private static let spec = ExitCodeContractSpec(
        tool: "arcleak",
        findingSource: """
            final class Box {
                var handler: (() -> Void)?
                func arm() { handler = { self.fire() } }
                func fire() {}
            }
            """,
        configurationForSeverity: { severity in
            #"{"rules": {"stored-closure-strong-self": {"severity": "\#(severity)"}}}"#
        },
        packageRoot: URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    )

    @Test func `ADR-0018 exit code contract holds across severities, usage, unreadable corpus, config, and output`()
        throws
    {
        let failures = try Self.spec.verifyAll()
        #expect(failures.isEmpty, "\(failures.joined(separator: "\n"))")
    }
}
