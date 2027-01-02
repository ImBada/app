import Foundation

/// Reaches what the Dashboard's links name: effect controls and presets through `FXMappingEngine`,
/// the windows' own controls through `AppControls`.
@MainActor
struct DashboardReach {
    let engine: FXMappingEngine
    let app: AppControls

    private static let fxDisabled = "FX is disabled in Settings"

    /// Why the target does nothing now; nil when it is there.
    func absence(of target: DashboardTarget) -> String? {
        switch target {
        case .effect(let target):
            return engine.isDisabled ? Self.fxDisabled : engine.value(of: target) == nil ? "Not in the chain now" : nil
        case .app(let target): return app.absence(of: target)
        case .preset(let target):
            return engine.isDisabled ? Self.fxDisabled
                : engine.presets?.preset(id: target.id) == nil ? "The preset is gone"
                : engine.chain(for: target.scope) == nil ? "Not open now" : nil
        }
    }

    func isThere(_ target: DashboardTarget) -> Bool { absence(of: target) == nil }

    func value(of target: DashboardTarget) -> Float? {
        switch target {
        case .effect(let target): return engine.value(of: target)
        case .app(let target): return app.value(of: target)
        case .preset: return nil
        }
    }

    /// Once what waits for a beat is over.
    func valueAfterWait(of target: DashboardTarget) -> Float? {
        switch target {
        case .effect(let target): return engine.valueAfterWait(of: target)
        case .app(let target): return app.value(of: target, afterWait: true)
        case .preset: return nil
        }
    }

    /// As it shows now: what waits for a beat turns between its two states. A preset is on while it
    /// is the chain's.
    func shownValue(of target: DashboardTarget) -> Float? {
        switch target {
        case .effect(let target): return engine.shownValue(of: target)
        case .app(let target): return app.value(of: target)
        case .preset(let target):
            guard isThere(.preset(target)) else { return nil }
            let shown = engine.waitingPreset(in: target.scope).flatMap { $0.shows ? $0.preset : nil }
                ?? engine.currentPreset(for: target.scope)
            return shown?.id == target.id ? 1 : 0
        }
    }

    /// What the LED on a controller's button shows of it. What waits for a beat shows as it will be and
    /// does not turn: for a moment after an LED is lit, `MIDIService` takes a press of its button for
    /// the controller's echo.
    func ledValue(of target: DashboardTarget) -> Float? {
        switch target {
        case .effect(let target): return engine.valueAfterWait(of: target)
        case .app(let target): return app.ledValue(of: target)
        case .preset(let target):
            guard isThere(.preset(target)) else { return nil }
            let next = engine.waitingPreset(in: target.scope)?.preset ?? engine.currentPreset(for: target.scope)
            return next?.id == target.id ? 1 : 0
        }
    }

    /// On/Off waits for the beat while Quantize is on.
    func set(_ value: Float, of target: DashboardTarget, from button: UUID, at time: CFTimeInterval? = nil,
             fromFader: Bool = false) {
        switch target {
        case .effect(let target): engine.set(value, of: target)
        case .app(let target): app.set(value, of: target, from: button, at: time, fromFader: fromFader)
        case .preset: return
        }
    }

    /// Keeps the target at `value` until `endHold` from the same button.
    func hold(_ target: DashboardTarget, at value: Float, from button: UUID) {
        switch target {
        case .effect(let target): engine.hold(target, at: value, from: .dashboard(button))
        case .app(let target): app.hold(target, at: value, from: button)
        case .preset: return
        }
    }

    func endHold(_ target: DashboardTarget, from button: UUID) {
        switch target {
        case .effect(let target): engine.endHold(target, from: .dashboard(button))
        case .app(let target): app.endHold(target, from: button)
        case .preset: return
        }
    }

    /// Does what a target that only takes a press does. `release` ends one that is held.
    func press(_ target: DashboardTarget, from button: UUID, at time: CFTimeInterval? = nil) {
        switch target {
        case .effect: return
        case .app(let target): app.press(target, from: button, at: time)
        case .preset(let target): engine.pressPreset(target.id, into: target.scope)
        }
    }

    func release(_ target: DashboardTarget, from button: UUID) {
        if case .app(let target) = target { app.release(target, from: button) }
    }
}
