extension FXDefinition {
    /// A web page over the picture, such as a chat or an HTML title, as OBS's Browser Source shows one.
    static let browserSource = FXDefinition(
        id: "browser-source", displayName: "Browser Source", category: .scene, parameters: [
            FXParameter(id: "page", kind: .page(default: ""), label: "Page"),
            // The browser window the page is laid out for. How large it shows is Size's.
            FXParameter(id: "pageSize", kind: .pageSize(default: SIMD2(1920, 1080)), label: "Page size"),
            FXParameter(id: "place", kind: .point(default: SIMD2(0.5, 0.5)), label: "Place",
                        box: FXPageBox(pageSize: "pageSize", size: "size")),
            // At 100% the page just fits in the picture.
            FXParameter(id: "size", kind: .slider(range: 0.05...2, default: 1), label: "Size", format: .percent),
            // The page's own background is cleared. The switches from here on act on the page itself,
            // which no pattern moves.
            FXParameter(id: "transparent", kind: .toggle(default: true), label: "Transparent", automatable: false),
            FXParameter(id: "scrollBars", kind: .toggle(default: false), label: "Scroll bars", automatable: false),
            FXParameter(id: "css", kind: .css(default: ""), label: "Custom CSS"),
            FXParameter(id: "sound", kind: .toggle(default: false), label: "Sound", automatable: false),
            // Only a page that keeps running opens before the effect first turns on (`FXPageModel`).
            FXParameter(id: "turningOn", kind: .dropdown(options: ["Keep running", "Reload page"], default: "Reload page"),
                        label: "Turning on", automatable: false)
        ], fragment: "fxBrowserSource", drawsAlone: true,
        webPage: { effect in
            guard let address = effect.pageText("page"), !address.isEmpty else { return nil }
            let size = effect.uniform("pageSize")
            return FXWebPage.Use(
                effect: effect.id,
                page: FXWebPage(address: address, width: Int(size.x), height: Int(size.y),
                                isTransparent: effect.uniform("transparent").x != 0,
                                showsScrollBars: effect.uniform("scrollBars").x != 0, css: effect.pageText("css") ?? "",
                                owner: effect.uniform("turningOn").x == 0 ? nil : effect.id),
                isOn: effect.enabled, hasSound: effect.uniform("sound").x != 0, sizeParameter: "size"
            )
        }
    )
}

private extension FXInstance {
    func uniform(_ id: String) -> SIMD4<Float> {
        definition.parameter(id)?.uniform(parameters[id]) ?? .zero
    }

    func pageText(_ id: String) -> String? {
        definition.parameter(id)?.pageText(parameters[id])
    }
}
