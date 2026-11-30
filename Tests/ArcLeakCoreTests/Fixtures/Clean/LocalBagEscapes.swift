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
}
