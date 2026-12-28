import AppKit

/// The Dashboard's windows (#334): one for each profile that is open.
@MainActor
final class DashboardWindows: ProfileWindows<Dashboards, DashboardWindowController> {
    init(dashboards: Dashboards) {
        super.init(profiles: dashboards)
        dashboards.showWindow = { [weak self] in self?.show($0) }
    }

    private func profile(_ id: Int) -> DashboardProfile? { profiles.store.profile(id) }

    override func makeController(_ id: Int) -> DashboardWindowController {
        DashboardWindowController(model: profiles.model(id), dashboards: profiles)
    }

    override func stateKey(_ id: Int) -> String { DashboardWindowController.stateKey(id) }
    override func badge(of id: Int) -> String? { profile(id)?.isOn == false ? "OFF" : nil }

    override func losses(of id: Int) -> String {
        let count = profile(id)?.controls.count ?? 0
        return count == 0 ? "It has no controls."
            : count == 1 ? "Its control and input mappings go with it." : "Its \(count) controls and their input mappings go with it."
    }

    /// Makes the profiles those of a layout, and closes the windows of the others. Its own windows
    /// come with `applyLayout`.
    func restore(_ saved: [LayoutState.Dashboard]) {
        closeAll(but: saved.map(\.id))
        profiles.restore(saved)
    }
}
