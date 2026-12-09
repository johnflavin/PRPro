import SwiftUI

extension View {
    /// Runs the action when the list is pulled down past its top with the trackpad and let go.
    func pullToRefresh(action: @escaping @MainActor () -> Void) -> some View {
        modifier(PullToRefresh(action: action))
    }
}

private struct PullToRefresh: ViewModifier {
    let action: @MainActor () -> Void
    @State private var pull = PullState()

    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) { PullIndicator(pull: pull) }
            .background(PullMonitor(pull: pull, action: action))
    }
}

@Observable
private final class PullState {
    /// How far a pull that could refresh has the list down past its top, in points.
    var distance: CGFloat = 0

    /// Letting go this far down refreshes.
    static let threshold: CGFloat = 16
}

/// The spinner's spokes, standing still, adding one at a time as the list is pulled: all of them when letting go refreshes.
private struct PullIndicator: View {
    let pull: PullState

    var body: some View {
        if pull.distance > 0 {
            let shown = min(Int(pull.distance / PullState.threshold * 8), 8)
            ZStack {
                ForEach(0..<shown, id: \.self) { index in
                    Capsule()
                        .frame(width: 2, height: 5)
                        .offset(y: -5.5)
                        .frame(width: 16, height: 16)
                        .rotationEffect(.degrees(Double(index) * 45))
                }
            }
            .foregroundStyle(.secondary)
            .frame(width: 16, height: 16)
            .frame(maxWidth: .infinity)
            .frame(height: max(pull.distance, 16))
            .allowsHitTesting(false)
        }
    }
}

private struct PullMonitor: NSViewRepresentable {
    let pull: PullState
    let action: @MainActor () -> Void

    func makeNSView(context: Context) -> PullMonitorView {
        PullMonitorView(pull: pull)
    }

    func updateNSView(_ view: PullMonitorView, context: Context) {
        view.action = action
    }
}

/// Follows trackpad scrolls of the list it sits behind.
private final class PullMonitorView: NSView {
    let pull: PullState
    var action: (@MainActor () -> Void)?
    private weak var scrollView: NSScrollView?
    private var monitor: Any?
    private var boundsObserver: NSObjectProtocol?
    /// A scroll gesture that began over the list, with the list at its top, is under way.
    private var pulling = false

    init(pull: PullState) {
        self.pull = pull
        super.init(frame: .zero)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window == nil {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            return
        }
        if monitor == nil {
            monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                self?.scrolled(with: event)
                return event
            }
        }
        // Wait for the list to be laid out.
        DispatchQueue.main.async { [weak self] in self?.findList() }
    }

    override func layout() {
        super.layout()
        if scrollView?.window !== window { findList() }
    }

    /// How far the list is past its top: positive when pulled down, 0 at the top.
    private var overscroll: CGFloat {
        guard let scrollView else { return -.infinity }
        return -(scrollView.contentView.bounds.minY + scrollView.contentInsets.top)
    }

    /// Each scroll event in the app, before it's handled.
    private func scrolled(with event: NSEvent) {
        guard let scrollView, event.window === window else { return }
        switch event.phase {
        case .began:
            let point = scrollView.convert(event.locationInWindow, from: nil)
            pulling = scrollView.bounds.contains(point) && overscroll > -1
        case .ended:
            if pulling && overscroll >= PullState.threshold { action?() }
            pulling = false
        case .cancelled:
            pulling = false
        default:
            return
        }
        update()
    }

    private func update() {
        let distance = pulling ? max(0, overscroll) : 0
        if pull.distance != distance { pull.distance = distance }
    }

    /// Finds the list's scroll view, the smallest table's scroll view around this view's center, and watches it.
    private func findList() {
        guard let window, let root = window.contentView?.superview ?? window.contentView else { return }
        let center = convert(NSPoint(x: bounds.midX, y: bounds.midY), to: nil)
        var best: NSScrollView?
        func visit(_ view: NSView) {
            if let candidate = view as? NSScrollView, candidate.documentView is NSTableView,
               candidate.convert(candidate.bounds, to: nil).contains(center),
               best.map({ candidate.frame.width * candidate.frame.height < $0.frame.width * $0.frame.height }) ?? true {
                best = candidate
            }
            view.subviews.forEach(visit)
        }
        visit(root)
        guard let best, best !== scrollView else { return }
        scrollView = best
        ResponsiveScrolling.turnOff(for: best)
        // Short lists can be pulled too.
        best.verticalScrollElasticity = .allowed
        best.contentView.postsBoundsChangedNotifications = true
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
        boundsObserver = NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification,
                                                                object: best.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
        if let boundsObserver { NotificationCenter.default.removeObserver(boundsObserver) }
    }
}

/// Once a trackpad gesture starts, AppKit scrolls a scroll view on another thread if its class says it can, and the rest
/// of the gesture, letting go included, never reaches the app. SwiftUI's list scroll views say they can; this has the
/// list's class say it can't, as a scroll view subclass that handles scroll events itself does. Every SwiftUI list then
/// scrolls on the main thread.
private enum ResponsiveScrolling {
    private static var done: Set<ObjectIdentifier> = []

    static func turnOff(for scrollView: NSScrollView) {
        // The class as declared, not one that key-value observing made for this object.
        guard let base = NSClassFromString(scrollView.className), base != NSScrollView.self,
              done.insert(ObjectIdentifier(base)).inserted, let meta = object_getClass(base) else { return }
        let getter = #selector(getter: NSView.isCompatibleWithResponsiveScrolling)
        guard let method = class_getClassMethod(base, getter) else { return }
        let no: @convention(block) (AnyObject) -> Bool = { _ in false }
        let implementation = imp_implementationWithBlock(no)
        // Replace the class's own answer, or give it one.
        if !class_addMethod(meta, getter, implementation, method_getTypeEncoding(method)) {
            method_setImplementation(method, implementation)
        }
    }
}
