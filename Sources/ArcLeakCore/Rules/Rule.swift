internal import ReportSupport

/// A memory rule: a pure function from one type's facts to findings.
///
/// Rules never see syntax trees — only `TypeFacts` — which keeps them trivially
/// testable and keeps tree lifetime confined to extraction.
protocol Rule: Sendable {
    /// Rule ids this rule can emit (used for config gating).
    static var emits: [RuleID] { get }
    static func check(type: TypeFacts, path: String, configuration: Configuration) -> [Finding]
}

/// A rule that needs the whole analyzed corpus at once (cross-file analysis,
/// e.g. the ownership graph). Runs after all per-file extraction completes.
/// `index`, when present, resolves types declared outside the analyzed corpus.
protocol CorpusRule: Sendable {
    static var emits: [RuleID] { get }
    static func check(
        corpus: [FileFacts],
        configuration: Configuration,
        index: (any IndexReading)?
    ) -> [Finding]
}

/// Applies every enabled rule to every type in a file.
public enum RuleEngine {
    private static let rules: [any Rule.Type] = [
        StoredClosureStrongSelfRule.self,
        TimerRetainsSelfRule.self,
        NotificationObserverLeakRule.self,
        CombineSinkSelfCycleRule.self,
        CombineAssignSelfCycleRule.self,
        TaskNonterminatingSelfRule.self,
        UnstoredLifetimeTokenRule.self,
        URLSessionDelegateLeakRule.self,
        DispatchSourceCycleRule.self,
        UnownedOutlivesOwnerRule.self,
        DeadWeakCaptureRule.self,
        DelegateStrongPropertyRule.self,
        WebViewScriptHandlerRule.self,
        KVOObservationSelfCycleRule.self,
        ContinuationOverwriteRule.self,
    ]

    private static let corpusRules: [any CorpusRule.Type] = [
        MutualStrongPropertiesRule.self
    ]

    /// - Parameter systemEntryPoints: type names project files tell the
    ///   system to create; findings on them become notes.
    public static func check(
        file: FileFacts,
        configuration: Configuration,
        systemEntryPoints: Set<String> = []
    ) -> [Finding] {
        var findings: [Finding] = []
        for type in file.types {
            let isSystemEntryPoint = systemEntryPoints.contains(type.name)
            var typeFindings: [Finding] = []
            for rule in rules where rule.emits.contains(where: configuration.isEnabled) {
                typeFindings.append(
                    contentsOf: rule.check(type: type, path: file.path, configuration: configuration)
                        .filter { configuration.isEnabled($0.rule) }
                )
            }
            // The opt-in security pack reads the type's own findings.
            typeFindings = SecurityPack.apply(
                to: typeFindings,
                type: type,
                path: file.path,
                configuration: configuration
            )
            findings.append(
                contentsOf: isSystemEntryPoint
                    ? typeFindings.map { ProjectContext.systemEntryPoint($0, typeName: type.name) }
                    : typeFindings
            )
        }
        return findings.sorted()
    }

    /// Cross-file rules over the whole corpus. `corpus` must be pre-sorted by
    /// path for deterministic output (the Analyzer guarantees this). `index`,
    /// when present, lets corpus rules resolve externally declared types.
    public static func checkCorpus(
        corpus: [FileFacts],
        configuration: Configuration,
        index: (any IndexReading)? = nil
    ) -> [Finding] {
        var findings: [Finding] = []
        for rule in corpusRules where rule.emits.contains(where: configuration.isEnabled) {
            findings.append(
                contentsOf: rule.check(corpus: corpus, configuration: configuration, index: index)
                    .filter { configuration.isEnabled($0.rule) }
            )
        }
        return findings.sorted()
    }
}
