import AppKit

enum KeyboardEventHandling {
    case ignored
    case handled
    case captured

    var isHandled: Bool {
        switch self {
        case .ignored: return false
        case .handled, .captured: return true
        }
    }
}

final class KeyboardInputService {
    static let shared = KeyboardInputService()

    private struct Handler {
        let shouldCapture: (NSEvent) -> Bool
        let handle: (NSEvent) -> KeyboardEventHandling
    }

    private var localMonitor: Any?
    private var handlers: [String: Handler] = [:]

    private init() {}

    func start() {
        guard localMonitor == nil else { return }

        localMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp]) { [weak self] event in
            guard let self else { return event }

            let currentHandlers = Array(self.handlers.values)
            if let capturingHandler = currentHandlers.first(where: { $0.shouldCapture(event) }) {
                return capturingHandler.handle(event).isHandled ? nil : event
            }

            var handled = false
            for handler in currentHandlers {
                switch handler.handle(event) {
                case .ignored:
                    continue
                case .handled:
                    handled = true
                case .captured:
                    return nil
                }
            }
            return handled ? nil : event
        }
    }

    func addHandler(
        id: String,
        shouldCapture: @escaping (NSEvent) -> Bool,
        handler: @escaping (NSEvent) -> KeyboardEventHandling
    ) {
        handlers[id] = Handler(shouldCapture: shouldCapture, handle: handler)
    }

    func removeHandler(id: String) {
        handlers.removeValue(forKey: id)
        if handlers.isEmpty, let localMonitor {
            NSEvent.removeMonitor(localMonitor)
            self.localMonitor = nil
        }
    }
}
