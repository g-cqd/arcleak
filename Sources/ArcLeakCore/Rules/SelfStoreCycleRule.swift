import ProjectModel
import Summaries

/// Reference cycles proven from what functions actually store (analyzerkit ADR-0034): a method stores its own `self`,
/// or a closure that captures `self` strongly, into an object `self` keeps through strong stored properties — directly,
/// through a setter or helper at any depth, through an initializer (`self.child = Child(owner: self)`), or via a
/// retaining primitive (`button.addAction(UIAction { … self … }, for:)`).
///
/// Emits `stored-closure-strong-self` for a closure cycle and `mutual-strong-properties` for a direct-`self` cycle,
/// skipping any site the syntactic rules already reported so nothing is duplicated. When a cycle's type clears one of
/// its links to `nil` in a method, the finding is withheld unless it is a closure cycle (whose severity drops to
/// warning, matching ``StoredClosureStrongSelfRule``).
struct SelfStoreCycleRule {
    static func check(
        sources: [(path: String, source: String)],
        conditions: CompilationConditions,
        configuration: Configuration,
        existing: [Finding]
    ) -> [Finding] {
        let wantClosure = configuration.isEnabled(.storedClosureStrongSelf)
        let wantMutual = configuration.isEnabled(.mutualStrongProperties)
        guard wantClosure || wantMutual, !sources.isEmpty else { return [] }

        let program = Program(sources: sources, conditions: conditions)
        let demand = program.functionsPassingSelf
        guard !demand.isEmpty else { return [] }
        let summaries = Summaries(program, demand: demand)
        let found = SelfStoreCycles.find(program, summaries)

        let reportedLocations = Set(existing.map { Site(path: $0.path, line: $0.line, rule: $0.rule) })
        // Mutual-strong-properties reports once per SCC; avoid duplicating a cycle whose first link is already covered.
        let reportedMutualEdges = Set(
            existing.filter { $0.rule == .mutualStrongProperties }.map { "\($0.path):\($0.line)" }
        )

        var findings: [Finding] = []
        var seen: Set<Site> = []
        for cycle in found.cycles {
            guard let location = program.location(of: cycle.function, offset: cycle.offset) else { continue }
            if cycle.viaClosure {
                guard wantClosure else { continue }
                let site = Site(path: location.path, line: location.line, rule: .storedClosureStrongSelf)
                guard !reportedLocations.contains(site), seen.insert(site).inserted else { continue }
                findings.append(closureFinding(cycle, location: location, configuration: configuration))
            } else {
                // Direct `self` stored across a chain: withheld when the type tears the link down (`= nil`) or when a
                // catalog retention with its own invalidation contract (URLSession, CADisplayLink, Timer) holds it.
                guard wantMutual, !cycle.cleared, cycle.retention == nil else { continue }
                let site = Site(path: location.path, line: location.line, rule: .mutualStrongProperties)
                guard !reportedLocations.contains(site),
                    !reportedMutualEdges.contains("\(location.path):\(location.line)"),
                    seen.insert(site).inserted
                else { continue }
                findings.append(directFinding(cycle, location: location, configuration: configuration))
            }
        }
        return findings
    }

    private struct Site: Hashable {
        let path: String
        let line: Int
        let rule: RuleID
    }

    private static func closureFinding(
        _ cycle: SelfStoreCycle,
        location: (path: String, line: Int),
        configuration: Configuration
    ) -> Finding {
        let chain = (["self"] + cycle.hops + (cycle.retention.map { [$0] } ?? []) + ["closure", "self"])
            .joined(separator: " → ")
        let target = cycle.hops.joined(separator: ".")
        let severity: Severity =
            (cycle.cleared || cycle.hops.count > 1 || cycle.retention != nil)
            ? min(configuration.severity(for: .storedClosureStrongSelf), .warning)
            : configuration.severity(for: .storedClosureStrongSelf)
        let message: String
        if let retention = cycle.retention {
            message =
                "closure retained via '\(retention)' on '\(target)' captures self strongly — retain cycle: \(chain)"
        } else {
            let suffix = cycle.cleared ? " until '\(target)' is set to nil" : ""
            message =
                "closure stored in '\(target)' captures self strongly — retain cycle: \(chain)\(suffix)"
        }
        let valueNote =
            cycle.valueTypeHops.isEmpty
            ? ""
            : " (\(cycle.valueTypeHops.joined(separator: ", ")) is a value type stored inline on the class, so its strong references still keep self alive)"
        return Finding(
            rule: .storedClosureStrongSelf,
            severity: severity,
            path: location.path,
            line: location.line,
            column: 1,
            message: message,
            note: "capture [weak self], or break one strong link along \(chain)\(valueNote)"
        )
    }

    private static func directFinding(
        _ cycle: SelfStoreCycle,
        location: (path: String, line: Int),
        configuration: Configuration
    ) -> Finding {
        let owner = cycle.function.type ?? "self"
        let chain = ([owner] + cycle.hops + [owner]).joined(separator: " → ")
        let kept = cycle.keptAs.map { " (\($0))" } ?? ""
        return Finding(
            rule: .mutualStrongProperties,
            severity: configuration.severity(for: .mutualStrongProperties),
            path: location.path,
            line: location.line,
            column: 1,
            message:
                "'\(cycle.function)' stores self strongly in '\(cycle.hops.joined(separator: "."))'\(kept) — retain cycle: \(chain)",
            note:
                "every property along \(chain) is strong; make the back-reference weak or break it on teardown"
                + (cycle.valueTypeHops.isEmpty
                    ? ""
                    : " (\(cycle.valueTypeHops.joined(separator: ", ")) is a value type stored inline on the class, so its strong references still keep self alive)")
        )
    }
}
