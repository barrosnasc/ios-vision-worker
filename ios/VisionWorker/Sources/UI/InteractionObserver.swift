import SwiftUI
import UIKit

/// Observe real window touches, including scrolling and controls, without consuming them.
struct InteractionObserver: UIViewRepresentable {
    var onInteraction: (Bool) -> Void
    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.isUserInteractionEnabled = false
        view.recognizer.action = onInteraction
        return view
    }
    func updateUIView(_ view: ObserverView, context: Context) { view.recognizer.action = onInteraction }
    static func dismantleUIView(_ view: ObserverView, coordinator: ()) { view.detach() }

    final class ObserverView: UIView {
        let recognizer = TouchObserver()
        private weak var observedWindow: UIWindow?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            detach()
            observedWindow = window
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesBegan = false
            recognizer.delaysTouchesEnded = false
            window?.addGestureRecognizer(recognizer)
        }
        func detach() { observedWindow?.removeGestureRecognizer(recognizer); observedWindow = nil }
    }
    final class TouchObserver: UIGestureRecognizer {
        var action: ((Bool) -> Void)?
        override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) { action?(true) }
        override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) { action?(true) }
        override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) { action?(false); state = .failed }
        override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) { state = .failed }
        override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool { false }
        override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }
    }
}
