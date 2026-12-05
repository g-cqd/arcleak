// swift-format-ignore-file
import UIKit

// Former Gap 6: a back-reference typed as a supertype or a protocol. Summaries
// follow the store of `self`; the type graph links `owner` to `ChildOwner`'s
// conformers, not `host` to `UIViewController`'s subclasses (an external type).
protocol ChildOwner: AnyObject {}

final class ChildPanel {
    var host: UIViewController?
    var owner: (any ChildOwner)? // #al:expect mutual-strong-properties
}

final class ParentScreen: UIViewController, ChildOwner {
    let panel = ChildPanel()

    func attach() {
        panel.host = self // #al:expect mutual-strong-properties
        panel.owner = self // #al:expect mutual-strong-properties
    }
}

// Closure stored through a setter on self, two levels down, and through a UIControl action.
final class PlayerWithSetter {
    private var onFinish: (() -> Void)?
    func setOnFinish(_ handler: @escaping () -> Void) { onFinish = handler }
    func start() {
        setOnFinish { self.cleanup() } // #al:expect stored-closure-strong-self
    }
    func cleanup() {}
}

final class DeepLeaf { var onTap: (() -> Void)? }
final class DeepBranch { let leaf = DeepLeaf() }
final class DeepRoot {
    let branch = DeepBranch()
    func bind() {
        branch.leaf.onTap = { self.refresh() } // #al:expect stored-closure-strong-self
    }
    func refresh() {}
}

final class ActionController: UIViewController {
    let button = UIButton()
    override func viewDidLoad() {
        super.viewDidLoad()
        button.addAction(UIAction { _ in self.tapped() }, for: .touchUpInside) // #al:expect stored-closure-strong-self
    }
    func tapped() {}
}
