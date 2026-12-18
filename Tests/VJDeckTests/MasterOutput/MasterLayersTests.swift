import Metal
import QuartzCore
import XCTest

final class MasterLayersTests: XCTestCase {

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

        // Group top 25% -> before, middle 50% -> intoGroup, bottom 25% -> after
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
        XCTAssertEqual(afterGroup?.highlight, .after)
        XCTAssertEqual(afterGroup?.destination, .after(groupID))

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
        guard let renderer = MasterMixerRenderer() else {
            throw XCTSkip("Metal device or shader library unavailable")
        }
        return renderer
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

        let frameA = a.map { PlayerViewModel.MediaFrameSnapshot(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: $0) }
        let frameB = b.map { PlayerViewModel.MediaFrameSnapshot(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: $0) }
        var layerFrames: [Int: PlayerViewModel.MediaFrameSnapshot] = [:]
        for (deck, tex) in layerTextures {
            layerFrames[deck] = PlayerViewModel.MediaFrameSnapshot(pixelBuffer: nil, renderState: .identity, sourceID: nil, syphonTexture: tex)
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
        rendered.0.commit()
        rendered.0.waitUntilCompleted()
        XCTAssertEqual(rendered.0.status, .completed)

        var bytes = [UInt8](repeating: 0, count: 4 * 4 * 4)
        rendered.1.getBytes(&bytes, bytesPerRow: 16, from: MTLRegionMake2D(0, 0, 4, 4), mipmapLevel: 0)
        return Array(bytes[0..<4])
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
    func testLayerRowNameHasFullUnclippedWidth() {
        let rowView = MasterLayerRowView(frame: NSRect(x: 0, y: 0, width: 310, height: MasterLayerRowView.rowHeight))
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
}
