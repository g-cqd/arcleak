import ProjectModel
internal import ReportSupport

/// `publisher.sink { self.… }` stored into `self`'s cancellables — closed cycle:
/// self → cancellable set → AnyCancellable → sink closure → self. Also fires on
/// user-declared `sinkWrapper` contracts (custom Combine wrappers like
/// `React.to`) whose returned token is stored on `self`, and on reactive
/// subscriptions (`disposeBag` / `signalDisposable` contracts, built in for
/// RxSwift `subscribe`/`bind`/`drive` + `.disposed(by:)` and SwiftSignalKit
/// `start(next:)`) whose Disposable `self` keeps.
struct CombineSinkSelfCycleRule: Rule {
    static let emits: [RuleID] = [.combineSinkSelfCycle]

    static func check(type: TypeFacts, path: String, configuration: Configuration) -> [Finding] {
        guard type.isReferenceType == true else { return [] }
        // XCTestCase cycles fire like any other — test instances never
        // deinit during a run, so leaked ones accumulate; the note names the
        // test context so deliberate assertion plumbing can be accepted.
        let isTestCase = type.inheritedTypeNames.contains("XCTestCase")
        return type.apiCalls.compactMap { call in
            guard call.feedsSinkCycleRule,
                call.closureSelfCapture?.isStrong == true,
                call.consumption.storesIntoSelf,
                call.upstreamFiniteness != .finite
            else { return nil }

            // A user-declared wrapper hides the real sink; name the token by
            // its contract diagnostic name and say "wrapper closure".
            let closureNoun: String
            let tokenNoun: String
            var holder = "cancellable"
            var ending = "the publisher completes or cancel() runs"
            switch call.kind {
            case .userSinkWrapper(let name):
                closureNoun = "wrapper closure"
                tokenNoun = name
            case .reactiveSubscription(let name):
                closureNoun = "subscription closure"
                tokenNoun = name
                holder = "disposable"
                ending = "the source completes or the subscription is disposed"
            default:
                closureNoun = "sink closure"
                tokenNoun = "its AnyCancellable"
            }

            let severity: Severity
            var note: String
            switch call.upstreamFiniteness {
            case .infinite:
                severity = configuration.severity(for: .combineSinkSelfCycle)
                note =
                    "capture [weak self] in the \(closureNoun); the upstream never completes, so only explicit cancel() can break the cycle — deinit cannot"
            case .unknown, .finite:
                severity = .warning
                note =
                    "capture [weak self]; upstream completion could not be determined — the cycle persists until \(ending)"
            }
            var message =
                "retain cycle: \(closureNoun) captures self strongly and \(tokenNoun) is stored on self (self → \(holder) → closure → self)"
            if call.selfCaptureViaNestedListOnly {
                // The dev sees only a nested [weak self] and will disbelieve a
                // bare "captures self strongly" — spell the mechanism out.
                message =
                    "retain cycle: the \(closureNoun) captures self strongly — its only `self` sits in a nested closure's capture list, and forming that nested [weak self] box forces the \(closureNoun) itself to capture self strongly (self → \(holder) → closure → self)"
                note = "the nested [weak self] does not protect the outer closure; " + note
            }
            if isTestCase {
                note +=
                    " — XCTest holds test instances for the whole run, so this instance never deinits; if it is deliberate assertion plumbing, accept it with // @al:accept"
            }
            return Finding(
                rule: .combineSinkSelfCycle,
                severity: severity,
                path: path,
                line: call.position.line,
                column: call.position.column,
                message: message,
                note: note
            )
        }
    }
}

extension ResultConsumption {
    /// The token ends up owned by `self` (member assignment or `store(in:)` on a member).
    var storesIntoSelf: Bool {
        switch self {
        case .storedToSelfMember: true
        case .chainedStoreIn(let memberOfSelf): memberOfSelf
        default: false
        }
    }
}
