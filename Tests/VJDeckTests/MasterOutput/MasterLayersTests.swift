import Metal
import QuartzCore
import XCTest

final class MasterLayersTests: XCTestCase {

    /// UserDefaults keys the Master Output view model and the Layers window write.
    private static let persistedKeys = [
        "masterOutputLayerStack", "masterOutputDeckA", "masterOutputDeckB",
        "masterOutputCrossfade", "masterOutputBlendMode", "masterOutputFadeBeats",
        LayersWindowController.stateKey, LayersWindowController.lastFrameKey,
    ]

    /// Snapshots `keys` and returns a closure that puts them back (removing keys that were absent).
    private func preserveDefaults(_ keys: [String] = MasterLayersTests.persistedKeys) -> () -> Void {
        let defaults = UserDefaults.standard
        let saved = keys.map { ($0, defaults.object(forKey: $0)) }
        return {
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
    }

    // MARK: - Model Tests

    func testDefaultStackIsDisabledWithABLayerAtTop() {
        let stack = MasterLayerStack()
        XCTAssertFalse(stack.isEnabled)
        XCTAssertEqual(stack.nodes.count, 1)
        XCTAssertTrue(stack.nodes[0].isABMixer)
        XCTAssertEqual(stack.nodes[0].displayName, "A-B Mix")
    }

    func testRegularLayersAppendBelowExistingInCreationOrder() {
        var stack = MasterLayerStack()
        let first = stack.addRegularLayer(name: "First", source: .deck(3))
        let second = stack.addRegularLayer(name: "Second", source: .deck(4))

        XCTAssertEqual(stack.nodes.count, 3)
        XCTAssertTrue(stack.nodes[0].isABMixer)
        XCTAssertEqual(stack.nodes[1].id, first)
        XCTAssertEqual(stack.nodes[2].id, second)
    }

    func testABLayerCanBeMovedFreelyIncludingIntoNestedGroups() {
        var stack = MasterLayerStack()
        let abID = stack.nodes[0].id
        let layer1 = stack.addRegularLayer(name: "BG", source: .deck(3))
        let outerGroup = stack.addGroupLayer(name: "Outer")
        let innerGroup = stack.addGroupLayer(name: "Inner", intoGroup: outerGroup)

        // Move AB layer below regular layer
        XCTAssertTrue(stack.move(id: abID, destination: .after(layer1)))
        XCTAssertEqual(stack.nodes[0].id, layer1)
        XCTAssertEqual(stack.nodes[1].id, abID)

        // Move AB layer into nested inner group
        XCTAssertTrue(stack.move(id: abID, destination: .intoGroup(innerGroup, at: nil)))
        let rows = stack.flattenedRows()
        let abRow = rows.first { $0.id == abID }
        XCTAssertEqual(abRow?.depth, 2)
        XCTAssertEqual(abRow?.parentID, innerGroup)

        // Move AB layer back to top
        XCTAssertTrue(stack.move(id: abID, destination: .topLevel(at: 0)))
        XCTAssertEqual(stack.nodes[0].id, abID)
    }

    func testABLayerCannotBeDeletedEvenWhenParentGroupDeletedWithChildren() {
        var stack = MasterLayerStack()
        let abID = stack.nodes[0].id
        let group = stack.addGroupLayer(name: "Bundle")
        let child = stack.addRegularLayer(name: "Overlay", source: .deck(3), intoGroup: group)
        XCTAssertTrue(stack.move(id: abID, destination: .intoGroup(group, at: 0)))

        // Direct delete refused
        XCTAssertFalse(stack.remove(id: abID))
        XCTAssertNotNil(stack.node(for: abID))

        // Delete group + children removes regular child but preserves AB layer
        XCTAssertTrue(stack.remove(id: group, deleteChildren: true))
        XCTAssertNil(stack.node(for: group))
        XCTAssertNil(stack.node(for: child))
        XCTAssertNotNil(stack.node(for: abID))
        XCTAssertEqual(stack.nodes.map(\.id), [abID])
    }

    func testDeletingGroupWithoutChildrenPromotesChildrenInPlace() {
        var stack = MasterLayerStack()
        let abID = stack.nodes[0].id
        let group = stack.addGroupLayer(name: "Folder")
        let c1 = stack.addRegularLayer(name: "C1", source: .deck(3), intoGroup: group)
        let c2 = stack.addRegularLayer(name: "C2", source: .deck(4), intoGroup: group)

        XCTAssertTrue(stack.remove(id: group, deleteChildren: false))
        XCTAssertEqual(stack.nodes.map(\.id), [abID, c1, c2])
    }

    func testGroupCannotBeMovedIntoItselfOrDescendant() {
        var stack = MasterLayerStack()
        let parent = stack.addGroupLayer(name: "Parent")
        let child = stack.addGroupLayer(name: "Child", intoGroup: parent)

        XCTAssertFalse(stack.move(id: parent, destination: .intoGroup(parent, at: nil)))
        XCTAssertFalse(stack.move(id: parent, destination: .intoGroup(child, at: nil)))
        XCTAssertFalse(stack.move(id: parent, destination: .before(child)))
    }

    func testGroupCollapseAndEffectiveVisibilityPropagation() {
        var stack = MasterLayerStack()
        let group = stack.addGroupLayer(name: "Group")
        let child = stack.addRegularLayer(name: "Child", source: .deck(3), intoGroup: group)

        XCTAssertEqual(stack.flattenedRows().count, 3)
        XCTAssertEqual(stack.activeRegularDeckNumbers(), [3])

        // Disable parent group: child becomes effectively disabled and culled from active decks
        _ = stack.update(id: group) { $0.enabled = false }
        let childRow = stack.flattenedRows().first { $0.id == child }
        XCTAssertEqual(childRow?.effectivelyEnabled, false)
        XCTAssertTrue(stack.activeRegularDeckNumbers().isEmpty)

        // Collapse group: child disappears from flattened rows
        _ = stack.toggleGroupExpanded(id: group)
        XCTAssertEqual(stack.flattenedRows().count, 2)
    }

    func testCodableRoundTripAndABSelfHealing() throws {
        var stack = MasterLayerStack(isEnabled: true)
        let group = stack.addGroupLayer(name: "FX Stack")
        _ = stack.addRegularLayer(name: "Logo", source: .deck(3), intoGroup: group)

        let data = try JSONEncoder().encode(stack)
        let decoded = try JSONDecoder().decode(MasterLayerStack.self, from: data)
        XCTAssertEqual(decoded, stack)

        // Corrupt JSON with empty nodes array still self-heals with AB layer at top
        let emptyJSON = Data(#"{"isEnabled":true,"nodes":[]}"#.utf8)
        let healed = try JSONDecoder().decode(MasterLayerStack.self, from: emptyJSON)
        XCTAssertTrue(healed.isEnabled)
        XCTAssertEqual(healed.nodes.count, 1)
        XCTAssertTrue(healed.nodes[0].isABMixer)
    }

    func testCodableForwardCompatibleFallbackForUnknownEnumValues() throws {
        // Simulates a preset saved by a newer app version containing unknown blendMode/alphaMode raw values
        let futureJSON = Data("""
        {
          "schemaVersion": 99,
          "isEnabled": true,
          "nodes": [
            {
              "abMixer": {
                "_0": {
                  "id": "11111111-1111-1111-1111-111111111111",
                  "enabled": true,
                  "opacity": 0.75,
                  "blendMode": 99,
                  "alphaMode": 99
                }
              }
            },
            {
              "regular": {
                "_0": {
                  "id": "22222222-2222-2222-2222-222222222222",
                  "name": "Deck 3",
                  "source": { "deck": { "_0": 3 } },
                  "enabled": true,
                  "opacity": 0.5,
                  "blendMode": 42,
                  "alphaMode": 77
                }
              }
            }
          ]
        }
        """.utf8)

        let decoded = try JSONDecoder().decode(MasterLayerStack.self, from: futureJSON)
        XCTAssertTrue(decoded.isEnabled)
        XCTAssertEqual(decoded.nodes.count, 2)
        XCTAssertEqual(decoded.nodes[0].blendMode, .normal)
        XCTAssertEqual(decoded.nodes[0].alphaMode, .transparent)
        XCTAssertEqual(decoded.nodes[0].opacity, 0.75, accuracy: 0.001)
        XCTAssertEqual(decoded.nodes[1].blendMode, .normal)
        XCTAssertEqual(decoded.nodes[1].alphaMode, .transparent)
        XCTAssertEqual(decoded.nodes[1].opacity, 0.5, accuracy: 0.001)
    }

    func testDropResolverProposals() {
        var stack = MasterLayerStack()
        let abID = stack.nodes[0].id
        let d3ID = stack.addRegularLayer(name: "Deck 3", source: .deck(3))
        let groupID = stack.addGroupLayer(name: "Group 1")
        let childID = stack.addRegularLayer(name: "Deck 4", source: .deck(4), intoGroup: groupID)
        let rows = stack.flattenedRows()
        // Rows: 0=AB, 1=Deck 3, 2=Group 1, 3=Deck 4

        // Non-group top/bottom halves
        let beforeD3 = MasterLayerDropResolver.resolve(
            sourceID: abID, in: stack, rows: rows, rowIndex: 1, relativeY: 0.2, isBelowLastRow: false
        )
        XCTAssertEqual(beforeD3, MasterLayerDropProposal(
            destination: .before(d3ID), highlightedRowID: d3ID, highlight: .before, atBottom: false
        ))

        let afterD3 = MasterLayerDropResolver.resolve(
            sourceID: abID, in: stack, rows: rows, rowIndex: 1, relativeY: 0.8, isBelowLastRow: false
        )
        XCTAssertEqual(afterD3, MasterLayerDropProposal(
            destination: .after(d3ID), highlightedRowID: d3ID, highlight: .after, atBottom: false
        ))

        // Group top 25% -> before, middle 50% -> intoGroup, bottom 25% -> first child (expanded, non-empty)
        let beforeGroup = MasterLayerDropResolver.resolve(
            sourceID: d3ID, in: stack, rows: rows, rowIndex: 2, relativeY: 0.1, isBelowLastRow: false
        )
        XCTAssertEqual(beforeGroup?.highlight, .before)
        XCTAssertEqual(beforeGroup?.destination, .before(groupID))

        let intoGroup = MasterLayerDropResolver.resolve(
            sourceID: d3ID, in: stack, rows: rows, rowIndex: 2, relativeY: 0.5, isBelowLastRow: false
        )
        XCTAssertEqual(intoGroup?.highlight, .intoGroup)
        XCTAssertEqual(intoGroup?.destination, .intoGroup(groupID, at: nil))

        let afterGroup = MasterLayerDropResolver.resolve(
            sourceID: d3ID, in: stack, rows: rows, rowIndex: 2, relativeY: 0.9, isBelowLastRow: false
        )
        XCTAssertEqual(afterGroup?.highlight, .firstChild)
        XCTAssertEqual(afterGroup?.destination, .intoGroup(groupID, at: 0))

        // Below last row -> top-level append
        let bottom = MasterLayerDropResolver.resolve(
            sourceID: childID, in: stack, rows: rows, rowIndex: nil, relativeY: 0, isBelowLastRow: true
        )
        XCTAssertEqual(bottom, MasterLayerDropProposal(
            destination: .topLevel(at: stack.nodes.count), highlightedRowID: nil, highlight: .none, atBottom: true
        ))

        // Rejects self and descendant drops
        XCTAssertNil(MasterLayerDropResolver.resolve(
            sourceID: groupID, in: stack, rows: rows, rowIndex: 2, relativeY: 0.5, isBelowLastRow: false
        ))
        XCTAssertNil(MasterLayerDropResolver.resolve(
            sourceID: groupID, in: stack, rows: rows, rowIndex: 3, relativeY: 0.5, isBelowLastRow: false
        ))
    }

    // MARK: - ViewModel Tests

    @MainActor
    func testViewModelAutoSyncsOpenDecksExcludesABAndRemembersSettingsOnSwap() {
        let defaults = UserDefaults.standard
        let savedStack = defaults.object(forKey: "masterOutputLayerStack")
        let savedA = defaults.object(forKey: "masterOutputDeckA")
        let savedB = defaults.object(forKey: "masterOutputDeckB")
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer {
            PlaylistViewModel.shared.activeDecks = previousDecks
            for (key, value) in [
                ("masterOutputLayerStack", savedStack),
                ("masterOutputDeckA", savedA),
                ("masterOutputDeckB", savedB),
            ] {
                if let value { defaults.set(value, forKey: key) }
                else { defaults.removeObject(forKey: key) }
            }
        }
        defaults.removeObject(forKey: "masterOutputLayerStack")
        defaults.set(1, forKey: "masterOutputDeckA")
        defaults.set(2, forKey: "masterOutputDeckB")
        PlaylistViewModel.shared.activeDecks = [:]

        let deck1 = PlayerViewModel()
        let deck2 = PlayerViewModel()
        let deck3 = PlayerViewModel()
        let deck4 = PlayerViewModel()
        defer {
            deck1.cleanup()
            deck2.cleanup()
            deck3.cleanup()
            deck4.cleanup()
        }

        let vm = MasterOutputViewModel()
        vm.activate()

        // Open Decks 1, 2, 3 -> Deck 1 & 2 are A/B, so Deck 3 appears automatically below A-B Mix
        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2, 3: deck3]
        XCTAssertEqual(vm.layerStack.nodes.count, 2)
        XCTAssertTrue(vm.layerStack.nodes[0].isABMixer)
        if case .regular(let d3) = vm.layerStack.nodes[1] {
            XCTAssertEqual(d3.source.deckNumber, 3)
            XCTAssertEqual(d3.name, "Deck 3")
        } else {
            XCTFail("Expected Deck 3 regular layer")
        }

        // Open Deck 4 -> appends at bottom in creation order
        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2, 3: deck3, 4: deck4]
        XCTAssertEqual(vm.layerStack.nodes.count, 3)
        if case .regular(let d4) = vm.layerStack.nodes[2] {
            XCTAssertEqual(d4.source.deckNumber, 4)
        } else {
            XCTFail("Expected Deck 4 at bottom")
        }

        // Customize Deck 3 opacity & blend, put it in a group, enable Layers mode
        let d3ID = vm.layerStack.nodes[1].id
        vm.setLayerOpacity(id: d3ID, opacity: 0.6)
        vm.setLayerBlendMode(id: d3ID, blendMode: .add)
        let groupID = vm.addGroupLayer()
        XCTAssertTrue(vm.moveLayer(id: d3ID, to: .intoGroup(groupID, at: nil)))
        vm.setLayersModeEnabled(true)
        XCTAssertTrue(vm.renderSnapshot().layerPlayers[3] === deck3)
        XCTAssertTrue(vm.renderSnapshot().layerPlayers[4] === deck4)

        // Swap A from Deck 1 -> Deck 3: Deck 3 leaves regular list (into A-B), Deck 1 enters regular list
        vm.setDeckA(3)
        XCTAssertFalse(vm.layerStack.allAssignedRegularDeckNumbers().contains(3))
        XCTAssertTrue(vm.layerStack.allAssignedRegularDeckNumbers().contains(1))
        XCTAssertNil(vm.renderSnapshot().layerPlayers[3])
        XCTAssertTrue(vm.renderSnapshot().layerPlayers[1] === deck1)

        // Swap A back to Deck 1 -> Deck 3 returns into its group with remembered opacity & blend!
        vm.setDeckA(1)
        XCTAssertTrue(vm.layerStack.allAssignedRegularDeckNumbers().contains(3))
        XCTAssertFalse(vm.layerStack.allAssignedRegularDeckNumbers().contains(1))
        let restoredD3Row = vm.layerStack.flattenedRows().first {
            if case .regular(let l) = $0.node { return l.source.deckNumber == 3 }
            return false
        }
        XCTAssertEqual(restoredD3Row?.parentID, groupID)
        XCTAssertEqual(restoredD3Row?.node.opacity ?? 0, 0.6, accuracy: 0.001)
        XCTAssertEqual(restoredD3Row?.node.blendMode, .add)

        // Closing Deck 4 removes it from the layer list completely
        PlaylistViewModel.shared.activeDecks = [1: deck1, 2: deck2, 3: deck3]
        XCTAssertFalse(vm.layerStack.allAssignedRegularDeckNumbers().contains(4))
        XCTAssertNil(vm.renderSnapshot().layerPlayers[4])

        // Removing the group ungroups Deck 3 without removing it
        XCTAssertTrue(vm.removeGroupLayer(id: groupID))
        XCTAssertTrue(vm.layerStack.allAssignedRegularDeckNumbers().contains(3))

        // Turning A-B Mix STATE OFF releases Deck 1 & Deck 2 into individual regular layers
        let abID = vm.layerStack.nodes.first(where: \.isABMixer)!.id
        vm.setLayerEnabled(id: abID, enabled: false)
        XCTAssertEqual(vm.layerStack.allAssignedRegularDeckNumbers(), [1, 2, 3])
        XCTAssertTrue(vm.renderSnapshot().layerPlayers[1] === deck1)
        XCTAssertTrue(vm.renderSnapshot().layerPlayers[2] === deck2)

        // Turning A-B Mix STATE back ON folds Deck 1 & Deck 2 back into A-B Mix
        vm.setLayerEnabled(id: abID, enabled: true)
        XCTAssertEqual(vm.layerStack.allAssignedRegularDeckNumbers(), [3])
        XCTAssertNil(vm.renderSnapshot().layerPlayers[1])
        XCTAssertNil(vm.renderSnapshot().layerPlayers[2])

        vm.deactivate()
    }

    // MARK: - Metal Compositing Tests

    private func renderer() throws -> MasterMixerRenderer {
        guard MTLCreateSystemDefaultDevice() != nil else {
            throw XCTSkip("No Metal device")
        }
        // With a device present, a nil renderer means a pipeline or shader library failure: fail, don't skip.
        return try XCTUnwrap(MasterMixerRenderer(), "MasterMixerRenderer failed to build its pipelines")
    }

    /// Encodes a copy of `texture`'s top-left pixel into a shared staging texture on `commandBuffer`.
    /// Rendered textures may be private; reading them directly crashes on CI's paravirtual GPU.
    private func encodeReadback(of texture: MTLTexture, on commandBuffer: MTLCommandBuffer, device: MTLDevice) throws -> MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: texture.pixelFormat, width: 1, height: 1, mipmapped: false
        )
        descriptor.storageMode = .shared
        let staging = try XCTUnwrap(device.makeTexture(descriptor: descriptor))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: 1, height: 1, depth: 1),
                  to: staging, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        return staging
    }

    private func solidTexture(_ bgra: [UInt8], on device: MTLDevice) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: 4, height: 4, mipmapped: false
        )
        desc.usage = [.shaderRead]
        let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        let bytes = Array(repeating: bgra, count: 16).flatMap { $0 }
        tex.replace(region: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0, withBytes: bytes, bytesPerRow: 16)
        return tex
    }

    private func renderPixel(
        _ renderer: MasterMixerRenderer,
        session: UInt64,
        a: MTLTexture?,
        b: MTLTexture?,
        crossfade: Float = 0,
        masterOpacity: Float = 1,
        layerStack: MasterLayerStack,
        layerTextures: [Int: MTLTexture]
    ) throws -> [UInt8] {
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: 4, height: 4)
        guard let drawable = layer.nextDrawable() else {
            throw XCTSkip("Offscreen CAMetalLayer drawable unavailable")
        }

        let frameA = a.map { MediaFrameSnapshot(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: $0) }
        let frameB = b.map { MediaFrameSnapshot(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: $0) }
        var layerFrames: [Int: MediaFrameSnapshot] = [:]
        for (deck, tex) in layerTextures {
            layerFrames[deck] = MediaFrameSnapshot(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: tex)
        }

        let rendered = try XCTUnwrap(renderer.renderBlended(
            renderSessionID: session,
            frameA: frameA,
            frameB: frameB,
            targetTimestamp: 0,
            crossfade: crossfade,
            blendMode: MasterBlendMode.crossfade.rawValue,
            opacity: masterOpacity,
            toDrawable: drawable,
            viewSize: CGSize(width: 4, height: 4),
            layerStack: layerStack,
            layerFrames: layerFrames
        ))
        let staging = try encodeReadback(of: rendered.1, on: rendered.0, device: renderer.device)
        rendered.0.commit()
        rendered.0.waitUntilCompleted()
        XCTAssertEqual(rendered.0.status, .completed)

        var pixel = [UInt8](repeating: 0, count: 4)
        staging.getBytes(&pixel, bytesPerRow: 4, from: MTLRegionMake2D(0, 0, 1, 1), mipmapLevel: 0)
        return pixel
    }

    func testMetalLayersModeOffBypassesStackAndOnRespectsLayerOrder() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        // BGRA format: red = [0, 0, 255, 255], green = [0, 255, 0, 255], blue = [255, 0, 0, 255]
        let red = try solidTexture([0, 0, 255, 255], on: renderer.device)
        let green = try solidTexture([0, 255, 0, 255], on: renderer.device)
        let blue = try solidTexture([255, 0, 0, 255], on: renderer.device)

        var stack = MasterLayerStack(isEnabled: false)
        let abID = stack.nodes[0].id
        let topRegular = stack.addRegularLayer(name: "Green Layer", source: .deck(3))
        // Put green regular layer ABOVE A-B Mix
        XCTAssertTrue(stack.move(id: topRegular, destination: .before(abID)))

        // Mode OFF: bypasses stack, shows A-B (red)
        let offPixel = try renderPixel(renderer, session: session, a: red, b: blue, crossfade: 0,
                                       layerStack: stack, layerTextures: [3: green])
        XCTAssertGreaterThan(offPixel[2], 245) // Red
        XCTAssertLessThan(offPixel[1], 10)     // Not green

        // Mode ON: Green layer is on top of A-B Mix -> Green wins
        stack.isEnabled = true
        let onGreenTop = try renderPixel(renderer, session: session, a: red, b: blue, crossfade: 0,
                                         layerStack: stack, layerTextures: [3: green])
        XCTAssertGreaterThan(onGreenTop[1], 245) // Green
        XCTAssertLessThan(onGreenTop[2], 10)     // Not red

        // Reorder: Move AB layer back above Green -> Red (A-B) wins
        XCTAssertTrue(stack.move(id: abID, destination: .before(topRegular)))
        let onABTop = try renderPixel(renderer, session: session, a: red, b: blue, crossfade: 0,
                                      layerStack: stack, layerTextures: [3: green])
        XCTAssertGreaterThan(onABTop[2], 245) // Red
        XCTAssertLessThan(onABTop[1], 10)     // Not green
    }

    /// The modes shared with the effects, over the layer below.
    func testSharedLayerBlendModesMatchTheirFormulas() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        let topID = stack.addRegularLayer(name: "Top", source: .deck(4))
        let baseID = stack.addRegularLayer(name: "Base", source: .deck(3))
        XCTAssertTrue(stack.move(id: topID, destination: .before(baseID)))
        func check(_ base: [UInt8], _ top: [UInt8], _ expected: [UInt8], _ message: String) throws {
            let pixel = try renderPixel(renderer, session: session, a: nil, b: nil, layerStack: stack, layerTextures: [
                3: solidTexture(base, on: renderer.device), 4: solidTexture(top, on: renderer.device)
            ])
            assertPixel(pixel, expected, message)
        }
        XCTAssertEqual(SharedBlendExpectation.all.map(\.mode), MasterLayerBlendMode.allCases.filter { $0.rawValue >= 4 })
        for expected in SharedBlendExpectation.all {
            _ = stack.update(id: topID) { $0.blendMode = expected.mode }
            for (base, top, result) in expected.cases {
                try check(base, top, result, "\(expected.mode) \(top) over \(base)")
            }
        }
        // Opacity fades the blended color in.
        _ = stack.update(id: topID) { $0.blendMode = .difference; $0.opacity = 0.5 }
        try check([32, 96, 192, 255], [192, 96, 224, 255], [96, 48, 112, 255], "half opacity")
        // With nothing below, the layer shows as it is.
        _ = stack.update(id: topID) { $0.opacity = 1 }
        _ = stack.update(id: baseID) { $0.enabled = false }
        try check([32, 96, 192, 255], [192, 96, 224, 255], [192, 96, 224, 255], "nothing below")
    }

    func testMetalLayerBlendModesOpacityAndNestedGroups() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let red = try solidTexture([0, 0, 255, 255], on: renderer.device)
        let blue = try solidTexture([255, 0, 0, 255], on: renderer.device)
        let green = try solidTexture([0, 255, 0, 255], on: renderer.device)

        // Stack: AB (Red, Add) over Deck 3 (Blue, Normal) -> Magenta [255, 0, 255]
        var stack = MasterLayerStack(isEnabled: true)
        let abID = stack.nodes[0].id
        _ = stack.update(id: abID) { $0.blendMode = .add }
        let bgID = stack.addRegularLayer(name: "Blue BG", source: .deck(3))

        let magenta = try renderPixel(renderer, session: session, a: red, b: nil, crossfade: 0,
                                      layerStack: stack, layerTextures: [3: blue])
        XCTAssertGreaterThan(magenta[0], 245) // Blue
        XCTAssertLessThan(magenta[1], 10)     // No green
        XCTAssertGreaterThan(magenta[2], 245) // Red

        // Isolated Group at 50% opacity containing Green layer over Blue BG -> (0, 128, 128) in BGRA = [128, 128, 0]
        _ = stack.update(id: abID) { $0.enabled = false }
        let groupID = stack.addGroupLayer(name: "Group")
        _ = stack.update(id: groupID) { $0.opacity = 0.5 }
        _ = stack.addRegularLayer(name: "Green Child", source: .deck(4), intoGroup: groupID)
        XCTAssertTrue(stack.move(id: groupID, destination: .before(bgID)))

        let blendedGroup = try renderPixel(renderer, session: session, a: red, b: nil, crossfade: 0,
                                           layerStack: stack, layerTextures: [3: blue, 4: green])
        XCTAssertEqual(Int(blendedGroup[0]), 128, accuracy: 4) // 50% blue
        XCTAssertEqual(Int(blendedGroup[1]), 128, accuracy: 4) // 50% green
        XCTAssertLessThan(blendedGroup[2], 10)

        // Disable group -> Blue BG shows at full 100%
        _ = stack.update(id: groupID) { $0.enabled = false }
        let groupOff = try renderPixel(renderer, session: session, a: red, b: nil, crossfade: 0,
                                       layerStack: stack, layerTextures: [3: blue, 4: green])
        XCTAssertGreaterThan(groupOff[0], 245)
        XCTAssertLessThan(groupOff[1], 10)

        // Master opacity 0.5 halves final blue output -> ~128
        let masterDimmed = try renderPixel(renderer, session: session, a: red, b: nil, crossfade: 0,
                                           masterOpacity: 0.5, layerStack: stack, layerTextures: [3: blue, 4: green])
        XCTAssertEqual(Int(masterDimmed[0]), 128, accuracy: 4)
        XCTAssertEqual(masterDimmed[3], 255)
    }

    func testMetalLayerAlphaModeTransparentVsBlack() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        // Transparent foreground texture (BGRA = [0, 0, 0, 0]) over opaque blue background [255, 0, 0, 255]
        let clearFG = try solidTexture([0, 0, 0, 0], on: renderer.device)
        let blueBG = try solidTexture([255, 0, 0, 255], on: renderer.device)

        var stack = MasterLayerStack(isEnabled: true)
        let abID = stack.nodes[0].id
        _ = stack.update(id: abID) { $0.enabled = false }
        let fgID = stack.addRegularLayer(name: "Keyed FG", source: .deck(3))
        _ = stack.addRegularLayer(name: "Blue BG", source: .deck(4))

        // Alpha = Transparent (default): transparent FG reveals blue BG underneath
        let transparentResult = try renderPixel(renderer, session: session, a: nil, b: nil,
                                                layerStack: stack, layerTextures: [3: clearFG, 4: blueBG])
        XCTAssertGreaterThan(transparentResult[0], 245) // Blue shines through

        // Alpha = Black: transparent FG turns into opaque black, occluding blue BG
        _ = stack.update(id: fgID) { $0.alphaMode = .black }
        let blackResult = try renderPixel(renderer, session: session, a: nil, b: nil,
                                          layerStack: stack, layerTextures: [3: clearFG, 4: blueBG])
        XCTAssertLessThan(blackResult[0], 10)
        XCTAssertLessThan(blackResult[1], 10)
        XCTAssertLessThan(blackResult[2], 10)
        XCTAssertEqual(blackResult[3], 255)
    }

    // MARK: - Window View Tests

    @MainActor
    func testLayersWindowViewReconcilesTreeChanges() {
        let restoreDefaults = preserveDefaults()
        defer { restoreDefaults() }
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer { PlaylistViewModel.shared.activeDecks = previousDecks }
        let d1 = PlayerViewModel()
        let d2 = PlayerViewModel()
        let d3 = PlayerViewModel()
        defer { d1.cleanup(); d2.cleanup(); d3.cleanup() }
        PlaylistViewModel.shared.activeDecks = [1: d1, 2: d2, 3: d3]

        let vm = MasterOutputViewModel()
        vm.setDeckA(1)
        vm.setDeckB(2)
        vm.replaceLayerStack(MasterLayerStack(isEnabled: false))
        let view = LayersWindowView(viewModel: vm)
        view.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.rows.count, 2) // A-B Mix + Deck 3

        let group = vm.addGroupLayer()
        let d3ID = vm.layerStack.nodes.first {
            if case .regular(let l) = $0 { return l.source.deckNumber == 3 }
            return false
        }!.id
        XCTAssertTrue(vm.moveLayer(id: d3ID, to: .intoGroup(group, at: nil)))
        view.reconcile()
        XCTAssertEqual(view.rows.count, 3) // A-B Mix, Group, Deck 3

        vm.toggleGroupExpanded(id: group)
        view.reconcile()
        XCTAssertEqual(view.rows.count, 2) // A-B Mix, collapsed Group
    }

    @MainActor
    func testNewDeckItemsOpenTheirKindAndStopAtItsLimit() {
        let restoreDefaults = preserveDefaults()
        defer { restoreDefaults() }
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer { PlaylistViewModel.shared.activeDecks = previousDecks }
        let deck = PlayerViewModel()
        defer { deck.cleanup() }
        PlaylistViewModel.shared.activeDecks = [1: deck]

        var opened: [String] = []
        let vm = MasterOutputViewModel()
        func items(maxDecks: Int) -> [NSMenuItem] {
            let view = LayersWindowView(viewModel: vm, maxDecks: maxDecks,
                                        onNewDeck: { opened.append("deck") }, onNewMiniDeck: { opened.append("mini") })
            let items = view.newDeckItems()
            for item in items where item.isEnabled {
                _ = item.target?.perform(item.action)
            }
            return items
        }

        XCTAssertEqual(items(maxDecks: 2).map(\.title), ["New Deck", "New Mini Deck"])
        XCTAssertEqual(opened, ["deck", "mini"])

        opened = []
        XCTAssertEqual(items(maxDecks: 1).map(\.isEnabled), [false, true])
        XCTAssertEqual(opened, ["mini"])

        var reserved: [Int] = []
        defer { reserved.forEach(MiniDeckRegistry.shared.releaseNumber) }
        while let number = MiniDeckRegistry.shared.reserveNumber() { reserved.append(number) }
        opened = []
        XCTAssertEqual(items(maxDecks: 2).map(\.isEnabled), [true, false])
        XCTAssertEqual(opened, ["deck"])
    }

    @MainActor
    func testLayerRowNameHasFullUnclippedWidth() {
        let rowView = MasterLayerRowView(frame: NSRect(x: 0, y: 0, width: LayersWindowController.minimumContentSize.width, height: MasterLayerRowView.rowHeight))
        let abRow = MasterLayerRow(
            node: .abMixer(MasterABLayer()),
            depth: 0,
            parentID: nil,
            effectivelyEnabled: true,
            childCount: 0
        )
        rowView.apply(MasterLayerRowDisplayState(
            row: abRow,
            isStriped: false,
            isEditing: false,
            dropHighlight: .none,
            abRouteSummary: "D1↔D2",
            deckSubtitle: ""
        ))
        rowView.layoutSubtreeIfNeeded()

        let labels = rowView.subviews.compactMap { $0 as? NSTextField }
        let nameField = labels.first { $0.stringValue == "D1↔D2" }
        XCTAssertNotNil(nameField)
        if let nameField, let cell = nameField.cell {
            let needed = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: 10_000, height: 30)).width
            XCTAssertGreaterThanOrEqual(nameField.frame.width, needed)
        }
    }

    // MARK: - Track 3 Regression Tests

    /// AppKit closes every window after `applicationWillTerminate` saved them. That close must not
    /// clear the saved open state, or Layers never reopens at launch.
    @MainActor
    func testLayersWindowClosedByQuitKeepsItsSavedOpenState() throws {
        let restoreDefaults = preserveDefaults()
        defer { restoreDefaults() }
        defer { AppTermination.hasBegun = false }
        let controller = LayersWindowController(viewModel: MasterOutputViewModel())
        controller.showWindow()
        let window = try XCTUnwrap(controller.layersView?.window)
        defer { window.delegate = nil; window.close() }

        controller.saveState()
        AppTermination.begin()
        window.close()
        XCTAssertNotNil(UserDefaults.standard.object(forKey: LayersWindowController.stateKey))

        AppTermination.hasBegun = false
        controller.showWindow()
        window.close()
        XCTAssertNil(UserDefaults.standard.object(forKey: LayersWindowController.stateKey),
                     "Closed by the user, it does not reopen")
    }

    /// Launch restore opens the window at its saved frame, and only when that frame is on a screen;
    /// a frame saved on a display that is gone falls back to the window's usual place.
    @MainActor
    func testLayersWindowRestoresAtSavedFrameOnlyWhenOnScreen() throws {
        let restoreDefaults = preserveDefaults()
        defer { restoreDefaults() }
        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "No screen to place the window on")
        let lastFrame = NSRect(
            x: screen.visibleFrame.minX + 60, y: screen.visibleFrame.minY + 60, width: 400, height: 340
        )
        SavedWindowFrame.store(lastFrame, forKey: LayersWindowController.lastFrameKey)

        UserDefaults.standard.removeObject(forKey: LayersWindowController.stateKey)
        let closed = LayersWindowController(viewModel: MasterOutputViewModel())
        closed.restoreIfNeeded()
        XCTAssertFalse(closed.isWindowOpen, "Closed at the last quit, it stays closed")

        let savedFrame = NSRect(
            x: screen.visibleFrame.minX + 30, y: screen.visibleFrame.minY + 30, width: 430, height: 370
        )
        SavedWindowFrame.store(savedFrame, forKey: LayersWindowController.stateKey)
        let restored = LayersWindowController(viewModel: MasterOutputViewModel())
        restored.restoreIfNeeded()
        let window = try XCTUnwrap(restored.layersView?.window)
        defer { window.delegate = nil; window.close() }
        XCTAssertEqual(window.frame, savedFrame)

        let offScreen = NSRect(x: -100_000, y: -100_000, width: 430, height: 370)
        SavedWindowFrame.store(offScreen, forKey: LayersWindowController.stateKey)
        let elsewhere = LayersWindowController(viewModel: MasterOutputViewModel())
        elsewhere.restoreIfNeeded()
        let fallbackWindow = try XCTUnwrap(elsewhere.layersView?.window)
        defer { fallbackWindow.delegate = nil; fallbackWindow.close() }
        XCTAssertEqual(fallbackWindow.frame, lastFrame)
    }

    /// M6: a closed Layers window stops following the view model, keeps the normal window level,
    /// and on reopen resumes, catches up to the latest stack, and returns to its last frame.
    @MainActor
    func testLayersWindowCloseSuspendsUpdatesAndReopenResumesAtSavedFrame() throws {
        let restoreDefaults = preserveDefaults()
        defer { restoreDefaults() }
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defer { PlaylistViewModel.shared.activeDecks = previousDecks }
        PlaylistViewModel.shared.activeDecks = [:]

        let vm = MasterOutputViewModel()
        vm.replaceLayerStack(MasterLayerStack(isEnabled: true))
        let controller = LayersWindowController(viewModel: vm)
        controller.showWindow()
        let view = try XCTUnwrap(controller.layersView)
        let window = try XCTUnwrap(view.window)
        defer { window.delegate = nil; window.close() }
        XCTAssertEqual(window.level, .normal)
        XCTAssertTrue(view.isReceivingUpdates)
        XCTAssertEqual(view.rows.count, 1)

        // While open, view-model changes reach the table.
        _ = vm.addGroupLayer()
        spinMainRunLoop(until: { view.rows.count == 2 })
        XCTAssertEqual(view.rows.count, 2)

        let screen = try XCTUnwrap(NSScreen.main ?? NSScreen.screens.first, "No screen to place the window on")
        let savedFrame = NSRect(
            x: screen.visibleFrame.minX + 40, y: screen.visibleFrame.minY + 40, width: 420, height: 360
        )
        window.setFrame(savedFrame, display: false)

        window.close()
        XCTAssertFalse(controller.isWindowOpen)
        XCTAssertFalse(view.isReceivingUpdates)
        XCTAssertEqual(controller.lastClosedFrame, savedFrame)

        // Closed: changes neither reconcile nor reload the table.
        let reconcilesWhileClosed = view.reconcileCount
        _ = vm.addGroupLayer()
        _ = vm.addGroupLayer()
        RunLoop.main.run(until: Date().addingTimeInterval(0.05))
        XCTAssertEqual(view.reconcileCount, reconcilesWhileClosed)
        XCTAssertEqual(view.rows.count, 2)

        // Something else moves the closed window; reopening puts it back where it was closed.
        window.setFrame(savedFrame.offsetBy(dx: 120, dy: 60), display: false)
        controller.showWindow()
        XCTAssertTrue(controller.layersView === view, "Reopen reuses the suspended view")
        XCTAssertTrue(view.isReceivingUpdates)
        XCTAssertEqual(view.rows.count, 4, "Reopen catches up with changes made while closed")
        XCTAssertEqual(window.frame, savedFrame)
        XCTAssertEqual(window.level, .normal)

        _ = vm.addGroupLayer()
        spinMainRunLoop(until: { view.rows.count == 5 })
        XCTAssertEqual(view.rows.count, 5)

        // Programmatic close (e.g. when Master Output closes) suspends updates and clears persisted open state.
        controller.saveState()
        XCTAssertNotNil(UserDefaults.standard.object(forKey: LayersWindowController.stateKey))
        controller.closeWindow()
        XCTAssertFalse(controller.isWindowOpen)
        XCTAssertFalse(view.isReceivingUpdates)
        XCTAssertNil(UserDefaults.standard.object(forKey: LayersWindowController.stateKey))
        // Calling closeWindow() when already closed is a safe no-op.
        controller.closeWindow()
        XCTAssertFalse(controller.isWindowOpen)

        // A brand-new controller (simulating app relaunch) still restores the last closed frame on showWindow().
        let relaunched = LayersWindowController(viewModel: vm)
        relaunched.showWindow()
        let relaunchedWindow = try XCTUnwrap(relaunched.layersView?.window)
        defer { relaunchedWindow.delegate = nil; relaunchedWindow.close() }
        XCTAssertEqual(relaunchedWindow.frame, savedFrame)
    }

    /// L2: dropping on an expanded group's bottom quarter inserts the layer as its first child,
    /// right where the (one-level-indented) line under the header is drawn.
    func testDropResolverExpandedGroupBottomMatchesDrawnInsertion() {
        var stack = MasterLayerStack()
        let abID = stack.nodes[0].id
        let groupID = stack.addGroupLayer(name: "Group")
        let child1 = stack.addRegularLayer(name: "Deck 3", source: .deck(3), intoGroup: groupID)
        let child2 = stack.addRegularLayer(name: "Deck 4", source: .deck(4), intoGroup: groupID)
        let rows = stack.flattenedRows()
        // Rows: 0=AB, 1=Group (expanded), 2=Deck 3, 3=Deck 4
        let groupRow = 1

        let proposal = MasterLayerDropResolver.resolve(
            sourceID: abID, in: stack, rows: rows, rowIndex: groupRow, relativeY: 0.9, isBelowLastRow: false
        )
        XCTAssertEqual(proposal, MasterLayerDropProposal(
            destination: .intoGroup(groupID, at: 0), highlightedRowID: groupID, highlight: .firstChild, atBottom: false
        ))

        // The line is drawn between the header and its first child; the move must land exactly there.
        var moved = stack
        XCTAssertTrue(moved.move(id: abID, destination: proposal!.destination))
        XCTAssertEqual(moved.flattenedRows().map(\.id), [groupID, abID, child1, child2])
        XCTAssertEqual(moved.flattenedRows()[1].parentID, groupID)

        // A child dragged onto its own group's bottom quarter becomes the first child.
        let reorder = MasterLayerDropResolver.resolve(
            sourceID: child2, in: stack, rows: rows, rowIndex: groupRow, relativeY: 0.9, isBelowLastRow: false
        )
        var reordered = stack
        XCTAssertTrue(reordered.move(id: child2, destination: reorder!.destination))
        XCTAssertEqual(reordered.flattenedRows().map(\.id), [abID, groupID, child2, child1])

        // Collapsed group: nothing is drawn below the header, so `.after` lands right below it.
        var collapsed = stack
        XCTAssertTrue(collapsed.toggleGroupExpanded(id: groupID))
        let collapsedRows = collapsed.flattenedRows()
        let afterCollapsed = MasterLayerDropResolver.resolve(
            sourceID: abID, in: collapsed, rows: collapsedRows, rowIndex: groupRow, relativeY: 0.9, isBelowLastRow: false
        )
        XCTAssertEqual(afterCollapsed?.destination, .after(groupID))
        XCTAssertEqual(afterCollapsed?.highlight, .after)
        XCTAssertTrue(collapsed.move(id: abID, destination: afterCollapsed!.destination))
        XCTAssertEqual(collapsed.nodes.map(\.id), [groupID, abID])

        // Expanded but empty group: `.after` also lands right below the header.
        var empty = MasterLayerStack()
        let emptyAB = empty.nodes[0].id
        let emptyGroup = empty.addGroupLayer(name: "Empty")
        let emptyRows = empty.flattenedRows()
        let afterEmpty = MasterLayerDropResolver.resolve(
            sourceID: emptyAB, in: empty, rows: emptyRows, rowIndex: 1, relativeY: 0.9, isBelowLastRow: false
        )
        XCTAssertEqual(afterEmpty?.destination, .after(emptyGroup))
        XCTAssertEqual(afterEmpty?.highlight, .after)
    }

    /// L2: the first-child highlight draws its line under the header, indented one level deeper.
    @MainActor
    func testFirstChildDropLineIsIndentedUnderGroupHeader() throws {
        let rowView = MasterLayerRowView(frame: NSRect(x: 0, y: 0, width: 380, height: MasterLayerRowView.rowHeight))
        let group = MasterGroupLayer(name: "Group", children: [.regular(MasterRegularLayer(name: "Deck 3", source: .deck(3)))])
        let row = MasterLayerRow(node: .group(group), depth: 1, parentID: UUID(), effectivelyEnabled: true, childCount: 1)
        func line(_ highlight: MasterLayerDropHighlight) -> NSRect? {
            rowView.apply(MasterLayerRowDisplayState(
                row: row, isStriped: false, isEditing: false, dropHighlight: highlight, abRouteSummary: "", deckSubtitle: ""
            ))
            rowView.layoutSubtreeIfNeeded()
            return rowView.insertLineFrame
        }
        let after = try XCTUnwrap(line(.after))
        let firstChild = try XCTUnwrap(line(.firstChild))
        XCTAssertEqual(firstChild.maxY, MasterLayerRowView.rowHeight)
        XCTAssertEqual(firstChild.minX - after.minX, MasterLayerRowView.indentStep)
        XCTAssertNil(line(.none))
    }

    /// L2: a layer removed mid-drag (deck closed) yields no drop proposal anywhere.
    func testDropResolverRejectsSourceRemovedMidDrag() {
        var stack = MasterLayerStack()
        let groupID = stack.addGroupLayer(name: "Group")
        _ = stack.addRegularLayer(name: "Deck 3", source: .deck(3), intoGroup: groupID)
        let dragged = stack.addRegularLayer(name: "Deck 4", source: .deck(4))
        XCTAssertTrue(stack.remove(id: dragged))
        let rows = stack.flattenedRows()

        for rowIndex in rows.indices {
            for relativeY in [0.1, 0.5, 0.9] {
                XCTAssertNil(MasterLayerDropResolver.resolve(
                    sourceID: dragged, in: stack, rows: rows, rowIndex: rowIndex, relativeY: relativeY, isBelowLastRow: false
                ), "row \(rowIndex) at \(relativeY)")
            }
        }
        XCTAssertNil(MasterLayerDropResolver.resolve(
            sourceID: dragged, in: stack, rows: rows, rowIndex: nil, relativeY: 0, isBelowLastRow: true
        ))
    }

    /// Showing a layer and its alpha mode can't be mapped from its row, so the eye and the alpha
    /// swatch are borderless toolbar buttons. The eye is cyan on a cyan highlight while shown,
    /// a dim icon alone while hidden.
    @MainActor
    func testVisibilityAndAlphaButtonsAreBorderless() {
        let rowView = MasterLayerRowView(frame: NSRect(x: 0, y: 0, width: 360, height: MasterLayerRowView.rowHeight))
        var layer = MasterRegularLayer(name: "Layer", source: .deck(3))
        func show() {
            let row = MasterLayerRow(node: .regular(layer), depth: 0, parentID: nil, effectivelyEnabled: layer.enabled,
                                     childCount: 0)
            rowView.apply(MasterLayerRowDisplayState(row: row, isStriped: false, isEditing: false, dropHighlight: .none,
                                                     abRouteSummary: "", deckSubtitle: "clip.mov"))
            rowView.layoutSubtreeIfNeeded()
        }

        show()
        let button = rowView.enabledButton
        XCTAssertEqual(button.borderWidth, 0)
        XCTAssertEqual(button.symbolName, "eye")
        XCTAssertTrue(button.isActive)
        XCTAssertEqual(button.contentTintColor, .systemCyan)
        XCTAssertEqual(button.frame.size, NSSize(width: MasterLayerRowView.onOffWidth, height: FXLook.controlHeight))
        XCTAssertEqual(rowView.alphaButton.borderWidth, 0)
        XCTAssertEqual(rowView.alphaButton.fillColor, .clear)
        XCTAssertEqual(rowView.alphaButton.frame.size, NSSize(width: 18, height: FXLook.controlHeight))

        layer.enabled = false
        show()
        XCTAssertEqual(button.symbolName, "eye.slash")
        XCTAssertFalse(button.isActive)
        XCTAssertEqual(button.fillColor, .clear, "nothing behind a hidden layer's icon at rest")
        XCTAssertEqual(button.contentTintColor, .white.withAlphaComponent(0.35))
    }

    /// L3: at the 324pt minimum width, rows nested 3–8 levels deep with long names keep every
    /// identity part (icons, name, rename box, badges) clear of the VIS button, editing or not.
    @MainActor
    func testDeepNestedRowsNeverOverlapVisibilityColumnAtMinimumWidth() {
        let width = LayersWindowController.minimumContentSize.width
        let longName = String(repeating: "Very Long Layer Name ", count: 6)
        let group = MasterGroupLayer(
            name: longName,
            children: (0..<12).map { .regular(MasterRegularLayer(name: "Child \($0)", source: .deck(3))) }
        )
        let regular = MasterRegularLayer(name: longName, source: .deck(3))
        let nodes: [MasterLayerNode] = [.group(group), .regular(regular)]

        for depth in 3...8 {
            for node in nodes {
                for isEditing in [false, true] {
                    let rowView = MasterLayerRowView(frame: NSRect(x: 0, y: 0, width: width, height: MasterLayerRowView.rowHeight))
                    let row = MasterLayerRow(
                        node: node, depth: depth, parentID: UUID(), effectivelyEnabled: true,
                        childCount: node.isGroup ? 12 : 0
                    )
                    rowView.apply(MasterLayerRowDisplayState(
                        row: row, isStriped: false, isEditing: isEditing, dropHighlight: .none,
                        abRouteSummary: "", deckSubtitle: "clip-with-a-long-file-name.mov"
                    ), editName: longName)
                    rowView.layoutSubtreeIfNeeded()

                    let context = "depth \(depth), \(node.isGroup ? "group" : "regular"), editing \(isEditing)"
                    let visLeft = rowView.enabledButton.frame.minX
                    XCTAssertGreaterThan(visLeft, 0, context)
                    for frame in rowView.visibleIdentityFrames {
                        XCTAssertLessThanOrEqual(frame.maxX, visLeft, context)
                    }
                    XCTAssertEqual(rowView.isShowingRenameField, isEditing, context)
                    if isEditing {
                        XCTAssertFalse(rowView.isShowingSubBadge, context)
                        XCTAssertFalse(rowView.isShowingRemoveButton, context)
                        XCTAssertGreaterThan(rowView.renameBoxFrame.width, 20, context)
                        XCTAssertLessThanOrEqual(rowView.renameBoxFrame.maxX, visLeft, context)
                    }
                }
            }
        }

        // Indentation stops growing past the cap.
        XCTAssertEqual(MasterLayerRowView.indentDepth(for: 8), MasterLayerRowView.maxIndentDepth)
        XCTAssertEqual(MasterLayerRowView.indentDepth(for: 2), 2)
    }
}

// MARK: - Track 1 Regression Tests

extension MasterLayersTests {
    /// Runs the main run loop until `condition` holds or `timeout` passes. A fixed short wait can end
    /// before a delayed main-queue update lands on a loaded CI machine.
    @MainActor
    private func spinMainRunLoop(until condition: () -> Bool, timeout: TimeInterval = 2) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.main.run(until: Date().addingTimeInterval(0.01))
        }
    }

    /// Saves Master's persisted keys and the registered decks; the returned closure puts them back.
    @MainActor
    private func isolateMasterState() -> () -> Void {
        let defaults = UserDefaults.standard
        let saved = Self.persistedKeys.map { ($0, defaults.object(forKey: $0)) }
        let previousDecks = PlaylistViewModel.shared.activeDecks
        defaults.removeObject(forKey: "masterOutputLayerStack")
        defaults.removeObject(forKey: "masterOutputFadeBeats")
        defaults.set(1, forKey: "masterOutputDeckA")
        defaults.set(2, forKey: "masterOutputDeckB")
        PlaylistViewModel.shared.activeDecks = [:]
        return {
            PlaylistViewModel.shared.activeDecks = previousDecks
            for (key, value) in saved {
                if let value { defaults.set(value, forKey: key) } else { defaults.removeObject(forKey: key) }
            }
        }
    }

    @MainActor
    private func makeDecks(_ count: Int) -> [Int: PlayerViewModel] {
        var decks: [Int: PlayerViewModel] = [:]
        for number in 1...count {
            decks[number] = PlayerViewModel()
        }
        return decks
    }

    @MainActor
    private func cleanup(_ decks: [Int: PlayerViewModel]) {
        for deck in decks.values { deck.cleanup() }
    }

    private func saveStack(_ stack: MasterLayerStack) throws {
        UserDefaults.standard.set(try JSONEncoder().encode(stack), forKey: "masterOutputLayerStack")
    }

    private func loadSavedStack() throws -> MasterLayerStack {
        let data = try XCTUnwrap(UserDefaults.standard.data(forKey: "masterOutputLayerStack"))
        return try JSONDecoder().decode(MasterLayerStack.self, from: data)
    }

    private func deckLayerID(_ deck: Int, in stack: MasterLayerStack) -> UUID? {
        stack.flattenedRows().first {
            if case .regular(let layer) = $0.node { return layer.source.deckNumber == deck }
            return false
        }?.id
    }

    private func group(_ id: UUID, in stack: MasterLayerStack) -> MasterGroupLayer? {
        if case .group(let group) = stack.node(for: id) { return group }
        return nil
    }

    /// Last session's tree: [Logo (Deck 3), A-B Mix, Group (collapsed) { Strobe (Deck 4) }].
    private struct SavedTree {
        let stack: MasterLayerStack
        let logo: UUID
        let ab: UUID
        let group: UUID
        let strobe: UUID
    }

    private func makeSavedTree() -> SavedTree {
        var stack = MasterLayerStack(isEnabled: true)
        let ab = stack.nodes[0].id
        let logo = stack.addRegularLayer(name: "Logo", source: .deck(3))
        XCTAssertTrue(stack.move(id: logo, destination: .before(ab)))
        let group = stack.addGroupLayer(name: "Group")
        let strobe = stack.addRegularLayer(name: "Strobe", source: .deck(4), intoGroup: group)
        XCTAssertTrue(stack.toggleGroupExpanded(id: group))
        return SavedTree(stack: stack, logo: logo, ab: ab, group: group, strobe: strobe)
    }

    private func assertSavedTreeIntact(_ stack: MasterLayerStack, _ tree: SavedTree, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(stack.nodes.map(\.id), [tree.logo, tree.ab, tree.group], file: file, line: line)
        XCTAssertEqual(stack.nodes.map(\.displayName), ["Logo", "A-B Mix", "Group"], file: file, line: line)
        let group = group(tree.group, in: stack)
        XCTAssertEqual(group?.isExpanded, false, file: file, line: line)
        XCTAssertEqual(group?.children.map(\.id), [tree.strobe], file: file, line: line)
    }

    // H1: decks reopen one by one at launch; the saved tree must keep order, ids and collapsed groups.
    @MainActor
    func testTrack1InitialDeckRestoreKeepsSavedOrderIDsAndCollapsedGroup() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let tree = makeSavedTree()
        try saveStack(tree.stack)
        let decks = makeDecks(4)
        defer { cleanup(decks) }

        // Like launch: the view model exists (FXMappingEngine) before any deck registers.
        let vm = MasterOutputViewModel()
        assertSavedTreeIntact(vm.layerStack, tree)
        vm.beginInitialDeckRestore()
        for count in 1...4 {
            PlaylistViewModel.shared.activeDecks = decks.filter { $0.key <= count }
            assertSavedTreeIntact(vm.layerStack, tree)
        }
        vm.finishInitialDeckRestore()
        XCTAssertFalse(vm.isAwaitingInitialDeckRestore)
        assertSavedTreeIntact(vm.layerStack, tree)
        assertSavedTreeIntact(try loadSavedStack(), tree)
    }

    // H1: a deck that does not reopen is taken out at the end of the restore and comes back in place
    // later, without expanding the collapsed group it sat in.
    @MainActor
    func testTrack1DeckMissingAfterRestoreReturnsIntoCollapsedGroup() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let tree = makeSavedTree()
        try saveStack(tree.stack)
        let decks = makeDecks(4)
        defer { cleanup(decks) }

        let vm = MasterOutputViewModel()
        vm.beginInitialDeckRestore()
        PlaylistViewModel.shared.activeDecks = decks.filter { $0.key <= 3 }
        XCTAssertEqual(group(tree.group, in: vm.layerStack)?.children.map(\.id), [tree.strobe])
        vm.finishInitialDeckRestore()
        XCTAssertNil(vm.layerStack.node(for: tree.strobe))
        XCTAssertEqual(vm.layerStack.rememberedDeckLayers[4]?.parentGroupID, tree.group)
        XCTAssertEqual(try loadSavedStack().rememberedDeckLayers[4]?.id, tree.strobe)

        PlaylistViewModel.shared.activeDecks = decks
        assertSavedTreeIntact(vm.layerStack, tree)
        XCTAssertTrue(vm.layerStack.rememberedDeckLayers.isEmpty)
    }

    // H1: view models made without an explicit restore keep the saved tree through the empty first
    // deck list and sync at the first real one.
    @MainActor
    func testTrack1AutomaticRestoreIgnoresInitialEmptyDeckList() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let tree = makeSavedTree()
        try saveStack(tree.stack)
        let decks = makeDecks(4)
        defer { cleanup(decks) }

        let vm = MasterOutputViewModel()
        XCTAssertTrue(vm.isAwaitingInitialDeckRestore)
        assertSavedTreeIntact(vm.layerStack, tree)
        PlaylistViewModel.shared.activeDecks = decks
        XCTAssertFalse(vm.isAwaitingInitialDeckRestore)
        assertSavedTreeIntact(vm.layerStack, tree)

        // After the restore, closing a deck takes its layer out as before.
        PlaylistViewModel.shared.activeDecks = decks.filter { $0.key != 3 }
        XCTAssertNil(vm.layerStack.node(for: tree.logo))
    }

    // A layout replaces everything set on Master Output and in the Layers window.
    @MainActor
    func testALayoutReplacesMasterAndItsLayers() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let tree = makeSavedTree()
        try saveStack(tree.stack)
        let decks = makeDecks(4)
        defer { cleanup(decks) }
        let vm = MasterOutputViewModel()
        PlaylistViewModel.shared.activeDecks = decks
        vm.setDeckA(2)
        vm.setDeckB(nil)
        vm.crossfade = 0.25
        vm.masterOpacity = 0.5
        vm.blendMode = .addition
        vm.fadeBeats = 8
        vm.setLayerOpacity(id: tree.logo, opacity: 0.3)
        let saved = try JSONDecoder().decode(LayoutState.Master.self, from: JSONEncoder().encode(vm.layoutState))
        let stack = vm.layerStack

        vm.setDeckA(1)
        vm.setDeckB(3)
        vm.crossfade = 1
        vm.masterOpacity = 1
        vm.blendMode = .wipe
        vm.fadeBeats = 0
        vm.setLayersModeEnabled(false)
        XCTAssertTrue(vm.removeGroupLayer(id: tree.group))
        vm.addGroupLayer()

        PlaylistViewModel.shared.activeDecks = [:]
        vm.restore(saved) {
            for count in 1...4 { PlaylistViewModel.shared.activeDecks = decks.filter { $0.key <= count } }
        }
        XCTAssertEqual(vm.deckA, 2)
        XCTAssertNil(vm.deckB, "None is kept too")
        XCTAssertEqual(vm.crossfade, 0.25)
        XCTAssertEqual(vm.masterOpacity, 0.5)
        XCTAssertEqual(vm.blendMode, .addition)
        XCTAssertEqual(vm.fadeBeats, 8)
        XCTAssertEqual(vm.layerStack, stack)
        XCTAssertEqual(vm.layerStack.regularLayer(forDeck: 3)?.opacity, 0.3)
        XCTAssertFalse(vm.isAwaitingInitialDeckRestore)
        XCTAssertEqual(try loadSavedStack(), stack, "It comes back at the next launch")
    }

    // M1: no render snapshot may show a deck in both A/B and the layer list, or in neither.
    @MainActor
    func testTrack1DeckSwapReachesRendererAtomically() {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(4)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        vm.setLayersModeEnabled(true)
        vm.activate()
        defer { vm.deactivate() }

        var snapshots: [MasterOutputViewModel.RenderSnapshot] = []
        vm.renderStateWriteObserver = { snapshots.append($0) }
        defer { vm.renderStateWriteObserver = nil }

        vm.setDeckA(3)
        vm.setDeckB(4)
        vm.setDeckA(1)
        XCTAssertFalse(snapshots.isEmpty)
        for snapshot in snapshots {
            let players = [snapshot.playerA, snapshot.playerB].compactMap { $0 }
                + Array(snapshot.layerPlayers.values)
            let unique = Set(players.map(ObjectIdentifier.init))
            XCTAssertEqual(unique.count, players.count, "a deck rendered twice")
            XCTAssertEqual(unique.count, 4, "a deck missing from the frame")
        }
        let final = vm.renderSnapshot()
        XCTAssertTrue(final.playerA === decks[1])
        XCTAssertTrue(final.playerB === decks[4])
        XCTAssertEqual(Set(final.layerPlayers.keys), [2, 3])
    }

    // M2: a layer that enters A/B and comes back keeps its id, name and place — also after a relaunch.
    @MainActor
    func testTrack1ABSwapRestoresSameLayerInPlaceAcrossRelaunch() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(4)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        let ab = vm.layerStack.nodes.first(where: \.isABMixer)!.id
        let d3 = try XCTUnwrap(deckLayerID(3, in: vm.layerStack))
        let d4 = try XCTUnwrap(deckLayerID(4, in: vm.layerStack))
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])
        XCTAssertTrue(vm.renameLayer(id: d3, to: "Logo"))

        vm.setDeckA(3)
        XCTAssertNil(vm.layerStack.node(for: d3))
        vm.setDeckA(1)
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])
        XCTAssertEqual(vm.layerStack.node(for: d3)?.displayName, "Logo")

        // Deck 3 goes into A/B, then the app relaunches.
        vm.setDeckA(3)
        let relaunched = MasterOutputViewModel()
        XCTAssertEqual(relaunched.deckA, 3)
        XCTAssertNil(relaunched.layerStack.node(for: d3))
        relaunched.setDeckA(1)
        XCTAssertEqual(relaunched.layerStack.nodes.map(\.id), [ab, d3, d4])
        XCTAssertEqual(relaunched.layerStack.node(for: d3)?.displayName, "Logo")
    }

    // M2: when the group a remembered layer sat in is deleted, it returns where the group's children went.
    @MainActor
    func testTrack1RememberedLayerFollowsDeletedGroup() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(4)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        let ab = vm.layerStack.nodes.first(where: \.isABMixer)!.id
        let d3 = try XCTUnwrap(deckLayerID(3, in: vm.layerStack))
        let d4 = try XCTUnwrap(deckLayerID(4, in: vm.layerStack))
        let groupID = vm.addGroupLayer()
        XCTAssertTrue(vm.moveLayer(id: d3, to: .intoGroup(groupID, at: nil)))
        XCTAssertTrue(vm.moveLayer(id: d4, to: .intoGroup(groupID, at: nil)))
        XCTAssertEqual(group(groupID, in: vm.layerStack)?.children.map(\.id), [d3, d4])

        vm.setDeckA(3)
        XCTAssertTrue(vm.removeGroupLayer(id: groupID))
        vm.setDeckA(1)
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])
    }

    // M2: a layer alone in a deleted group returns to the group's old place; an old format without
    // remembered layers still decodes.
    func testTrack1RememberedLayerAloneInDeletedGroupReturnsToGroupPlace() throws {
        var stack = MasterLayerStack()
        let ab = stack.nodes[0].id
        let groupID = stack.addGroupLayer(name: "Solo")
        let d3 = stack.addRegularLayer(name: "Logo", source: .deck(3), intoGroup: groupID)
        let d4 = stack.addRegularLayer(name: "Deck 4", source: .deck(4))
        XCTAssertTrue(stack.toggleGroupExpanded(id: groupID))

        stack.syncDecks(openDecks: [3, 4], abDecks: [3])
        XCTAssertEqual(group(groupID, in: stack)?.children, [])
        XCTAssertEqual(group(groupID, in: stack)?.isExpanded, false)
        stack.syncDecks(openDecks: [3, 4], abDecks: [])
        XCTAssertEqual(group(groupID, in: stack)?.children.map(\.id), [d3])
        XCTAssertEqual(group(groupID, in: stack)?.isExpanded, false)

        stack.syncDecks(openDecks: [3, 4], abDecks: [3])
        XCTAssertTrue(stack.remove(id: groupID))
        let decoded = try JSONDecoder().decode(MasterLayerStack.self, from: JSONEncoder().encode(stack))
        XCTAssertEqual(decoded, stack)
        stack = decoded
        stack.syncDecks(openDecks: [3, 4], abDecks: [])
        XCTAssertEqual(stack.nodes.map(\.id), [ab, d3, d4])
        XCTAssertEqual(stack.node(for: d3)?.displayName, "Logo")

        let legacy = Data(#"{"schemaVersion":1,"isEnabled":true,"nodes":[{"abMixer":{"_0":{"id":"11111111-1111-1111-1111-111111111111"}}}]}"#.utf8)
        XCTAssertTrue(try JSONDecoder().decode(MasterLayerStack.self, from: legacy).rememberedDeckLayers.isEmpty)
    }

    // M3: @Published emits before the property changes; subtitles must use the emitted values.
    @MainActor
    func testTrack1DeckSubtitleFollowsLatestPublishedValues() {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(1)
        defer { cleanup(decks) }
        let deck = decks[1]!
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        XCTAssertEqual(vm.deckSubtitles[1], "Empty")

        deck.isVideoLoaded = true
        deck.videoTitle = "Clip.mov"
        XCTAssertEqual(vm.deckSubtitles[1], "Clip.mov")
        deck.videoTitle = "Next.mov"
        XCTAssertEqual(vm.deckSubtitles[1], "Next.mov")

        deck.browserInputTitle = "Visuals"
        deck.browserInputActive = true
        XCTAssertEqual(vm.deckSubtitles[1], "[Browser] Visuals")
        deck.browserInputTitle = "Other"
        XCTAssertEqual(vm.deckSubtitles[1], "[Browser] Other")
        deck.browserInputActive = false

        deck.syphonInputActive = true
        deck.syphonInputServerName = "Resolume"
        XCTAssertEqual(vm.deckSubtitles[1], "[Syphon] Resolume")
        deck.syphonInputActive = false
        XCTAssertEqual(vm.deckSubtitles[1], "Next.mov")

        deck.isVideoLoaded = false
        XCTAssertEqual(vm.deckSubtitles[1], "Empty")
    }

    // L1: one node of an unknown (future) type is skipped on its own, at any depth.
    func testTrack1UnknownNodeIsSkippedWithoutDroppingTheRest() throws {
        let json = Data("""
        {
          "schemaVersion": 2,
          "isEnabled": true,
          "nodes": [
            { "regular": { "_0": { "id": "33333333-3333-3333-3333-333333333333", "name": "Logo",
                               "source": { "deck": { "_0": 3 } } } } },
            { "camera": { "_0": { "id": "44444444-4444-4444-4444-444444444444" } } },
            { "abMixer": { "_0": { "id": "11111111-1111-1111-1111-111111111111" } } },
            { "group": { "_0": { "id": "55555555-5555-5555-5555-555555555555", "name": "FX",
                                 "isExpanded": false,
                                 "children": [
                                   { "text": { "_0": { "id": "66666666-6666-6666-6666-666666666666" } } },
                                   { "regular": { "_0": { "id": "77777777-7777-7777-7777-777777777777",
                                                          "name": "Strobe", "source": { "deck": { "_0": 4 } } } } }
                                 ] } } }
          ],
          "rememberedDecks": [
            { "deck": 2, "id": "88888888-8888-8888-8888-888888888888", "name": "Kept", "index": 1 },
            { "id": "99999999-9999-9999-9999-999999999999" }
          ]
        }
        """.utf8)

        let stack = try JSONDecoder().decode(MasterLayerStack.self, from: json)
        XCTAssertEqual(stack.nodes.map(\.displayName), ["Logo", "A-B Mix", "FX"])
        let fx = try XCTUnwrap(group(UUID(uuidString: "55555555-5555-5555-5555-555555555555")!, in: stack))
        XCTAssertFalse(fx.isExpanded)
        XCTAssertEqual(fx.children.map(\.displayName), ["Strobe"])
        XCTAssertEqual(Array(stack.rememberedDeckLayers.keys), [2])
        XCTAssertEqual(stack.schemaVersion, 2)
        XCTAssertTrue(stack.isFromNewerSchema)

        // Written back as the schema this version understands.
        let reencoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(stack)) as? [String: Any]
        XCTAssertEqual(reencoded?["schemaVersion"] as? Int, MasterLayerStack.currentSchemaVersion)

        // A malformed version falls back to the current one.
        let malformed = Data(#"{"schemaVersion":"x","isEnabled":false,"nodes":[]}"#.utf8)
        let healed = try JSONDecoder().decode(MasterLayerStack.self, from: malformed)
        XCTAssertEqual(healed.schemaVersion, MasterLayerStack.currentSchemaVersion)
        XCTAssertFalse(healed.isFromNewerSchema)
    }
}

// MARK: - Track 2 Regression Tests

extension MasterLayersTests {
    private typealias Frame = MediaFrameSnapshot

    private struct Pixels {
        let width: Int
        let height: Int
        let bytes: [UInt8]

        /// BGRA at (x, y), y down.
        subscript(x: Int, y: Int) -> [UInt8] {
            let i = (y * width + x) * 4
            return Array(bytes[i..<i + 4])
        }
    }

    private static let blueBGRA: [UInt8] = [255, 0, 0, 255]
    private static let redBGRA: [UInt8] = [0, 0, 255, 255]
    private static let greenBGRA: [UInt8] = [0, 255, 0, 255]
    private static let cyanBGRA: [UInt8] = [255, 255, 0, 255]
    private static let whiteBGRA: [UInt8] = [255, 255, 255, 255]
    private static let blackBGRA: [UInt8] = [0, 0, 0, 255]
    private static let clearBGRA: [UInt8] = [0, 0, 0, 0]

    private func assertPixel(_ actual: [UInt8], _ expected: [UInt8], accuracy: Int = 2, _ message: String = "",
                             file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.count, 4, file: file, line: line)
        for c in 0..<4 where c < actual.count {
            XCTAssertEqual(Int(actual[c]), Int(expected[c]), accuracy: accuracy,
                           "\(message) channel \(c): \(actual) vs \(expected)", file: file, line: line)
        }
    }

    /// A texture whose left half is `left` and right half `right` (BGRA).
    private func columnsTexture(width: Int = 4, height: Int = 4, left: [UInt8], right: [UInt8],
                                on device: MTLDevice) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .bgra8Unorm, width: width, height: height, mipmapped: false
        )
        desc.usage = [.shaderRead]
        let tex = try XCTUnwrap(device.makeTexture(descriptor: desc))
        var bytes: [UInt8] = []
        for _ in 0..<height {
            for x in 0..<width { bytes += x < width / 2 ? left : right }
        }
        tex.replace(region: MTLRegionMake2D(0, 0, width, height), mipmapLevel: 0,
                    withBytes: bytes, bytesPerRow: width * 4)
        return tex
    }

    /// A BGRA (premultiplied, as `StillImageDecoder` makes) still whose left
    /// half is `left` and right half `right`.
    private func columnsPixelBuffer(width: Int = 4, height: Int = 4, left: [UInt8], right: [UInt8]) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                           kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pb)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        for y in 0..<height {
            let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let pixel = x < width / 2 ? left : right
                for c in 0..<4 { row[x * 4 + c] = pixel[c] }
            }
        }
        return buffer
    }

    private func syphonFrame(_ texture: MTLTexture, id: UInt64 = 1, fx: DeckFXOutput? = nil) -> Frame {
        Frame(pixelBuffer: nil, renderState: .identity, sourceID: nil,
              syphonTexture: texture, syphonFrameID: id, fxOutput: fx)
    }

    private func stillFrame(_ pixels: CVPixelBuffer, owner: AnyObject, fx: DeckFXOutput? = nil) -> Frame {
        Frame(pixelBuffer: pixels,
              renderState: MediaRenderState(transform: .identity, isStillImage: true, contentMode: .fit),
              sourceID: MediaRenderSourceID(owner: ObjectIdentifier(owner), loadID: 1, revision: 1),
              fxOutput: fx)
    }

    private func deckFX(_ chain: FXChain) throws -> DeckFXOutput {
        let metal = try XCTUnwrap(MetalRenderer(commandQueue: MetalRenderer.deckCommandQueue))
        _ = try FXPipelines.shared(device: metal.device)
        let output = DeckFXOutput(renderer: metal)
        output.setChain(chain)
        return output
    }

    /// Copies `texture` into a shared texture in `commandBuffer`. Results
    /// may be private, which the paravirtual GPU of CI runners cannot read.
    private func sharedCopy(of texture: MTLTexture, in commandBuffer: MTLCommandBuffer) throws -> MTLTexture {
        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: texture.pixelFormat, width: texture.width, height: texture.height, mipmapped: false
        )
        desc.storageMode = .shared
        let copy = try XCTUnwrap(texture.device.makeTexture(descriptor: desc))
        let blit = try XCTUnwrap(commandBuffer.makeBlitCommandEncoder())
        blit.copy(from: texture, sourceSlice: 0, sourceLevel: 0, sourceOrigin: MTLOrigin(),
                  sourceSize: MTLSize(width: texture.width, height: texture.height, depth: 1),
                  to: copy, destinationSlice: 0, destinationLevel: 0, destinationOrigin: MTLOrigin())
        blit.endEncoding()
        return copy
    }

    private func pixels(of shared: MTLTexture) -> Pixels {
        var bytes = [UInt8](repeating: 0, count: shared.width * shared.height * 4)
        shared.getBytes(&bytes, bytesPerRow: shared.width * 4,
                        from: MTLRegionMake2D(0, 0, shared.width, shared.height), mipmapLevel: 0)
        return Pixels(width: shared.width, height: shared.height, bytes: bytes)
    }

    private func readBack(_ texture: MTLTexture) throws -> Pixels {
        let queue = try XCTUnwrap(MetalRenderer.deckCommandQueue)
        let cb = try XCTUnwrap(queue.makeCommandBuffer())
        let copy = try sharedCopy(of: texture, in: cb)
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(cb.status, .completed)
        return pixels(of: copy)
    }

    /// Renders one Master frame. Nil when the renderer drops it. With
    /// `readingABLayer`, also returns the A-B layer before its layer style.
    private func renderFrame(
        _ renderer: MasterMixerRenderer,
        session: UInt64,
        frameA: Frame? = nil,
        frameB: Frame? = nil,
        layerFrames: [Int: Frame] = [:],
        crossfade: Float = 0,
        blendMode: MasterBlendMode = .crossfade,
        fxChain: FXChain? = nil,
        stack: MasterLayerStack,
        width: Int = 4,
        height: Int = 4,
        time: CFTimeInterval = 1,
        readingABLayer: Bool = false
    ) throws -> (output: Pixels, abLayer: Pixels?)? {
        let layer = CAMetalLayer()
        layer.device = renderer.device
        layer.pixelFormat = .bgra8Unorm
        layer.drawableSize = CGSize(width: width, height: height)
        guard let drawable = layer.nextDrawable() else {
            throw XCTSkip("Offscreen CAMetalLayer drawable unavailable")
        }
        guard let rendered = renderer.renderBlended(
            renderSessionID: session,
            frameA: frameA,
            frameB: frameB,
            targetTimestamp: time,
            crossfade: crossfade,
            blendMode: blendMode.rawValue,
            fxChain: fxChain,
            toDrawable: drawable,
            viewSize: CGSize(width: width, height: height),
            layerStack: stack,
            layerFrames: layerFrames
        ) else { return nil }
        let output = try sharedCopy(of: rendered.1, in: rendered.0)
        var abCopy: MTLTexture?
        if readingABLayer, let ab = renderer.layerCompositorForTesting.abLayerTextureForTesting {
            abCopy = try sharedCopy(of: ab, in: rendered.0)
        }
        rendered.0.commit()
        rendered.0.waitUntilCompleted()
        XCTAssertEqual(rendered.0.status, .completed)
        return (pixels(of: output), abCopy.map(pixels(of:)))
    }

    // MARK: H2 — still canvases are not shared between Layers ON and OFF

    func testStillCanvasCacheSeparatesLayersOnAndOffMargins() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        // A 4 × 4 still sits on a 6 × 4 canvas (room to rotate): one column of
        // margin each side, which a 6 × 4 output shows 1:1.
        let owner = NSObject()
        let still = stillFrame(try columnsPixelBuffer(left: Self.redBGRA, right: Self.redBGRA), owner: owner)
        // As wide as the output, so the background covers the margins.
        let blue = syphonFrame(try columnsTexture(width: 6, left: Self.blueBGRA, right: Self.blueBGRA,
                                                  on: renderer.device))

        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.addRegularLayer(name: "Blue BG", source: .deck(4))
        func frame() throws -> Pixels {
            try XCTUnwrap(renderFrame(renderer, session: session, frameA: still, layerFrames: [4: blue],
                                      stack: stack, width: 6, height: 4)).output
        }

        let on = try frame()
        assertPixel(on[0, 1], Self.blueBGRA, "Layers ON margin shows the layer below")
        assertPixel(on[3, 1], Self.redBGRA)

        // Layers OFF must match a renderer that never ran Layers, byte for byte.
        stack.isEnabled = false
        let off = try frame()
        let fresh = try self.renderer()
        let freshSession = fresh.activate()
        defer { fresh.deactivate(renderSessionID: freshSession) }
        let reference = try XCTUnwrap(renderFrame(fresh, session: freshSession, frameA: still, layerFrames: [4: blue],
                                                  stack: stack, width: 6, height: 4)).output
        XCTAssertEqual(off.bytes, reference.bytes, "Layers OFF bypass differs after a Layers ON frame")
        assertPixel(off[0, 1], Self.blackBGRA, accuracy: 0, "Layers OFF margin is opaque black")

        stack.isEnabled = true
        let onAgain = try frame()
        assertPixel(onAgain[0, 1], Self.blueBGRA, "Layers ON after OFF keeps the margin transparent")
        assertPixel(onAgain[3, 1], Self.redBGRA)
    }

    // MARK: H3 — deck FX keep a transparent still's or Syphon frame's alpha in Layers

    func testDeckFXOnTransparentSyphonKeepsAlphaInLayersAndOpaqueElsewhere() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let fx = try deckFX(FXChain([FXInstance(.invert)]))
        let source = try columnsTexture(left: Self.clearBGRA, right: Self.redBGRA, on: renderer.device)
        let syphon = syphonFrame(source, fx: fx)
        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device))

        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Inverted Syphon", source: .deck(3))
        _ = stack.addRegularLayer(name: "Blue BG", source: .deck(4))

        let layered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: syphon, 4: blue],
                                                stack: stack, time: 1)).output
        assertPixel(layered[0, 1], Self.blueBGRA, "transparent Syphon pixels stay transparent through Invert")
        assertPixel(layered[3, 1], Self.cyanBGRA, "opaque pixels are inverted")
        XCTAssertTrue(fx.hasAlphaLane)

        // The deck view and Layers OFF keep the opaque input: Invert turns the
        // transparent pixels white, and the Layers result never stands in.
        let queue = try XCTUnwrap(MetalRenderer.deckCommandQueue)
        let cb = try XCTUnwrap(queue.makeCommandBuffer())
        let opaque = try XCTUnwrap(DeckFXOutput.encode(syphon, at: 1, into: cb).0)
        let copy = try sharedCopy(of: opaque.texture, in: cb)
        cb.commit()
        cb.waitUntilCompleted()
        assertPixel(pixels(of: copy)[0, 1], Self.whiteBGRA, "deck output stays opaque")

        // Layers again, after the opaque result: still transparent.
        let again = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: syphon, 4: blue],
                                              stack: stack, time: 1.1)).output
        assertPixel(again[0, 1], Self.blueBGRA)
        assertPixel(again[3, 1], Self.cyanBGRA)
    }

    func testDeckFXOnTransparentStillKeepsAlphaInLayers() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let fx = try deckFX(FXChain([FXInstance(.invert)]))
        let owner = NSObject()
        let still = stillFrame(try columnsPixelBuffer(left: Self.clearBGRA, right: Self.redBGRA), owner: owner, fx: fx)
        let blue = syphonFrame(try columnsTexture(width: 6, left: Self.blueBGRA, right: Self.blueBGRA,
                                                  on: renderer.device))

        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Inverted PNG", source: .deck(3))
        _ = stack.addRegularLayer(name: "Blue BG", source: .deck(4))

        // The 4 × 4 still fills x 1...4 of its 6 × 4 canvas.
        let layered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: still, 4: blue],
                                                stack: stack, width: 6, height: 4)).output
        assertPixel(layered[0, 1], Self.blueBGRA, "margin")
        assertPixel(layered[1, 1], Self.blueBGRA, "transparent still pixels stay transparent through Invert")
        assertPixel(layered[4, 1], Self.cyanBGRA, "opaque still pixels are inverted")

        // Layers OFF keeps the opaque contract: inverted transparent pixels are white.
        stack.isEnabled = false
        let off = try XCTUnwrap(renderFrame(renderer, session: session, frameA: still,
                                            stack: stack, width: 6, height: 4)).output
        assertPixel(off[1, 1], Self.whiteBGRA, "Layers OFF")
        assertPixel(off[4, 1], Self.cyanBGRA, "Layers OFF")
    }

    // MARK: H4 — groups composite isolated, so 99 % and 100 % look alike

    func testGroupOpacityHundredMatchesNinetyNineWithMultiplyChild() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device))
        let green = syphonFrame(try solidTexture(Self.greenBGRA, on: renderer.device))

        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        let group = stack.addGroupLayer(name: "Group")
        let child = stack.addRegularLayer(name: "Green Multiply", source: .deck(4), intoGroup: group)
        _ = stack.update(id: child) { $0.blendMode = .multiply }
        _ = stack.addRegularLayer(name: "Blue BG", source: .deck(3))

        func pixel(opacity: Float) throws -> [UInt8] {
            _ = stack.update(id: group) { $0.opacity = opacity }
            return try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: blue, 4: green],
                                             stack: stack)).output[1, 1]
        }
        let full = try pixel(opacity: 1)
        let almost = try pixel(opacity: 0.99)
        // Isolated: the Multiply child sees only the group's empty canvas.
        assertPixel(full, Self.greenBGRA, "100 %")
        for c in 0..<3 {
            XCTAssertEqual(Int(full[c]), Int(almost[c]), accuracy: 6, "99 % vs 100 % channel \(c)")
        }
    }

    func testGroupPassesThroughOnlyWhenEquivalent() {
        var stack = MasterLayerStack(isEnabled: true)
        let groupID = stack.addGroupLayer(name: "Group")
        let childID = stack.addRegularLayer(name: "Child", source: .deck(3), intoGroup: groupID)
        func group() -> MasterGroupLayer {
            guard case .group(let group) = stack.node(for: groupID) else { fatalError() }
            return group
        }
        XCTAssertTrue(MasterLayerCompositor.passesThrough(group()), "Normal children")
        _ = stack.update(id: childID) { $0.alphaMode = .black; $0.opacity = 0.5 }
        XCTAssertTrue(MasterLayerCompositor.passesThrough(group()), "opacity and Black change only the child")
        _ = stack.update(id: childID) { $0.blendMode = .screen }
        XCTAssertFalse(MasterLayerCompositor.passesThrough(group()), "Screen child")
        _ = stack.update(id: childID) { $0.enabled = false }
        XCTAssertTrue(MasterLayerCompositor.passesThrough(group()), "a hidden child does not count")
        _ = stack.update(id: childID) { $0.enabled = true; $0.blendMode = .normal }
        _ = stack.update(id: groupID) { $0.opacity = 0.99 }
        XCTAssertFalse(MasterLayerCompositor.passesThrough(group()), "translucent group")
        _ = stack.update(id: groupID) { $0.opacity = 1; $0.blendMode = .add }
        XCTAssertFalse(MasterLayerCompositor.passesThrough(group()), "Add group")
    }

    // MARK: H5 — keyed Addition keeps an empty side transparent

    func testKeyedAdditionWithEmptySideKeepsLayersBelowVisible() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        // Luma Key removes the black left half of A and keeps the white right half.
        let fx = try deckFX(FXChain([FXInstance(.lumaKey)]))
        let a = syphonFrame(try columnsTexture(left: Self.blackBGRA, right: Self.whiteBGRA, on: renderer.device), fx: fx)
        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device))

        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.addRegularLayer(name: "Blue BG", source: .deck(3))

        func layered(_ crossfade: Float) throws -> Pixels {
            try XCTUnwrap(renderFrame(renderer, session: session, frameA: a, frameB: nil, layerFrames: [3: blue],
                                      crossfade: crossfade, blendMode: .addition, stack: stack,
                                      time: 1 + Double(crossfade))).output
        }
        // Toward A: keyed A over the empty B.
        let towardA = try layered(0.25)
        assertPixel(towardA[0, 1], Self.blueBGRA, "keyed-out A over an empty B shows the layer below")
        assertPixel(towardA[3, 1], Self.whiteBGRA, "kept A")
        // Toward B: the empty, unkeyed B is the endpoint, so A fades out
        // (half here) instead of turning black or staying until the end.
        let towardB = try layered(0.75)
        assertPixel(towardB[0, 1], Self.blueBGRA, "keyed-out A toward an empty B")
        assertPixel(towardB[3, 1], [255, 128, 128, 255], accuracy: 3, "half of A over the blue layer")

        // Layers OFF keeps its behavior: the empty B is black.
        stack.isEnabled = false
        let off = try XCTUnwrap(renderFrame(renderer, session: session, frameA: a, frameB: nil,
                                            crossfade: 0.75, blendMode: .addition, stack: stack, time: 3)).output
        assertPixel(off[0, 1], Self.blackBGRA, "Layers OFF")
        assertPixel(off[3, 1], [128, 128, 128, 255], accuracy: 3, "Layers OFF")
    }

    // MARK: M4 — A-B transitions emit valid premultiplied color in Layers

    func testABTransitionsEmitPremultipliedColorInLayers() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let a = syphonFrame(try solidTexture(Self.clearBGRA, on: renderer.device))
        let b = syphonFrame(try columnsTexture(width: 16, height: 16, left: Self.clearBGRA, right: Self.greenBGRA,
                                               on: renderer.device))
        let stack = MasterLayerStack(isEnabled: true)
        for mode in MasterBlendMode.allCases {
            for crossfade: Float in [0.3, 0.5] {
                let frame = try XCTUnwrap(renderFrame(renderer, session: session, frameA: a, frameB: b,
                                                      crossfade: crossfade, blendMode: mode, stack: stack,
                                                      width: 16, height: 16, readingABLayer: true))
                let ab = try XCTUnwrap(frame.abLayer)
                var violations = 0
                for y in 0..<16 {
                    for x in 0..<16 {
                        let p = ab[x, y]
                        if Int(max(p[0], p[1], p[2])) > Int(p[3]) + 1 { violations += 1 }
                    }
                }
                XCTAssertEqual(violations, 0, "\(mode.label) at \(crossfade): rgb above alpha")
            }
        }
    }

    func testABTransitionsInLayersMatchLayersOffOnOpaqueInputs() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let a = syphonFrame(try solidTexture(Self.redBGRA, on: renderer.device))
        let b = syphonFrame(try columnsTexture(width: 16, height: 16, left: Self.blueBGRA, right: Self.greenBGRA,
                                               on: renderer.device))
        var stack = MasterLayerStack(isEnabled: true)
        for mode in [MasterBlendMode.glitch, .prism, .bloom, .impactCut, .filmBurn] {
            stack.isEnabled = true
            let on = try XCTUnwrap(renderFrame(renderer, session: session, frameA: a, frameB: b, crossfade: 0.5,
                                               blendMode: mode, stack: stack, width: 16, height: 16)).output
            stack.isEnabled = false
            let off = try XCTUnwrap(renderFrame(renderer, session: session, frameA: a, frameB: b, crossfade: 0.5,
                                                blendMode: mode, stack: stack, width: 16, height: 16)).output
            var largest = 0
            for i in 0..<on.bytes.count where i % 4 != 3 {
                largest = max(largest, abs(Int(on.bytes[i]) - Int(off.bytes[i])))
            }
            XCTAssertLessThanOrEqual(largest, 2, "\(mode.label): Layers differs from OFF on opaque inputs")
        }
    }

    // MARK: M5 — canvas pool shrinks, allocation failures drop the frame

    func testDeepGroupCanvasesAreFreedOnceUnused() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let compositor = renderer.layerCompositorForTesting
        compositor.canvasIdleFrameLimit = 3

        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device))
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        let outer = stack.addGroupLayer(name: "Outer")
        let inner = stack.addGroupLayer(name: "Inner", intoGroup: outer)
        _ = stack.addRegularLayer(name: "Blue", source: .deck(3), intoGroup: inner)
        _ = stack.update(id: outer) { $0.opacity = 0.5 }
        _ = stack.update(id: inner) { $0.opacity = 0.5 }

        var time: CFTimeInterval = 1
        func frame() throws -> Pixels {
            time += 1.0 / 60
            return try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: blue],
                                             stack: stack, time: time)).output
        }
        for _ in 0..<5 { _ = try frame() }
        XCTAssertEqual(compositor.canvasDepthCount, 3, "depths in use are kept")
        XCTAssertEqual(compositor.allocatedCanvasDepthCount, 3)

        XCTAssertTrue(stack.remove(id: outer, deleteChildren: false))
        XCTAssertTrue(stack.remove(id: inner, deleteChildren: false))
        _ = try frame()
        _ = try frame()
        XCTAssertEqual(compositor.canvasDepthCount, 3, "kept until idle for the limit")
        let last = try frame()
        XCTAssertEqual(compositor.canvasDepthCount, 1, "deep canvases are freed")
        assertPixel(last[1, 1], Self.blueBGRA)
    }

    func testCanvasAllocationFailureDropsTheFrameAndRecovers() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let compositor = renderer.layerCompositorForTesting

        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device))
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Blue", source: .deck(3))

        compositor.failsAllocationForTesting = true
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: blue], stack: stack),
                     "a frame missing a canvas is dropped, not shown with the layer missing")
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: blue], stack: stack, time: 2))
        XCTAssertEqual(compositor.allocationFailureCount, 2)

        compositor.failsAllocationForTesting = false
        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: blue],
                                                  stack: stack, time: 3)).output
        assertPixel(recovered[1, 1], Self.blueBGRA)
    }
}

// MARK: - Round 2 Track A Regression Tests

extension MasterLayersTests {
    private static func permutations(_ items: [Int]) -> [[Int]] {
        guard items.count > 1 else { return [items] }
        return items.indices.flatMap { idx -> [[Int]] in
            var rest = items
            let head = rest.remove(at: idx)
            return permutations(rest).map { [head] + $0 }
        }
    }

    /// Ids of the deck layers in `list`, top to bottom.
    private func deckLayerOrder(in list: [MasterLayerNode]) -> [UUID] {
        list.compactMap { node in
            if case .regular(let layer) = node, layer.source.deckNumber != nil { return layer.id }
            return nil
        }
    }

    /// AppKit closes the deck windows after the save at quit, and each deck unregisters. A and B
    /// and the deck layers must stay as saved, or the next launch comes back with A/B None.
    @MainActor
    func testDecksUnregisteringWhileQuittingKeepSavedABAndLayers() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        defer { AppTermination.hasBegun = false }
        let decks = makeDecks(2)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        vm.setLayersModeEnabled(true)
        XCTAssertEqual(vm.deckA, 1)
        XCTAssertEqual(vm.deckB, 2)
        vm.savePersistentState()
        let savedStack = try loadSavedStack()

        AppTermination.begin()
        PlaylistViewModel.shared.activeDecks = [:]

        XCTAssertEqual(UserDefaults.standard.integer(forKey: "masterOutputDeckA"), 1)
        XCTAssertEqual(UserDefaults.standard.integer(forKey: "masterOutputDeckB"), 2)
        XCTAssertEqual(try loadSavedStack(), savedStack)
        withExtendedLifetime(vm) {}
    }

    // H-R1: A and B saved as None stay None after a relaunch; nothing saved yet still means decks 1 and 2.
    @MainActor
    func testRound2ABSavedAsNoneStaysNoneAcrossRelaunch() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(2)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        vm.setLayersModeEnabled(true)
        vm.setDeckA(nil)
        vm.setDeckB(nil)
        XCTAssertEqual(vm.layerStack.nodes.map(\.displayName), ["A-B Mix", "Deck 1", "Deck 2"])
        vm.savePersistentState()

        // Relaunch: decks reopen one by one inside the initial restore.
        PlaylistViewModel.shared.activeDecks = [:]
        let relaunched = MasterOutputViewModel()
        relaunched.beginInitialDeckRestore()
        PlaylistViewModel.shared.activeDecks = decks.filter { $0.key == 1 }
        PlaylistViewModel.shared.activeDecks = decks
        relaunched.finishInitialDeckRestore()
        XCTAssertNil(relaunched.deckA)
        XCTAssertNil(relaunched.deckB)
        XCTAssertEqual(relaunched.layerStack.nodes.map(\.displayName), ["A-B Mix", "Deck 1", "Deck 2"])
        XCTAssertEqual(try loadSavedStack().nodes.map(\.displayName), ["A-B Mix", "Deck 1", "Deck 2"])

        // Nothing saved yet: the defaults, decks 1 and 2.
        UserDefaults.standard.removeObject(forKey: "masterOutputDeckA")
        UserDefaults.standard.removeObject(forKey: "masterOutputDeckB")
        PlaylistViewModel.shared.activeDecks = [:]
        let fresh = MasterOutputViewModel()
        PlaylistViewModel.shared.activeDecks = decks
        XCTAssertEqual(fresh.deckA, 1)
        XCTAssertEqual(fresh.deckB, 2)
    }

    // H-R2: two adjacent layers entering A/B one after the other come back in their order,
    // whichever returns first, and across a relaunch.
    @MainActor
    func testRound2SequentialABRoundTripKeepsAdjacentLayerOrder() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(4)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        vm.setLayersModeEnabled(true)
        let ab = vm.layerStack.nodes.first(where: \.isABMixer)!.id
        let d3 = try XCTUnwrap(deckLayerID(3, in: vm.layerStack))
        let d4 = try XCTUnwrap(deckLayerID(4, in: vm.layerStack))
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])
        // Decks 1 and 2 get layers of their own while they are out of A/B; only AB, 3 and 4 matter.
        func order(_ stack: MasterLayerStack) -> [UUID] {
            stack.nodes.map(\.id).filter { [ab, d3, d4].contains($0) }
        }

        // In order.
        vm.setDeckA(3)
        vm.setDeckB(4)
        XCTAssertEqual(order(vm.layerStack), [ab])
        vm.setDeckA(1)
        XCTAssertEqual(order(vm.layerStack), [ab, d3])
        vm.setDeckB(2)
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])

        // Reverse return: B first.
        vm.setDeckA(3)
        vm.setDeckB(4)
        vm.setDeckB(2)
        XCTAssertEqual(order(vm.layerStack), [ab, d4])
        vm.setDeckA(1)
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])

        // Reverse removal, then a relaunch while both are out.
        vm.setDeckB(4)
        vm.setDeckA(3)
        let relaunched = MasterOutputViewModel()
        XCTAssertEqual(order(relaunched.layerStack), [ab])
        relaunched.setDeckA(1)
        relaunched.setDeckB(2)
        XCTAssertEqual(relaunched.layerStack.nodes.map(\.id), [ab, d3, d4])
        XCTAssertEqual(try loadSavedStack().nodes.map(\.id), [ab, d3, d4])
    }

    // H-R2: three adjacent layers, at the top level or in a group, with or without a layer below
    // them and with or without a save/load while they are out, keep their order for every
    // removal order and every return order (one by one or all at once).
    func testRound2AdjacentLayersKeepOrderForEveryRemovalAndReturnOrder() throws {
        let decks = [3, 4, 5]
        let returnOrders = Self.permutations(decks).map { $0.map { [$0] } } + [[decks]]
        for grouped in [false, true] {
            for trailing in [false, true] {
                for codable in [false, true] {
                    for removal in Self.permutations(decks) {
                        for returns in returnOrders {
                            let context = "grouped \(grouped) trailing \(trailing) codable \(codable) "
                                + "removal \(removal) returns \(returns)"
                            try checkAdjacentRoundTrip(
                                grouped: grouped, trailing: trailing, codable: codable,
                                removal: removal, returns: returns, context: context
                            )
                        }
                    }
                }
            }
        }
    }

    private func checkAdjacentRoundTrip(
        grouped: Bool,
        trailing: Bool,
        codable: Bool,
        removal: [Int],
        returns: [[Int]],
        context: String
    ) throws {
        var stack = MasterLayerStack(isEnabled: true)
        let ab = stack.nodes[0].id
        let groupID = grouped ? stack.addGroupLayer(name: "Group") : nil
        var ids: [Int: UUID] = [:]
        for deck in [3, 4, 5] + (trailing ? [6] : []) {
            ids[deck] = stack.addRegularLayer(name: "Deck \(deck)", source: .deck(deck), intoGroup: groupID)
        }
        let open = [3, 4, 5] + (trailing ? [6] : [])
        let expected = open.map { ids[$0]! }

        func layerList() -> [MasterLayerNode] {
            guard let groupID else { return stack.nodes }
            return group(groupID, in: stack)?.children ?? []
        }
        XCTAssertEqual(deckLayerOrder(in: layerList()), expected, context)

        var inAB = Set<Int>()
        for deck in removal {
            inAB.insert(deck)
            stack.syncDecks(openDecks: open, abDecks: inAB)
        }
        XCTAssertEqual(deckLayerOrder(in: layerList()), trailing ? [ids[6]!] : [], context)
        if codable {
            stack = try JSONDecoder().decode(MasterLayerStack.self, from: JSONEncoder().encode(stack))
        }

        for step in returns {
            inAB.subtract(step)
            stack.syncDecks(openDecks: open, abDecks: inAB)
            // Whatever is back already sits in the original relative order.
            let back = expected.filter { id in stack.node(for: id) != nil }
            XCTAssertEqual(deckLayerOrder(in: layerList()), back, "\(context) after \(step)")
        }
        XCTAssertEqual(deckLayerOrder(in: layerList()), expected, context)
        if grouped {
            XCTAssertEqual(stack.nodes.map(\.id), [ab, groupID!], context)
        } else {
            XCTAssertEqual(stack.nodes.map(\.id), [ab] + expected, context)
        }
        XCTAssertTrue(stack.rememberedDeckLayers.isEmpty, context)
    }

    // H-R2: a layer moved away while its neighbour is out does not get pulled back next to it.
    func testRound2MovedLayerDoesNotAnchorToRememberedNeighbour() {
        var stack = MasterLayerStack(isEnabled: true)
        let ab = stack.nodes[0].id
        let d3 = stack.addRegularLayer(name: "Deck 3", source: .deck(3))
        let d4 = stack.addRegularLayer(name: "Deck 4", source: .deck(4))
        let d5 = stack.addRegularLayer(name: "Deck 5", source: .deck(5))
        stack.syncDecks(openDecks: [3, 4, 5], abDecks: [3])
        // Deck 4 moves to the top, away from where Deck 3 left; then it leaves too.
        XCTAssertTrue(stack.move(id: d4, destination: .before(ab)))
        stack.syncDecks(openDecks: [3, 4, 5], abDecks: [3, 4])
        stack.syncDecks(openDecks: [3, 4, 5], abDecks: [4])
        XCTAssertEqual(stack.nodes.map(\.id), [ab, d3, d5])
        stack.syncDecks(openDecks: [3, 4, 5], abDecks: [])
        XCTAssertEqual(stack.nodes.map(\.id), [d4, ab, d3, d5])
    }

    // L-R1: a layer added while the initial restore held the save back is saved when it finishes,
    // even though the last sync changes nothing more.
    @MainActor
    func testRound2LayerAddedDuringInitialRestoreIsSavedWhenItFinishes() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        try saveStack(MasterLayerStack(isEnabled: true))
        let decks = makeDecks(3)
        defer { cleanup(decks) }

        let vm = MasterOutputViewModel()
        vm.beginInitialDeckRestore()
        for count in 1...3 {
            PlaylistViewModel.shared.activeDecks = decks.filter { $0.key <= count }
        }
        XCTAssertEqual(vm.layerStack.nodes.map(\.displayName), ["A-B Mix", "Deck 3"])
        XCTAssertEqual(try loadSavedStack().nodes.map(\.displayName), ["A-B Mix"], "held back during the restore")
        vm.finishInitialDeckRestore()
        XCTAssertEqual(try loadSavedStack().nodes.map(\.displayName), ["A-B Mix", "Deck 3"])
        XCTAssertEqual(try loadSavedStack(), vm.layerStack)
    }
}

// MARK: - Round 2 Track B Regression Tests

extension MasterLayersTests {
    /// A BGRA pixel buffer whose pixel at (x, y), y down, is `color(x, y)`.
    private func roundTwoPixelBuffer(width: Int = 4, height: Int = 4,
                                     _ color: (Int, Int) -> [UInt8]) throws -> CVPixelBuffer {
        var pb: CVPixelBuffer?
        let attributes: [CFString: Any] = [kCVPixelBufferMetalCompatibilityKey: true,
                                           kCVPixelBufferIOSurfacePropertiesKey: [:]]
        CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_32BGRA, attributes as CFDictionary, &pb)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let base = try XCTUnwrap(CVPixelBufferGetBaseAddress(buffer))
        for y in 0..<height {
            let row = (base + y * CVPixelBufferGetBytesPerRow(buffer)).assumingMemoryBound(to: UInt8.self)
            for x in 0..<width {
                let pixel = color(x, y)
                for c in 0..<4 { row[x * 4 + c] = pixel[c] }
            }
        }
        return buffer
    }

    private func roundTwoAssertSame(_ actual: Pixels, _ expected: Pixels, _ message: String,
                                    file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(actual.width, expected.width, message, file: file, line: line)
        XCTAssertEqual(actual.height, expected.height, message, file: file, line: line)
        guard actual.width == expected.width, actual.height == expected.height else { return }
        // Reports the first pixel that differs.
        for y in 0..<actual.height {
            for x in 0..<actual.width where zip(actual[x, y], expected[x, y]).contains(where: { abs(Int($0) - Int($1)) > 1 }) {
                XCTFail("\(message) at (\(x), \(y)): \(actual[x, y]) vs \(expected[x, y])", file: file, line: line)
                return
            }
        }
    }

    /// Encodes the deck view's (opaque) result for `frame` and reads it back.
    private func roundTwoDeckView(_ frame: Frame, at time: TimeInterval) throws -> Pixels {
        let queue = try XCTUnwrap(MetalRenderer.deckCommandQueue)
        let cb = try XCTUnwrap(queue.makeCommandBuffer())
        let result = try XCTUnwrap(DeckFXOutput.encode(frame, at: time, into: cb).0)
        let copy = try sharedCopy(of: result.texture, in: cb)
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(cb.status, .completed)
        return pixels(of: copy)
    }

    // MARK: H-R3 — a dropped frame does not leave a still's canvas key ahead of its pixels

    func testDroppedFrameDoesNotFreezeTheOldStillOnTheABLayer() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let compositor = renderer.layerCompositorForTesting

        let redOwner = NSObject(), greenOwner = NSObject()
        let red = stillFrame(try columnsPixelBuffer(left: Self.redBGRA, right: Self.redBGRA), owner: redOwner)
        let green = stillFrame(try columnsPixelBuffer(left: Self.greenBGRA, right: Self.greenBGRA), owner: greenOwner)
        let stack = MasterLayerStack(isEnabled: true)

        let first = try XCTUnwrap(renderFrame(renderer, session: session, frameA: red, stack: stack,
                                              width: 6, height: 4, time: 1)).output
        assertPixel(first[3, 1], Self.redBGRA)

        // The green still's canvas is encoded, then the A-B layer cannot be
        // allocated: the buffer is never committed.
        compositor.failsAllocationForTesting = true
        XCTAssertNil(try renderFrame(renderer, session: session, frameA: green, stack: stack,
                                     width: 6, height: 4, time: 2))
        compositor.failsAllocationForTesting = false

        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, frameA: green, stack: stack,
                                                  width: 6, height: 4, time: 3)).output
        assertPixel(recovered[3, 1], Self.greenBGRA, "the new still shows, not the one before the dropped frame")
    }

    func testDroppedFrameDoesNotFreezeTheOldStillOnARegularLayer() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let compositor = renderer.layerCompositorForTesting

        let redOwner = NSObject(), greenOwner = NSObject()
        let red = stillFrame(try columnsPixelBuffer(left: Self.redBGRA, right: Self.redBGRA), owner: redOwner)
        let green = stillFrame(try columnsPixelBuffer(left: Self.greenBGRA, right: Self.greenBGRA), owner: greenOwner)
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Still", source: .deck(3))

        let first = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: red], stack: stack,
                                              width: 6, height: 4, time: 1)).output
        assertPixel(first[3, 1], Self.redBGRA)

        compositor.failsAllocationForTesting = true
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: green], stack: stack,
                                     width: 6, height: 4, time: 2))
        compositor.failsAllocationForTesting = false

        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: green], stack: stack,
                                                  width: 6, height: 4, time: 3)).output
        assertPixel(recovered[3, 1], Self.greenBGRA, "the new still shows, not the one before the dropped frame")
    }

    // MARK: M-R1 — the alpha lane's Strobe follows the deck's clock and bypass

    func testAlphaLaneStrobeKeepsTheDeckViewPhase() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        // Strobe at 8 Hz: a flash for 1/16 s, then 1/16 s of the input.
        let fx = try deckFX(FXChain([FXInstance(.strobe)]))
        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device), fx: fx)
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Strobe", source: .deck(3))

        // The deck view starts the Strobe before Layers is turned on.
        assertPixel(try roundTwoDeckView(blue, at: 5)[1, 1], Self.whiteBGRA, "deck view: first frame flashes")
        XCTAssertFalse(fx.hasAlphaLane)

        let gap = 5 + 1.0 / 16
        let layered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: blue],
                                                stack: stack, time: gap)).output
        XCTAssertTrue(fx.hasAlphaLane)
        let deckView = try roundTwoDeckView(blue, at: gap)
        assertPixel(deckView[1, 1], Self.blueBGRA, "deck view: the gap")
        assertPixel(layered[1, 1], deckView[1, 1], "Layers keeps the deck view's Strobe phase")

        let next = 5 + 2.0 / 16
        let layeredNext = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: blue],
                                                    stack: stack, time: next)).output
        assertPixel(layeredNext[1, 1], Self.whiteBGRA, "both flash on the next cycle")
        assertPixel(try roundTwoDeckView(blue, at: next)[1, 1], Self.whiteBGRA)
    }

    func testAlphaLaneStrobeRestartsAfterBypassWhileLayersDrewNothing() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        // A still with an Invert first: unchanged frames reuse the result, so
        // nothing but the edit tells the lane about the bypass.
        var strobe = FXInstance(.strobe)
        let invert = FXInstance(.invert)
        let fx = try deckFX(FXChain([invert, strobe]))
        let red = syphonFrame(try solidTexture(Self.redBGRA, on: renderer.device), fx: fx)
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Invert + Strobe", source: .deck(3))

        let first = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: red],
                                              stack: stack, time: 1)).output
        assertPixel(first[1, 1], Self.whiteBGRA, "Layers: first frame flashes")

        // Strobe off while only the deck view draws, then on again.
        strobe.enabled = false
        fx.setChain(FXChain([invert, strobe]))
        assertPixel(try roundTwoDeckView(red, at: 2)[1, 1], Self.cyanBGRA, "deck view: bypassed")
        strobe.enabled = true
        fx.setChain(FXChain([invert, strobe]))

        // The clock started at 1 would be in its gap here.
        let back = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: red],
                                             stack: stack, time: 3 + 1.0 / 16)).output
        assertPixel(back[1, 1], Self.whiteBGRA, "Layers: the first frame after the bypass flashes")
        assertPixel(try roundTwoDeckView(red, at: 3 + 1.0 / 16)[1, 1], Self.whiteBGRA, "deck view agrees")
    }

    // MARK: M-R2 — decks reading each other give Layers and readers the same frames

    func testDecksReadingEachOtherMatchBetweenLayersAndOpaquePaths() throws {
        _ = try renderer()
        let white: [UInt8] = [255, 255, 255, 255]
        let dark: [UInt8] = [20, 20, 20, 255]
        let teal: [UInt8] = [100, 80, 40, 255]
        // Moves the picture up by half its height where the other deck is white.
        func displace(from deck: Int) -> FXChain {
            FXChain([FXInstance(.displace, parameters: [
                "source": .dropdown("Deck \(deck)"), "amount": .slider(0.5), "angle": .slider(90),
            ])])
        }
        let pixels1 = try roundTwoPixelBuffer(width: 8, height: 4) { _, y in y < 2 ? white : dark }
        let pixels2 = try roundTwoPixelBuffer(width: 8, height: 4) { _, y in y < 2 ? teal : white }
        let owner = NSObject()

        struct Step {
            let deck1: Pixels
            let picture1: Pixels
            let picture2: Pixels
        }
        /// Deck 1 is the root, Master's chain reads both decks, and Deck 2
        /// is drawn only for its readers.
        func run(preservingAlpha: Bool) throws -> [Step] {
            let deck1 = try deckFX(displace(from: 2))
            let deck2 = try deckFX(displace(from: 1))
            let frame1 = stillFrame(pixels1, owner: owner, fx: deck1)
            let frame2 = Frame(pixelBuffer: pixels2, renderState: .identity, sourceID: nil, fxOutput: deck2)
            deck1.frameSource = { _ in frame1 }
            deck2.frameSource = { _ in frame2 }
            DeckFXOutput.register(deck1, as: 1)
            DeckFXOutput.register(deck2, as: 2)
            defer {
                DeckFXOutput.register(deck1, as: nil)
                DeckFXOutput.register(deck2, as: nil)
                // Each frame source holds its deck through its frame.
                deck1.frameSource = nil
                deck2.frameSource = nil
            }
            let queue = try XCTUnwrap(MetalRenderer.deckCommandQueue)
            var steps: [Step] = []
            for time in [1.0, 2.0, 3.0, 4.0] {
                let cb = try XCTUnwrap(queue.makeCommandBuffer())
                let (results, pictures) = DeckFXOutput.encode(frames: [frame1], reading: 1 << 1 | 1 << 2, at: time,
                                                              into: cb, preservingAlpha: preservingAlpha)
                let result = try XCTUnwrap(results[ObjectIdentifier(deck1)])
                let copies = try [result.texture, XCTUnwrap(pictures[1]), XCTUnwrap(pictures[2])]
                    .map { try sharedCopy(of: $0, in: cb) }
                if cb.status == .notEnqueued { cb.enqueue() }
                cb.commit()
                cb.waitUntilCompleted()
                XCTAssertEqual(cb.status, .completed)
                steps.append(Step(deck1: pixels(of: copies[0]), picture1: pixels(of: copies[1]),
                                  picture2: pixels(of: copies[2])))
            }
            XCTAssertEqual(deck1.hasAlphaLane, preservingAlpha)
            return steps
        }

        let layered = try run(preservingAlpha: true)
        let opaque = try run(preservingAlpha: false)
        for (index, (layers, plain)) in zip(layered, opaque).enumerated() {
            roundTwoAssertSame(layers.deck1, layers.picture1,
                               "frame \(index): Layers' Deck 1 and the picture its readers get")
            roundTwoAssertSame(layers.deck1, plain.deck1, "frame \(index): Deck 1 with and without Layers")
            roundTwoAssertSame(layers.picture2, plain.picture2, "frame \(index): Deck 2 with and without Layers")
        }
        // The loop moves: the first frame shifts nothing on Deck 1.
        assertPixel(opaque[0].deck1[4, 0], white)
        assertPixel(opaque[1].deck1[4, 0], dark)
    }

    // MARK: M-R3 — an unused alpha lane is released while the chain keeps its steps

    func testIdleAlphaLaneIsReleasedWhileTheChainKeepsItsSteps() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let fx = try deckFX(FXChain([FXInstance(.invert)]))
        let syphon = syphonFrame(try columnsTexture(left: Self.clearBGRA, right: Self.redBGRA,
                                                    on: renderer.device), fx: fx)
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Inverted Syphon", source: .deck(3))

        _ = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: syphon], stack: stack, time: 1))
        XCTAssertTrue(fx.hasAlphaLane)
        XCTAssertTrue(fx.isReleaseScheduled, "a lane checks for its idle release on its own")

        fx.releaseIdleTextures(at: 20)
        XCTAssertTrue(fx.hasAlphaLane, "used 19 s ago")
        XCTAssertTrue(fx.isReleaseScheduled, "checks again when its time is up")

        fx.releaseIdleTextures(at: 40)
        XCTAssertFalse(fx.hasAlphaLane, "unused for over FXProcessor.idleRelease")
        XCTAssertFalse(fx.isReleaseScheduled)

        // The deck keeps its chain: Layers makes a new lane when it shows again.
        let again = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: syphon],
                                              stack: stack, time: 41)).output
        assertPixel(again[3, 1], Self.cyanBGRA)
        XCTAssertTrue(fx.hasAlphaLane)
    }

    // MARK: M-R4 — a deck picture that cannot be converted drops the Layers frame

    func testInputConversionFailureDropsTheLayersFrameInsteadOfDrawingBlack() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let compositor = renderer.layerCompositorForTesting

        let video = Frame(pixelBuffer: try columnsPixelBuffer(left: Self.redBGRA, right: Self.redBGRA),
                          renderState: .identity, sourceID: nil)
        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device))
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Video", source: .deck(3))
        _ = stack.addRegularLayer(name: "Blue BG", source: .deck(4))

        let shown = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: video, 4: blue],
                                              stack: stack, time: 1)).output
        assertPixel(shown[1, 1], Self.redBGRA)

        renderer.failsInputConversionForTesting = true
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: video, 4: blue],
                                     stack: stack, time: 2),
                     "a regular layer whose frame cannot be converted drops the frame")
        XCTAssertEqual(compositor.allocationFailureCount, 1)

        // The A-B layer too.
        var abStack = MasterLayerStack(isEnabled: true)
        _ = abStack.addRegularLayer(name: "Blue BG", source: .deck(4))
        XCTAssertNil(try renderFrame(renderer, session: session, frameA: video, layerFrames: [4: blue],
                                     stack: abStack, time: 3))
        XCTAssertEqual(compositor.allocationFailureCount, 2)

        // Layers OFF keeps its black fallback.
        abStack.isEnabled = false
        let off = try XCTUnwrap(renderFrame(renderer, session: session, frameA: video, stack: abStack, time: 4)).output
        assertPixel(off[1, 1], Self.blackBGRA, accuracy: 0, "Layers OFF")

        renderer.failsInputConversionForTesting = false
        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: video, 4: blue],
                                                  stack: stack, time: 5)).output
        assertPixel(recovered[1, 1], Self.redBGRA)
    }
}

// MARK: - Round 3 Track B Regression Tests

extension MasterLayersTests {
    private static let roundThreeWhite: [UInt8] = [255, 255, 255, 255]
    private static let roundThreeDark: [UInt8] = [20, 20, 20, 255]
    private static let roundThreeTeal: [UInt8] = [100, 80, 40, 255]

    /// Moves the picture up by half its height where `deck` is white.
    private func roundThreeDisplace(from deck: Int) -> FXChain {
        FXChain([FXInstance(.displace, parameters: [
            "source": .dropdown("Deck \(deck)"), "amount": .slider(0.5), "angle": .slider(90),
        ])])
    }

    /// Two decks that displace each other, registered as Deck 1 and Deck 2
    /// with their frame sources. `cleanup` undoes all of it.
    private struct RoundThreeLoop {
        let deck1: DeckFXOutput
        let deck2: DeckFXOutput
        let frame1: Frame
        let frame2: Frame

        func cleanup() {
            DeckFXOutput.register(deck1, as: nil)
            DeckFXOutput.register(deck2, as: nil)
            deck1.frameSource = nil
            deck2.frameSource = nil
        }
    }

    /// Deck 1 is white over dark, Deck 2 teal over white. `still1` and
    /// `still2` make a deck a still, which Layers draws on its alpha lane.
    private func roundThreeLoop(still1: Bool, still2: Bool, owner: AnyObject) throws -> RoundThreeLoop {
        let pixels1 = try roundTwoPixelBuffer(width: 8, height: 4) { _, y in
            y < 2 ? Self.roundThreeWhite : Self.roundThreeDark
        }
        let pixels2 = try roundTwoPixelBuffer(width: 8, height: 4) { _, y in
            y < 2 ? Self.roundThreeTeal : Self.roundThreeWhite
        }
        let deck1 = try deckFX(roundThreeDisplace(from: 2))
        let deck2 = try deckFX(roundThreeDisplace(from: 1))
        let frame1 = still1 ? stillFrame(pixels1, owner: owner, fx: deck1)
            : Frame(pixelBuffer: pixels1, renderState: .identity, sourceID: nil, fxOutput: deck1)
        let frame2 = still2 ? stillFrame(pixels2, owner: owner, fx: deck2)
            : Frame(pixelBuffer: pixels2, renderState: .identity, sourceID: nil, fxOutput: deck2)
        deck1.frameSource = { _ in frame1 }
        deck2.frameSource = { _ in frame2 }
        DeckFXOutput.register(deck1, as: 1)
        DeckFXOutput.register(deck2, as: 2)
        return RoundThreeLoop(deck1: deck1, deck2: deck2, frame1: frame1, frame2: frame2)
    }

    /// 60 Hz display-link times.
    private static func roundThreeTimes(_ count: Int) -> [TimeInterval] {
        (0..<count).map { 10 + Double($0) / 60 }
    }

    /// Encodes `frames` with `DeckFXOutput.encode(frames:...)`, then reads
    /// back each requested result and Master picture in the same buffer.
    private func roundThreeEncode(
        _ frames: [Frame], reading: UInt64, at time: TimeInterval, preservingAlpha: Bool,
        results wanted: [DeckFXOutput], pictures wantedPictures: [Int]
    ) throws -> (results: [Pixels], pictures: [Pixels]) {
        let queue = try XCTUnwrap(MetalRenderer.deckCommandQueue)
        let cb = try XCTUnwrap(queue.makeCommandBuffer())
        let (results, pictures) = DeckFXOutput.encode(frames: frames, reading: reading, at: time, into: cb,
                                                      preservingAlpha: preservingAlpha)
        let resultCopies = try wanted.map {
            try sharedCopy(of: XCTUnwrap(results[ObjectIdentifier($0)], "a result at \(time)").texture, in: cb)
        }
        let pictureCopies = try wantedPictures.map {
            try sharedCopy(of: XCTUnwrap(pictures[$0], "Deck \($0)'s picture at \(time)"), in: cb)
        }
        if cb.status == .notEnqueued { cb.enqueue() }
        cb.commit()
        cb.waitUntilCompleted()
        XCTAssertEqual(cb.status, .completed)
        return (resultCopies.map(pixels(of:)), pictureCopies.map(pixels(of:)))
    }

    // MARK: M-R3-2 — a deck on its alpha lane keeps its picture current for a loop

    func testLoopAdvancesForALayersStillWhenNothingElseReadsIt() throws {
        _ = try renderer()
        let owner = NSObject()
        let times = Self.roundThreeTimes(6)
        /// Deck 1 (a still) is the only deck shown, Master's chain reads no
        /// deck, and Deck 2 is drawn only for Deck 1.
        func run(preservingAlpha: Bool) throws -> [Pixels] {
            let loop = try roundThreeLoop(still1: true, still2: false, owner: owner)
            defer { loop.cleanup() }
            let shown = try times.map { time in
                try roundThreeEncode([loop.frame1], reading: 0, at: time, preservingAlpha: preservingAlpha,
                                     results: [loop.deck1], pictures: []).results[0]
            }
            XCTAssertEqual(loop.deck1.hasAlphaLane, preservingAlpha)
            return shown
        }

        let layered = try run(preservingAlpha: true)
        let opaque = try run(preservingAlpha: false)
        for (index, (layers, plain)) in zip(layered, opaque).enumerated() {
            roundTwoAssertSame(layers, plain, "frame \(index): Deck 1 in Layers and on the deck view")
        }
        // The loop moves: Deck 2 reads Deck 1 from the second frame on.
        assertPixel(opaque[0][4, 0], Self.roundThreeWhite)
        assertPixel(opaque[1][4, 0], Self.roundThreeDark)
        assertPixel(layered[1][4, 0], Self.roundThreeDark, "Layers follows the loop")
    }

    // MARK: M-R3-3 — a lane in a loop reads its pictures before they are overwritten

    func testLaneOfADeckInALoopMatchesItsOpaquePictureEveryFrame() throws {
        _ = try renderer()
        let owner = NSObject()
        let times = Self.roundThreeTimes(4)
        // Either deck may come first among the roots.
        for stillFirst in [false, true] {
            struct Step {
                let deck1: Pixels
                let deck2: Pixels
                let picture1: Pixels
                let picture2: Pixels
            }
            /// Deck 1 (video) and Deck 2 (a still) are both shown, and
            /// Master's chain reads both, for their opaque pictures.
            func run(preservingAlpha: Bool) throws -> [Step] {
                let loop = try roundThreeLoop(still1: false, still2: true, owner: owner)
                defer { loop.cleanup() }
                let frames = stillFirst ? [loop.frame2, loop.frame1] : [loop.frame1, loop.frame2]
                let steps = try times.map { time in
                    let encoded = try roundThreeEncode(frames, reading: 1 << 1 | 1 << 2, at: time,
                                                       preservingAlpha: preservingAlpha,
                                                       results: [loop.deck1, loop.deck2], pictures: [1, 2])
                    return Step(deck1: encoded.results[0], deck2: encoded.results[1],
                                picture1: encoded.pictures[0], picture2: encoded.pictures[1])
                }
                XCTAssertFalse(loop.deck1.hasAlphaLane)
                XCTAssertEqual(loop.deck2.hasAlphaLane, preservingAlpha)
                return steps
            }

            let layered = try run(preservingAlpha: true)
            let opaque = try run(preservingAlpha: false)
            let order = stillFirst ? "still first" : "video first"
            for (index, (layers, plain)) in zip(layered, opaque).enumerated() {
                roundTwoAssertSame(layers.deck2, layers.picture2,
                                   "\(order), frame \(index): Deck 2's lane and its opaque picture")
                roundTwoAssertSame(layers.deck2, plain.deck2, "\(order), frame \(index): Deck 2 with and without Layers")
                roundTwoAssertSame(layers.deck1, plain.deck1, "\(order), frame \(index): Deck 1 with and without Layers")
                roundTwoAssertSame(layers.picture1, plain.picture1,
                                   "\(order), frame \(index): Deck 1's picture with and without Layers")
            }
            // The loop moves, or the frames would match without it.
            XCTAssertTrue(opaque.dropFirst().contains { $0.deck2.bytes != opaque[0].deck2.bytes },
                          "\(order): Deck 2 moves with the loop")
        }
    }

    // MARK: M-R3-4 — a pass Metal gives no encoder for drops the frame

    /// A full-range NV12 frame of one gray.
    private func roundThreeNV12(luma: UInt8, width: Int = 4, height: Int = 4) throws -> CVPixelBuffer {
        let attributes: [CFString: Any] = [kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
                                           kCVPixelBufferMetalCompatibilityKey: true]
        var pb: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(nil, width, height, kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                                           attributes as CFDictionary, &pb), kCVReturnSuccess)
        let buffer = try XCTUnwrap(pb)
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        for plane in 0..<2 {
            let base = try XCTUnwrap(CVPixelBufferGetBaseAddressOfPlane(buffer, plane))
            let bytes = CVPixelBufferGetBytesPerRowOfPlane(buffer, plane) * CVPixelBufferGetHeightOfPlane(buffer, plane)
            memset(base, plane == 0 ? Int32(luma) : 128, bytes)
        }
        return buffer
    }

    func testEncoderFailureOnNV12ConversionDropsTheFrameInsteadOfShowingTheLastOne() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let compositor = renderer.layerCompositorForTesting

        let light = Frame(pixelBuffer: try roundThreeNV12(luma: 235), renderState: .identity, sourceID: nil)
        let dark = Frame(pixelBuffer: try roundThreeNV12(luma: 20), renderState: .identity, sourceID: nil)
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Video", source: .deck(3))

        let shown = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: light],
                                              stack: stack, time: 1)).output
        XCTAssertGreaterThan(shown[1, 1][1], 200)

        renderer.failingEncoderPassesForTesting = [.conversion]
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: dark], stack: stack, time: 2),
                     "Layers drops the frame rather than show the last converted one")
        XCTAssertEqual(compositor.allocationFailureCount, 1)

        // Layers OFF shows the deck black, as for any frame it cannot convert.
        let off = MasterLayerStack(isEnabled: false)
        renderer.failingEncoderPassesForTesting = []
        let offShown = try XCTUnwrap(renderFrame(renderer, session: session, frameA: light, stack: off, time: 3)).output
        XCTAssertGreaterThan(offShown[1, 1][1], 200)
        renderer.failingEncoderPassesForTesting = [.conversion]
        let offFailed = try XCTUnwrap(renderFrame(renderer, session: session, frameA: dark, stack: off, time: 4)).output
        assertPixel(offFailed[1, 1], Self.blackBGRA, accuracy: 0, "Layers OFF: black, not the last frame")

        renderer.failingEncoderPassesForTesting = []
        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: dark],
                                                  stack: stack, time: 5)).output
        XCTAssertLessThan(recovered[1, 1][1], 60)
        XCTAssertEqual(recovered[1, 1][3], 255)
    }

    func testEncoderFailureOnAStillCanvasDropsTheFrameAndKeepsItsCacheKey() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let redOwner = NSObject(), greenOwner = NSObject()
        let red = stillFrame(try columnsPixelBuffer(left: Self.redBGRA, right: Self.redBGRA), owner: redOwner)
        let green = stillFrame(try columnsPixelBuffer(left: Self.greenBGRA, right: Self.greenBGRA), owner: greenOwner)
        var layers = MasterLayerStack(isEnabled: true)
        _ = layers.update(id: layers.nodes[0].id) { $0.enabled = false }
        _ = layers.addRegularLayer(name: "Still", source: .deck(3))
        let off = MasterLayerStack(isEnabled: false)

        // Layers ON, a regular layer.
        let first = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: red], stack: layers,
                                              width: 6, height: 4, time: 1)).output
        assertPixel(first[3, 1], Self.redBGRA)
        renderer.failingEncoderPassesForTesting = [.stillCanvas]
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: green], stack: layers,
                                     width: 6, height: 4, time: 2))
        renderer.failingEncoderPassesForTesting = []
        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: green],
                                                  stack: layers, width: 6, height: 4, time: 3)).output
        assertPixel(recovered[3, 1], Self.greenBGRA, "Layers: the new still shows once its canvas can be drawn")

        // Layers OFF, deck A.
        let offFirst = try XCTUnwrap(renderFrame(renderer, session: session, frameA: red, stack: off,
                                                 width: 6, height: 4, time: 4)).output
        assertPixel(offFirst[3, 1], Self.redBGRA)
        renderer.failingEncoderPassesForTesting = [.stillCanvas]
        XCTAssertNil(try renderFrame(renderer, session: session, frameA: green, stack: off,
                                     width: 6, height: 4, time: 5),
                     "Layers OFF drops the frame rather than show the old still")
        renderer.failingEncoderPassesForTesting = []
        let offRecovered = try XCTUnwrap(renderFrame(renderer, session: session, frameA: green, stack: off,
                                                     width: 6, height: 4, time: 6)).output
        assertPixel(offRecovered[3, 1], Self.greenBGRA, "Layers OFF: the new still shows once its canvas can be drawn")
    }

    func testEncoderFailureOnACompositePassDropsTheFrame() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }
        let compositor = renderer.layerCompositorForTesting

        let red = syphonFrame(try solidTexture(Self.redBGRA, on: renderer.device))
        let blue = syphonFrame(try solidTexture(Self.blueBGRA, on: renderer.device), id: 2)
        var layers = MasterLayerStack(isEnabled: true)
        _ = layers.update(id: layers.nodes[0].id) { $0.enabled = false }
        _ = layers.addRegularLayer(name: "Syphon", source: .deck(3))
        var abLayers = MasterLayerStack(isEnabled: true)
        _ = abLayers.addRegularLayer(name: "Syphon", source: .deck(3))
        let off = MasterLayerStack(isEnabled: false)

        let first = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: red], stack: layers,
                                              time: 1)).output
        assertPixel(first[1, 1], Self.redBGRA)

        renderer.failingEncoderPassesForTesting = [.composite]
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: blue], stack: layers, time: 2),
                     "Layers: a regular layer")
        XCTAssertEqual(compositor.allocationFailureCount, 1)
        XCTAssertNil(try renderFrame(renderer, session: session, frameA: blue, frameB: red, layerFrames: [3: red],
                                     crossfade: 0.5, stack: abLayers, time: 3),
                     "Layers: the A-B layer and its transition")
        XCTAssertEqual(compositor.allocationFailureCount, 2)
        XCTAssertNil(try renderFrame(renderer, session: session, frameA: blue, stack: off, time: 4), "Layers OFF")
        XCTAssertNil(try renderFrame(renderer, session: session, frameA: blue, frameB: red, crossfade: 0.5,
                                     stack: off, time: 5), "Layers OFF: a transition")

        renderer.failingEncoderPassesForTesting = []
        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: blue],
                                                  stack: layers, time: 6)).output
        assertPixel(recovered[1, 1], Self.blueBGRA)
        let offRecovered = try XCTUnwrap(renderFrame(renderer, session: session, frameA: blue, stack: off,
                                                     time: 7)).output
        assertPixel(offRecovered[1, 1], Self.blueBGRA)
    }

    // MARK: L-R3-1 — decks reading each other are freed once their frame sources go

    func testDecksReadingEachOtherAreFreedAfterCleanup() throws {
        _ = try renderer()
        let owner = NSObject()
        weak var weakDeck1: DeckFXOutput?
        weak var weakDeck2: DeckFXOutput?
        try autoreleasepool {
            let loop = try roundThreeLoop(still1: true, still2: false, owner: owner)
            weakDeck1 = loop.deck1
            weakDeck2 = loop.deck2
            for time in Self.roundThreeTimes(2) {
                _ = try roundThreeEncode([loop.frame1], reading: 1 << 1 | 1 << 2, at: time, preservingAlpha: true,
                                         results: [loop.deck1], pictures: [1, 2])
            }
            loop.cleanup()
        }
        XCTAssertNil(weakDeck1, "Deck 1 is freed with its frame source cleared")
        XCTAssertNil(weakDeck2, "Deck 2 is freed with its frame source cleared")
    }
}

// MARK: - Round 3 Track A Regression Tests

extension MasterLayersTests {
    /// Deterministic generator, so a failing random run can be replayed from its seed.
    private struct SplitMix64: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state &+= 0x9E37_79B9_7F4A_7C15
            var z = state
            z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
            z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
            return z ^ (z >> 31)
        }
    }

    // H-R3-1: A cycling 1 → 4 → 3 → 4 → 1 brings the layers back as A-B Mix → 3 → 4, in memory and saved.
    @MainActor
    func testRound3RepeatedABSwapsKeepLayerOrder() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(4)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        vm.setLayersModeEnabled(true)
        let ab = vm.layerStack.nodes.first(where: \.isABMixer)!.id
        let d3 = try XCTUnwrap(deckLayerID(3, in: vm.layerStack))
        let d4 = try XCTUnwrap(deckLayerID(4, in: vm.layerStack))
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])

        vm.setDeckA(4)
        XCTAssertEqual(vm.layerStack.nodes.map(\.displayName), ["A-B Mix", "Deck 3", "Deck 1"])
        vm.setDeckA(3)
        XCTAssertEqual(vm.layerStack.nodes.map(\.displayName), ["A-B Mix", "Deck 4", "Deck 1"])
        vm.setDeckA(4)
        XCTAssertEqual(vm.layerStack.nodes.map(\.displayName), ["A-B Mix", "Deck 3", "Deck 1"])
        vm.setDeckA(1)
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])
        XCTAssertEqual(vm.layerStack.nodes.map(\.displayName), ["A-B Mix", "Deck 3", "Deck 4"])

        let saved = try loadSavedStack()
        XCTAssertEqual(saved.nodes.map(\.id), [ab, d3, d4])
        XCTAssertEqual(saved, vm.layerStack)

        // The same again from the saved stack after a relaunch.
        let relaunched = MasterOutputViewModel()
        for deck in [4, 3, 4, 1] { relaunched.setDeckA(deck) }
        XCTAssertEqual(relaunched.layerStack.nodes.map(\.id), [ab, d3, d4])
        XCTAssertEqual(try loadSavedStack().nodes.map(\.id), [ab, d3, d4])
    }

    // H-R3-1: a layer moved while another is in A/B does not take that layer's slot with it.
    @MainActor
    func testRound3MovedLayerDoesNotCarryRememberedSlot() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let decks = makeDecks(4)
        defer { cleanup(decks) }
        PlaylistViewModel.shared.activeDecks = decks
        let vm = MasterOutputViewModel()
        vm.setLayersModeEnabled(true)
        let ab = vm.layerStack.nodes.first(where: \.isABMixer)!.id
        let d3 = try XCTUnwrap(deckLayerID(3, in: vm.layerStack))
        let d4 = try XCTUnwrap(deckLayerID(4, in: vm.layerStack))

        vm.setDeckA(4)
        let d1 = try XCTUnwrap(deckLayerID(1, in: vm.layerStack))
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d1])
        XCTAssertTrue(vm.moveLayer(id: d3, to: .before(ab)))
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [d3, ab, d1])
        vm.setDeckA(1)
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [d3, ab, d4])
        XCTAssertEqual(try loadSavedStack().nodes.map(\.id), [d3, ab, d4])

        // Same with a top-level index drop and a save/load while deck 4 is out.
        XCTAssertTrue(vm.moveLayer(id: d3, to: .after(ab)))
        XCTAssertEqual(vm.layerStack.nodes.map(\.id), [ab, d3, d4])
        vm.setDeckA(4)
        XCTAssertTrue(vm.moveLayer(id: d3, to: .topLevel(at: 0)))
        let relaunched = MasterOutputViewModel()
        XCTAssertEqual(relaunched.layerStack.nodes.map(\.id), [d3, ab, d1])
        relaunched.setDeckA(1)
        XCTAssertEqual(relaunched.layerStack.nodes.map(\.id), [d3, ab, d4])
    }

    // H-R3-1: random mixes of A/B changes (one side, both at once, A↔B swaps), layer and group
    // moves, collapses and save/load: the tree always shows the reference order — every layer
    // that is out keeps its slot, and a move changes only the moved layer's slot.
    func testRound3RandomABSwapsMovesAndCodableKeepSlots() throws {
        for seed in 1...150 {
            try runRandomSlotScenario(seed: UInt64(seed), steps: 60)
        }
    }

    /// The deck's layer anywhere in the tree, collapsed groups included.
    private func treeDeckLayerID(_ deck: Int, in list: [MasterLayerNode]) -> UUID? {
        for node in list {
            switch node {
            case .regular(let layer) where layer.source.deckNumber == deck:
                return layer.id
            case .group(let group):
                if let found = treeDeckLayerID(deck, in: group.children) { return found }
            default:
                break
            }
        }
        return nil
    }

    private func runRandomSlotScenario(seed: UInt64, steps: Int) throws {
        var rng = SplitMix64(state: seed)
        let open = [1, 2, 3, 4]
        var stack = MasterLayerStack(isEnabled: true)
        let ab = stack.nodes[0].id
        let groupID = stack.addGroupLayer(name: "Group")
        var abDecks: Set<Int> = [1, 2]
        stack.syncDecks(openDecks: open, abDecks: abDecks)

        var layerIDs: [Int: UUID] = [:]
        for deck in open { layerIDs[deck] = treeDeckLayerID(deck, in: stack.nodes) }
        // Reference: every parent's full order, layers that are out included.
        var reference: [UUID?: [UUID]] = [nil: [ab, groupID, layerIDs[3]!, layerIDs[4]!], groupID: []]
        var expanded = true

        func isOut(_ id: UUID) -> Bool {
            abDecks.contains { layerIDs[$0] == id }
        }
        func parentInReference(_ id: UUID) -> UUID?? {
            reference.first { $0.value.contains(id) }.map(\.key)
        }
        func check(_ context: String) {
            XCTAssertEqual(stack.nodes.map(\.id), reference[nil]!.filter { !isOut($0) }, context)
            let group = group(groupID, in: stack)
            XCTAssertEqual(group?.children.map(\.id), reference[groupID]!.filter { !isOut($0) }, context)
            XCTAssertEqual(group?.isExpanded, expanded, context)
            let out = Set(abDecks.filter { layerIDs[$0] != nil })
            XCTAssertEqual(Set(stack.rememberedDeckLayers.keys), out, context)
            for (deck, id) in layerIDs where !abDecks.contains(deck) {
                XCTAssertEqual(treeDeckLayerID(deck, in: stack.nodes), id, "\(context) deck \(deck) id")
            }
        }
        check("seed \(seed) start")

        for step in 0..<steps {
            let context = "seed \(seed) step \(step)"
            switch Int.random(in: 0..<10, using: &rng) {
            case 0..<4:
                // A/B change: one side, both at once, or A and B swapped (no change to the set).
                let choices: [Int?] = [nil, 1, 2, 3, 4]
                var a = abDecks.sorted().first
                var b = abDecks.count > 1 ? abDecks.sorted().last : nil
                switch Int.random(in: 0..<3, using: &rng) {
                case 0: a = choices.randomElement(using: &rng)!
                case 1:
                    a = choices.randomElement(using: &rng)!
                    b = choices.randomElement(using: &rng)!
                default: swap(&a, &b)
                }
                abDecks = Set([a, b].compactMap { $0 })
                stack.syncDecks(openDecks: open, abDecks: abDecks)
                // A deck leaving A/B for the first time gets a new layer at the bottom.
                for deck in open where layerIDs[deck] == nil && !abDecks.contains(deck) {
                    let id = try XCTUnwrap(treeDeckLayerID(deck, in: stack.nodes), context)
                    layerIDs[deck] = id
                    reference[nil]!.append(id)
                }
            case 4..<8:
                // Move a live layer, the A-B Mix or the group (in deterministic traversal order).
                let live = stack.flattenedRows().map(\.id) + group(groupID, in: stack)!.children.map(\.id)
                var seen: Set<UUID> = []
                let movable = live.filter { seen.insert($0).inserted }
                let source = movable.randomElement(using: &rng)!
                let targets = movable.filter { !stack.isSameOrDescendant($0, of: source) }
                var destinations: [MasterLayerStack.MoveDestination] = [.topLevel(at: 0)]
                if source != groupID { destinations.append(.intoGroup(groupID, at: nil)) }
                for target in targets {
                    destinations.append(.before(target))
                    destinations.append(.after(target))
                }
                let destination = destinations.randomElement(using: &rng)!
                XCTAssertTrue(stack.move(id: source, destination: destination), "\(context) \(destination)")
                let oldParent = try XCTUnwrap(parentInReference(source), context)
                reference[oldParent]!.removeAll { $0 == source }
                switch destination {
                case .before(let target):
                    let parent = try XCTUnwrap(parentInReference(target), context)
                    reference[parent]!.insert(source, at: reference[parent]!.firstIndex(of: target)!)
                case .after(let target):
                    let parent = try XCTUnwrap(parentInReference(target), context)
                    reference[parent]!.insert(source, at: reference[parent]!.firstIndex(of: target)! + 1)
                case .intoGroup:
                    reference[groupID]!.append(source)
                    expanded = true
                case .topLevel:
                    let first = reference[nil]!.firstIndex { !isOut($0) } ?? reference[nil]!.count
                    reference[nil]!.insert(source, at: first)
                }
            case 8:
                XCTAssertTrue(stack.toggleGroupExpanded(id: groupID), context)
                expanded.toggle()
            default:
                let decoded = try JSONDecoder().decode(MasterLayerStack.self, from: JSONEncoder().encode(stack))
                XCTAssertEqual(decoded, stack, context)
                stack = decoded
            }
            check(context)
        }

        // Everything back out of A/B: every layer in its reference place.
        abDecks = []
        stack.syncDecks(openDecks: open, abDecks: abDecks)
        for deck in open where layerIDs[deck] == nil {
            let id = try XCTUnwrap(treeDeckLayerID(deck, in: stack.nodes))
            layerIDs[deck] = id
            reference[nil]!.append(id)
        }
        check("seed \(seed) end")
        XCTAssertTrue(stack.slotOrders.isEmpty, "seed \(seed) end")
    }

    // H-R3-1: a stack saved before slot orders existed still decodes, and its remembered layers
    // come back next to their old neighbours.
    func testRound3LegacyRememberedLayersBuildSlots() throws {
        let ab = "11111111-1111-1111-1111-111111111111"
        let d3 = "33333333-3333-3333-3333-333333333333"
        let d4 = "44444444-4444-4444-4444-444444444444"
        let d5 = "55555555-5555-5555-5555-555555555555"
        let json = Data("""
        {
          "schemaVersion": 1, "isEnabled": true,
          "nodes": [
            { "abMixer": { "_0": { "id": "\(ab)" } } },
            { "regular": { "_0": { "id": "\(d5)", "name": "Deck 5", "source": { "deck": { "_0": 5 } } } } }
          ],
          "rememberedDecks": [
            { "deck": 3, "id": "\(d3)", "name": "Deck 3", "index": 1,
              "previousSiblingID": "\(ab)", "nextSiblingID": "\(d4)" },
            { "deck": 4, "id": "\(d4)", "name": "Deck 4", "index": 1,
              "previousSiblingID": "\(d3)", "nextSiblingID": "\(d5)" }
          ]
        }
        """.utf8)
        var stack = try JSONDecoder().decode(MasterLayerStack.self, from: json)
        XCTAssertEqual(Set(stack.rememberedDeckLayers.keys), [3, 4])
        let reencoded = try JSONDecoder().decode(MasterLayerStack.self, from: JSONEncoder().encode(stack))
        XCTAssertEqual(reencoded, stack)
        stack.syncDecks(openDecks: [3, 4, 5], abDecks: [3])
        stack.syncDecks(openDecks: [3, 4, 5], abDecks: [])
        XCTAssertEqual(stack.nodes.map(\.id.uuidString), [ab, d3, d4, d5])
    }

    // M-R3-1: on a first launch with only deck 1 open, B's default (deck 2) is saved, not None;
    // an explicit None for B is still saved as None.
    @MainActor
    func testRound3UnregisteredDefaultDeckBSurvivesQuit() throws {
        let restoreMasterState = isolateMasterState()
        defer { restoreMasterState() }
        let defaults = UserDefaults.standard
        defaults.removeObject(forKey: "masterOutputDeckA")
        defaults.removeObject(forKey: "masterOutputDeckB")
        let decks = makeDecks(2)
        defer { cleanup(decks) }

        /// One app run: decks register, `body` runs, the app quits; the view model is released.
        func launch(opening open: Set<Int>, _ body: (MasterOutputViewModel) -> Void) {
            PlaylistViewModel.shared.activeDecks = [:]
            weak var released: MasterOutputViewModel?
            do {
                let vm = MasterOutputViewModel()
                released = vm
                PlaylistViewModel.shared.activeDecks = decks.filter { open.contains($0.key) }
                body(vm)
                vm.savePersistentState()
            }
            XCTAssertNil(released, "a previous run must not react to later deck changes")
        }

        launch(opening: [1]) { vm in
            XCTAssertEqual(vm.deckA, 1)
            XCTAssertNil(vm.deckB)
        }
        XCTAssertEqual(defaults.object(forKey: "masterOutputDeckB") as? Int, 2)
        launch(opening: [1, 2]) { vm in
            XCTAssertEqual(vm.deckA, 1)
            XCTAssertEqual(vm.deckB, 2)
            vm.setDeckB(nil)
        }
        XCTAssertEqual(defaults.object(forKey: "masterOutputDeckB") as? Int, 0)
        launch(opening: [1, 2]) { vm in
            XCTAssertEqual(vm.deckA, 1)
            XCTAssertNil(vm.deckB)
        }

        // None chosen while the default deck had not registered yet stays None too.
        defaults.removeObject(forKey: "masterOutputDeckB")
        launch(opening: [1]) { vm in vm.setDeckB(nil) }
        XCTAssertEqual(defaults.object(forKey: "masterOutputDeckB") as? Int, 0)
        launch(opening: [1, 2]) { vm in XCTAssertNil(vm.deckB) }
    }
}

// MARK: - Round 4 Regression Tests

extension MasterLayersTests {

    // MARK: M-R4-1 — separate display links keep cyclic Displace aligned between deck view and Master Layers

    func testSeparateDisplayLinkLoopMatchesBetweenDeckViewAndMasterLayers() throws {
        _ = try renderer()
        let owner = NSObject()
        let times = Self.roundThreeTimes(6)

        // Check both: (a) both decks shown in Layers, (b) only the still deck shown in Layers,
        // and both exact timestamps and a +1ms Master display-link offset.
        for bothInLayers in [true, false] {
            for masterOffset in [0.0, 0.001] {
                let loop = try roundThreeLoop(still1: false, still2: true, owner: owner)
                defer { loop.cleanup() }
                let label = "both=\(bothInLayers), offset=\(masterOffset)"
                var sawChange = false
                var firstDeck2: Pixels?

                for (index, time) in times.enumerated() {
                    // 1. Deck 1 window encodes its own command buffer.
                    _ = try roundThreeEncode([loop.frame1], reading: 0, at: time, preservingAlpha: false,
                                             results: [loop.deck1], pictures: [])
                    // 2. Deck 2 window encodes its own command buffer.
                    let deck2View = try roundThreeEncode([loop.frame2], reading: 0, at: time, preservingAlpha: false,
                                                         results: [loop.deck2], pictures: []).results[0]
                    // 3. Master Layers encodes its own command buffer (reading == 0, same tick or +1ms).
                    let layerFrames = bothInLayers ? [loop.frame1, loop.frame2] : [loop.frame2]
                    let layersDeck2 = try roundThreeEncode(layerFrames, reading: 0, at: time + masterOffset,
                                                           preservingAlpha: true,
                                                           results: [loop.deck2], pictures: []).results[0]

                    roundTwoAssertSame(layersDeck2, deck2View,
                                       "\(label), frame \(index): Layers alpha lane must match deck view")
                    if let first = firstDeck2, deck2View.bytes != first.bytes {
                        sawChange = true
                    }
                    if firstDeck2 == nil { firstDeck2 = deck2View }
                }
                XCTAssertTrue(loop.deck2.hasAlphaLane, "\(label): Deck 2 uses alpha lane")
                XCTAssertTrue(sawChange, "\(label): mutual loop must actually advance across frames")
            }
        }
    }

    // MARK: M-R4-2 — a drawable encoder failure after Master FX still commits Feedback history

    func testDrawableEncoderFailurePreservesMasterFeedbackHistory() throws {
        let renderer = try renderer()
        let session = renderer.activate()
        defer { renderer.deactivate(renderSessionID: session) }

        let feedbackChain = FXChain([
            FXInstance(.feedback, parameters: ["amount": .slider(1), "zoom": .slider(0)]),
        ])
        let black = syphonFrame(try solidTexture(Self.blackBGRA, on: renderer.device), id: 1)
        let red = syphonFrame(try solidTexture(Self.redBGRA, on: renderer.device), id: 2)
        var stack = MasterLayerStack(isEnabled: true)
        _ = stack.update(id: stack.nodes[0].id) { $0.enabled = false }
        _ = stack.addRegularLayer(name: "Layer", source: .deck(3))

        // Frame 1: black seeds history
        _ = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: black],
                                      fxChain: feedbackChain, stack: stack, time: 1.0))
        // Frame 2: red writes into Feedback trail
        let redFrame = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: red],
                                                 fxChain: feedbackChain, stack: stack, time: 1.02)).output
        assertPixel(redFrame[1, 1], Self.redBGRA, accuracy: 4, "frame 2 draws red")

        // Frame 3: black input, ONLY the final drawable pass fails after Master FX ran
        renderer.failingEncoderPassesForTesting = [.drawable]
        XCTAssertNil(try renderFrame(renderer, session: session, layerFrames: [3: black],
                                     fxChain: feedbackChain, stack: stack, time: 1.04),
                     "drawable failure drops presentation")
        renderer.failingEncoderPassesForTesting = []

        // Frame 4: black input, recovered — red Feedback trail must still be intact
        let recovered = try XCTUnwrap(renderFrame(renderer, session: session, layerFrames: [3: black],
                                                  fxChain: feedbackChain, stack: stack, time: 1.06)).output
        assertPixel(recovered[1, 1], Self.redBGRA, accuracy: 8,
                    "Master Feedback history must survive a failed drawable pass")
    }

    // MARK: M-R5-1 — enabling Layers mid-loop (or after idle release) matches the deck view on the very first frame

    func testDelayedLayersActivationMidLoopMatchesDeckViewFromFirstFrame() throws {
        _ = try renderer()
        let owner = NSObject()
        let times = Self.roundThreeTimes(8)

        for warmupFrames in [1, 2, 4] {
            for bothInLayers in [true, false] {
                for masterOffset in [0.0, 0.001] {
                    let loop = try roundThreeLoop(still1: false, still2: true, owner: owner)
                    defer { loop.cleanup() }
                    let label = "warmup=\(warmupFrames), both=\(bothInLayers), offset=\(masterOffset)"

                    for (index, time) in times.enumerated() {
                        _ = try roundThreeEncode([loop.frame1], reading: 0, at: time, preservingAlpha: false,
                                                 results: [loop.deck1], pictures: [])
                        let deck2View = try roundThreeEncode([loop.frame2], reading: 0, at: time, preservingAlpha: false,
                                                             results: [loop.deck2], pictures: []).results[0]
                        if index >= warmupFrames {
                            let layerFrames = bothInLayers ? [loop.frame1, loop.frame2] : [loop.frame2]
                            let layersDeck2 = try roundThreeEncode(layerFrames, reading: 0, at: time + masterOffset,
                                                                   preservingAlpha: true,
                                                                   results: [loop.deck2], pictures: []).results[0]
                            roundTwoAssertSame(layersDeck2, deck2View,
                                               "\(label), frame \(index): Layers must match deck view on delayed start")
                        }
                    }
                    XCTAssertTrue(loop.deck2.hasAlphaLane, "\(label): Deck 2 created alpha lane")

                    // Idle release after 30s, then reactivate mid-loop: first frame after reactivation must still match.
                    let later = times.last! + FXProcessor.idleRelease + 1.0
                    loop.deck1.releaseIdleTextures(at: later)
                    loop.deck2.releaseIdleTextures(at: later)
                    XCTAssertFalse(loop.deck2.hasAlphaLane, "\(label): alpha lane released when idle")

                    _ = try roundThreeEncode([loop.frame1], reading: 0, at: later, preservingAlpha: false,
                                             results: [loop.deck1], pictures: [])
                    let deck2After = try roundThreeEncode([loop.frame2], reading: 0, at: later, preservingAlpha: false,
                                                          results: [loop.deck2], pictures: []).results[0]
                    let layerFrames = bothInLayers ? [loop.frame1, loop.frame2] : [loop.frame2]
                    let layersAfter = try roundThreeEncode(layerFrames, reading: 0, at: later + masterOffset,
                                                           preservingAlpha: true,
                                                           results: [loop.deck2], pictures: []).results[0]
                    roundTwoAssertSame(layersAfter, deck2After,
                                       "\(label): Layers must match deck view immediately after idle reactivation")
                }
            }
        }
    }

    // MARK: M-R5-2 — forceStep still enforces Feedback chronological ordering on the alpha lane

    func testForceStepDoesNotFeedEarlierTimestampIntoAlphaLaneFeedback() throws {
        let renderer = try renderer()
        let device = renderer.device

        let blackTex = try solidTexture(Self.blackBGRA, on: device)
        let redTex = try solidTexture(Self.redBGRA, on: device)
        let sourceTex = try solidTexture([128, 128, 128, 255], on: device)

        // Deck 2 is the Displace source (non-zero amount so FXChain keeps the step and
        // `sourceDecks != 0` genuinely triggers `forceStep`); Deck 1 reads Deck 2 via Displace + Feedback.
        let sourceDeck = try deckFX(FXChain([]))
        var displace = FXInstance(.displace, parameters: ["amount": .slider(0.25), "source": .dropdown("Deck 2")])
        let feedback = FXInstance(.feedback, parameters: ["amount": .slider(1), "zoom": .slider(0)])
        let fxChain = FXChain([displace, feedback])
        XCTAssertNotEqual(fxChain.sourceDecks, 0, "Displace step must stay active so forceStep runs")
        let fxDeck = try deckFX(fxChain)
        let sourceFrame = syphonFrame(sourceTex, id: 1, fx: sourceDeck)
        let blackFrame = syphonFrame(blackTex, id: 10, fx: fxDeck)
        let redFrame = syphonFrame(redTex, id: 11, fx: fxDeck)

        DeckFXOutput.register(sourceDeck, as: 2)
        DeckFXOutput.register(fxDeck, as: 1)
        sourceDeck.frameSource = { _ in sourceFrame }
        fxDeck.frameSource = { _ in blackFrame }
        defer {
            sourceDeck.frameSource = nil
            fxDeck.frameSource = nil
            DeckFXOutput.register(sourceDeck, as: nil)
            DeckFXOutput.register(fxDeck, as: nil)
        }

        // 1. Layers processes a black frame at t = 10.000 (creates alphaLane with Feedback history at 10.000).
        let first = try roundThreeEncode([blackFrame], reading: 0, at: 10.000, preservingAlpha: true,
                                         results: [fxDeck], pictures: []).results[0]
        assertPixel(first[1, 1], Self.blackBGRA, accuracy: 2, "t=10.000 Layers starts black")

        // 2. Edit Displace slider while preserving Feedback's instance ID (bumps chain.version without resetting
        //    Feedback history), then a deck view arrives late with an earlier timestamp (t = 9.999) carrying red.
        displace.parameters["amount"] = .slider(0.30)
        fxDeck.setChain(FXChain([displace, feedback]))
        _ = try roundThreeEncode([redFrame], reading: 0, at: 9.999, preservingAlpha: false,
                                 results: [fxDeck], pictures: [])

        // 3. Layers processes the next black frame at t = 10.017 — must NOT contain red Feedback residue from t = 9.999.
        let next = try roundThreeEncode([blackFrame], reading: 0, at: 10.017, preservingAlpha: true,
                                        results: [fxDeck], pictures: []).results[0]
        assertPixel(next[1, 1], Self.blackBGRA, accuracy: 2,
                    "t=9.999 out-of-order deck frame after a parameter edit must not pollute alphaLane Feedback history")
    }

    // MARK: Loop snapshot scoping, idle release, and sync window polish

    func testLoopSnapshotOnlyAllocatesForAlphaReadersAndReleasesWhenIdle() throws {
        _ = try renderer()
        let owner = NSObject()
        let times = Self.roundThreeTimes(4)

        // 1. Plain video ↔ video loop: neither deck can use an alpha lane -> zero loopSnapshot allocation.
        do {
            let videoLoop = try roundThreeLoop(still1: false, still2: false, owner: owner)
            defer { videoLoop.cleanup() }
            for time in times {
                _ = try roundThreeEncode([videoLoop.frame1], reading: 0, at: time, preservingAlpha: false,
                                         results: [videoLoop.deck1], pictures: [])
                _ = try roundThreeEncode([videoLoop.frame2], reading: 0, at: time, preservingAlpha: false,
                                         results: [videoLoop.deck2], pictures: [])
            }
            XCTAssertFalse(videoLoop.deck1.hasLoopSnapshot, "video-only loop needs no loopSnapshot")
            XCTAssertFalse(videoLoop.deck2.hasLoopSnapshot, "video-only loop needs no loopSnapshot")
        }

        // 2. Video ↔ still loop: only Deck 1 (read by still Deck 2) allocates loopSnapshot,
        // accounts for it in heldBytes, releases it after idleRelease, and mid-window Layers
        // reactivation (between 0.5s sync cutoff and 30s idle release) still matches deck view.
        do {
            let loop = try roundThreeLoop(still1: false, still2: true, owner: owner)
            defer { loop.cleanup() }

            // Start with Layers ON, then pause Layers for 2 seconds (> 0.5s sync window, < 30s idle release).
            for (index, time) in times.enumerated() {
                _ = try roundThreeEncode([loop.frame1], reading: 0, at: time, preservingAlpha: false,
                                         results: [loop.deck1], pictures: [])
                let deck2View = try roundThreeEncode([loop.frame2], reading: 0, at: time, preservingAlpha: false,
                                                     results: [loop.deck2], pictures: []).results[0]
                if index == 0 {
                    let layers = try roundThreeEncode([loop.frame2], reading: 0, at: time, preservingAlpha: true,
                                                      results: [loop.deck2], pictures: []).results[0]
                    roundTwoAssertSame(layers, deck2View, "initial tick matches")
                }
            }
            XCTAssertTrue(loop.deck1.hasLoopSnapshot, "Deck 1 saves loopSnapshot for still reader Deck 2")
            XCTAssertFalse(loop.deck2.hasLoopSnapshot, "Deck 2 is read only by video Deck 1 -> no loopSnapshot")

            // Resume Layers 2s later (past sync window, alphaLane still alive): first frame matches via loopSnapshot.
            let midTime = times.last! + 2.0
            _ = try roundThreeEncode([loop.frame1], reading: 0, at: midTime, preservingAlpha: false,
                                     results: [loop.deck1], pictures: [])
            let deck2Mid = try roundThreeEncode([loop.frame2], reading: 0, at: midTime, preservingAlpha: false,
                                                results: [loop.deck2], pictures: []).results[0]
            XCTAssertTrue(loop.deck2.hasAlphaLane)
            let layersMid = try roundThreeEncode([loop.frame2], reading: 0, at: midTime + 0.001, preservingAlpha: true,
                                                 results: [loop.deck2], pictures: []).results[0]
            roundTwoAssertSame(layersMid, deck2Mid, "reactivating Layers past sync window still matches first frame")

            let bytesWithSnapshot = loop.deck1.heldBytes
            loop.deck1.releaseIdleTextures(at: midTime + FXProcessor.idleRelease + 1.0)
            XCTAssertFalse(loop.deck1.hasLoopSnapshot, "loopSnapshot freed after idleRelease")
            XCTAssertLessThan(loop.deck1.heldBytes, bytesWithSnapshot, "heldBytes tracks loopSnapshot memory")
        }
    }
}
