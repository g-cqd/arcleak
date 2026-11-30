import Combine
import Foundation
import ObjectiveC

private nonisolated(unsafe) var bagKey: UInt8 = 0

final class AssociatedBagHolder {
    func setup() {
        var cancellables: [AnyCancellable] = []
        NotificationCenter.default
            .publisher(for: .NSCalendarDayChanged)
            .sink { [weak self] _ in _ = self }
            .store(in: &cancellables)
        objc_setAssociatedObject(self, &bagKey, cancellables, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
    }

    func makeSubscriptions() -> Set<AnyCancellable> {
        var bag = Set<AnyCancellable>()
        NotificationCenter.default
            .publisher(for: .NSCalendarDayChanged)
            .sink { [weak self] _ in _ = self }
            .store(in: &bag)
        return bag
    }

    /// Regression: a reactive contract (`start(next:)` / `subscribe`) or `Task` appended into a local bag must not
    /// leave a dangling `apiCalls` index in `localBagStores` when no `APICallFact` is appended.
    func localBagWithTaskAndReactiveAppend(_ signal: AnyObject) {
        var tasks: [Task<Void, Never>] = []
        tasks.append(Task { _ = self })
        _ = tasks.count

        var disposables: [Any] = []
        _ = signal
        _ = disposables
        func start(next: () -> Void) -> Int { next(); return 0 }
        disposables.append(start(next: {}))
        _ = disposables.count
    }
}
