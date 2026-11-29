import AnalyzerConfiguration
import ArcLeakCore
import ObligationCore
import Testing

/// The obligation checks read arcleak's file: they must accept exactly arcleak's own keys besides `obligations`, or a
/// valid `.arcleak.json` would fail one of the two commands.
@Suite struct ObligationConfigurationTests {
    @Test func `arcleak's own keys are the ones the obligation checks accept beside theirs`() {
        #expect(ObligationCore.Configuration.arcleakKeys == ArcLeakCore.Configuration.sharedReading.keys)
    }
}
