import XCTest

final class FXChainTests: XCTestCase {
    func testEditsAdvanceVersionAndDoNotMutatePublishedSnapshot() {
        var chain = FXChain([FXInstance(.invert)])
        let snapshot = chain
        let initial = snapshot.version
        chain.effects[0].mix = -1
        let muted = chain.version
        XCTAssertGreaterThan(muted, initial)
        XCTAssertEqual(chain.effects[0].mix, 0)
        XCTAssertTrue(chain.steps.isEmpty)
        XCTAssertEqual(snapshot.steps[0].uniforms.mix, 1)
        chain.effects[0].enabled = false
        let disabled = chain.version
        XCTAssertGreaterThan(disabled, muted)
        XCTAssertTrue(chain.steps.isEmpty)
        chain.effects.append(FXInstance(.invert, mix: 2))
        let appended = chain.version
        XCTAssertGreaterThan(appended, disabled)
        XCTAssertEqual(chain.steps[0].uniforms.mix, 1)
        chain.effects.swapAt(0, 1)
        XCTAssertGreaterThan(chain.version, appended)
        XCTAssertEqual(chain.effects.last?.id, snapshot.effects.first?.id)
        XCTAssertEqual(snapshot.version, initial)
    }

    func testIndependentChainsPresetLoadsAndDivergingCopiesGetFreshVersions() throws {
        let original = FXChain([FXInstance(.invert)])
        let replacement = FXChain(original.effects)
        let data = try JSONEncoder().encode(original)
        let firstLoad = try JSONDecoder().decode(FXChain.self, from: data)
        let secondLoad = try JSONDecoder().decode(FXChain.self, from: data)
        XCTAssertGreaterThan(replacement.version, original.version)
        XCTAssertGreaterThan(firstLoad.version, replacement.version)
        XCTAssertGreaterThan(secondLoad.version, firstLoad.version)

        var a = original
        var b = original
        a.effects[0].mix = 0.25
        b.effects[0].mix = 0.75
        XCTAssertGreaterThan(a.version, secondLoad.version)
        XCTAssertGreaterThan(b.version, a.version)
    }

    func testCodableKeepsOrderAndIdentityAndSetsUnknownKindsAside() throws {
        let chain = FXChain([FXInstance(.invert, enabled: false),
                             FXInstance(.invert, mix: 0.25, blendMode: .screen)])
        let encoded = try JSONEncoder().encode(chain)
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(object["formatVersion"] as? Int, 1)
        var effects = try XCTUnwrap(object["effects"] as? [[String: Any]])
        XCTAssertEqual(effects[0]["kindID"] as? String, "invert")
        effects[1]["parameters"] = ["unknown": ["futureValue": 42], "extra": ["toggle": ["_0": true]]]
        effects.insert(["kindID": "future", "parameters": "unrecognized format"], at: 1)
        object["effects"] = effects
        let decoded = try JSONDecoder().decode(FXChain.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.effects.map(\.id), chain.effects.map(\.id))
        XCTAssertEqual(decoded.effects.map(\.enabled), [false, true])
        XCTAssertEqual(decoded.effects[1].mix, 0.25)
        XCTAssertEqual(decoded.effects[1].blendMode, .screen)
        XCTAssertTrue(decoded.effects[1].parameters.isEmpty)
        XCTAssertEqual(decoded.steps.count, 1)
        XCTAssertEqual(decoded.unknownEffects.map(\.precedingIDs), [[chain.effects[0].id]])
    }

    /// A chain from a later build keeps the effects this build lacks, so
    /// saving it again never drops them.
    func testUnknownEffectsAreWrittenBackInPlace() throws {
        let sparkle = #"{"kindID":"sparkle","parameters":{"glint":3,"list":[1,{"k":false}],"name":"a","none":null,"on":true,"soft":0.5}}"#
        let json = """
            {"formatVersion": 1, "effects": [
              \(sparkle),
              {"kindID": "invert"},
              {"kindID": "shimmer"},
              {"kindID": "blur"},
              {"enabled": true},
              42,
              {"kindID": "ripple"}
            ]}
            """
        let chain = try JSONDecoder().decode(FXChain.self, from: Data(json.utf8))
        XCTAssertEqual(chain.effects.map(\.kindID), ["invert", "blur"])
        XCTAssertEqual(chain.unknownEffects.map(\.precedingIDs.count), [0, 1, 2])
        XCTAssertTrue(chain.steps.allSatisfy { $0.kindID == "invert" || $0.kindID == "blur" })

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func kinds(_ chain: FXChain) throws -> [String] {
            let object = try JSONSerialization.jsonObject(with: encoder.encode(chain)) as? [String: Any]
            return try XCTUnwrap(object?["effects"] as? [[String: Any]]).compactMap { $0["kindID"] as? String }
        }
        XCTAssertEqual(try kinds(chain), ["sparkle", "invert", "shimmer", "blur", "ripple"],
                       "records no build can read are left out")
        let text = try XCTUnwrap(String(data: encoder.encode(chain), encoding: .utf8))
        XCTAssertTrue(text.contains(sparkle), "the record comes back as read: \(text)")

        // Edits keep each one after the readable effect it followed, or the
        // nearest one before that which is left.
        var edited = chain
        edited.effects.insert(FXInstance(.glow), at: 0)
        XCTAssertEqual(try kinds(edited), ["sparkle", "glow", "invert", "shimmer", "blur", "ripple"])
        edited.effects.swapAt(1, 2)
        XCTAssertEqual(try kinds(edited), ["sparkle", "glow", "blur", "ripple", "invert", "shimmer"])
        var removed = chain
        removed.effects.remove(at: 0)
        XCTAssertEqual(try kinds(removed), ["sparkle", "shimmer", "blur", "ripple"])
        removed.effects.removeAll()
        XCTAssertEqual(try kinds(removed), ["sparkle", "shimmer", "ripple"])

        // New IDs, as for a loaded preset, keep the same neighbors.
        let copy = edited.withNewInstanceIDs()
        XCTAssertEqual(try kinds(copy), try kinds(edited))
        XCTAssertEqual(copy.unknownEffects.map(\.record), chain.unknownEffects.map(\.record))
        XCTAssertTrue(copy.hasSameContent(as: edited))
        XCTAssertFalse(FXChain(chain.effects).hasSameContent(as: chain))
        let moved = try JSONDecoder().decode(FXChain.self, from: Data("""
            {"formatVersion": 1, "effects": [{"kindID": "invert"}, {"kindID": "blur"}, {"kindID": "shimmer"}]}
            """.utf8))
        let kept = try JSONDecoder().decode(FXChain.self, from: Data("""
            {"formatVersion": 1, "effects": [{"kindID": "invert"}, {"kindID": "shimmer"}, {"kindID": "blur"}]}
            """.utf8))
        XCTAssertFalse(moved.hasSameContent(as: kept), "an unknown effect in another place")
    }

    /// Presets and autosaved chains may come from other builds: each effect
    /// takes defaults for what it cannot read. An effect of an unknown kind is
    /// set aside, and a record without a kind is left out.
    func testDecodingTakesDefaultsForWhatItCannotRead() throws {
        let json = """
            {"formatVersion": 1, "effects": [
              {"kindID": "glow", "blendMode": 99, "parameters": {"intensity": {"slider": {"_0": 2}}}},
              {"kindID": "rgb-shift", "id": "not a UUID", "enabled": "yes", "mix": "half", "blendMode": "screen",
               "parameters": {"distance": {"toggle": {"_0": true}}, "angle": "big"}},
              {"kindID": "invert"},
              {"enabled": false},
              42,
              {"kindID": "blur", "parameters": 7}
            ]}
            """
        let chain = try JSONDecoder().decode(FXChain.self, from: Data(json.utf8))
        XCTAssertEqual(chain.effects.map(\.kindID), ["glow", "rgb-shift", "invert", "blur"])
        XCTAssertEqual(chain.effects[0].blendMode, .normal, "a blend mode from a later build reads as Normal")
        XCTAssertEqual(chain.effects[0].value(of: .parameter("intensity")), 2)
        for effect in chain.effects {
            if effect.kindID != "glow" { XCTAssertEqual(effect.blendMode, .normal) }
            XCTAssertTrue(effect.enabled)
            XCTAssertEqual(effect.mix, 1)
        }
        XCTAssertEqual(chain.effects[1].value(of: .parameter("distance")), 0.01, "a value of another type uses the default")
        XCTAssertEqual(chain.effects[1].value(of: .parameter("angle")), 0)
        XCTAssertTrue(chain.effects[3].parameters.isEmpty)
        XCTAssertEqual(Set(chain.effects.map(\.id)).count, 4, "a missing or unreadable ID gets a new one")
    }

    /// A known effect keeps what a later build wrote that this build cannot
    /// read, such as a new parameter or blend mode, so saving it again leaves
    /// that for the later build. A value this build sets replaces it.
    func testKnownEffectsKeepWhatThisBuildCannotReadWhenSaved() throws {
        let record = """
            {"id": "6C1F7E7A-0C61-4F43-9F2B-4A3C1A1B2C3D", "kindID": "rgb-shift", "enabled": true, "mix": 0.5,
             "blendMode": 99, "solo": {"group": 2},
             "parameters": {"distance": {"slider": {"_0": 0.02}}, "angle": {"curve": [0.25, 0.75]},
                            "spread": {"slider": {"_0": 0.3}}}}
            """
        let chain = try JSONDecoder().decode(FXChain.self, from: Data("""
            {"formatVersion": 1, "effects": [\(record)]}
            """.utf8))
        let effect = try XCTUnwrap(chain.effects.first)
        XCTAssertEqual(effect.blendMode, .normal)
        XCTAssertEqual(effect.value(of: .parameter("angle")), 0)
        XCTAssertEqual(try XCTUnwrap(effect.value(of: .parameter("distance"))), 0.02, accuracy: 1e-6)

        func saved(_ chain: FXChain) throws -> [String: JSONValue] {
            let file = try JSONDecoder().decode(JSONValue.self, from: JSONEncoder().encode(chain))
            guard case .object(let object) = file, case .array(let effects)? = object["effects"],
                  case .object(let first)? = effects.first else { throw CocoaError(.coderReadCorrupt) }
            return first
        }
        let original = try JSONDecoder().decode([String: JSONValue].self, from: Data(record.utf8))
        XCTAssertEqual(try saved(chain), original, "saved as read")
        var renewed = try saved(chain.withNewInstanceIDs())
        renewed["id"] = original["id"]
        XCTAssertEqual(renewed, original, "a loaded preset keeps it too")

        // Setting the value this build shows changes nothing.
        var same = chain
        same.effects[0].blendMode = .normal
        same.effects[0].mix = 0.5
        same.effects[0].enabled = true
        XCTAssertEqual(try saved(same), original)
        XCTAssertTrue(same.hasSameContent(as: chain))
        var flags = try JSONDecoder().decode(FXChain.self, from: Data("""
            {"formatVersion": 1, "effects": [{"kindID": "invert", "enabled": "solo", "mix": "auto"}]}
            """.utf8))
        flags.effects[0].enabled = true
        flags.effects[0].mix = 1
        XCTAssertEqual(try saved(flags)["enabled"], .string("solo"))
        XCTAssertEqual(try saved(flags)["mix"], .string("auto"))
        flags.effects[0].enabled = false
        flags.effects[0].mix = 0.5
        XCTAssertEqual(try saved(flags)["enabled"], .bool(false))
        XCTAssertEqual(try saved(flags)["mix"], .number(0.5))

        var edited = chain
        edited.effects[0].blendMode = .add
        edited.effects[0].set(.parameter("angle"), to: 45.5)
        let fields = try saved(edited)
        XCTAssertEqual(fields["blendMode"], .integer(1))
        XCTAssertEqual(fields["solo"], original["solo"])
        guard case .object(let parameters)? = fields["parameters"] else { return XCTFail("\(fields)") }
        XCTAssertEqual(parameters["angle"], .object(["slider": .object(["_0": .number(45.5)])]))
        XCTAssertEqual(parameters["spread"], .object(["slider": .object(["_0": .number(0.3)])]))

        // Back to the value this build showed is still a value it set.
        edited.effects[0].blendMode = .normal
        XCTAssertEqual(try saved(edited)["blendMode"], .integer(0))
        var whole = try JSONDecoder().decode(FXChain.self, from: Data("""
            {"formatVersion": 1, "effects": [{"kindID": "blur", "parameters": {"curves": [1, 2]}}]}
            """.utf8))
        XCTAssertEqual(try saved(whole)["parameters"], .object(["curves": .array([.integer(1), .integer(2)])]))
        whole = try JSONDecoder().decode(FXChain.self, from: Data("""
            {"formatVersion": 1, "effects": [{"kindID": "blur", "parameters": [1, 2]}]}
            """.utf8))
        XCTAssertEqual(try saved(whole)["parameters"], .array([.integer(1), .integer(2)]))
        whole.effects[0].resetParameter("radius")
        XCTAssertEqual(try saved(whole)["parameters"], .object([:]))

        var reset = chain
        reset.effects[0].resetParameter("angle")
        guard case .object(let resetParameters)? = try saved(reset)["parameters"] else { return XCTFail() }
        XCTAssertNil(resetParameters["angle"], "a reset drops the later build's value")
        XCTAssertNotNil(resetParameters["spread"])

        XCTAssertTrue(chain.withNewInstanceIDs().hasSameContent(as: chain))
        let plain = FXChain([FXInstance(.rgbShift, mix: 0.5, parameters: ["distance": .slider(0.02)])])
        XCTAssertFalse(plain.hasSameContent(as: chain), "what a later build wrote counts")
        XCTAssertFalse(reset.hasSameContent(as: chain))
    }

    func testPresetCopiesGetNewIDsAndCompareByContent() {
        let chain = FXChain([FXInstance(.blur, parameters: ["radius": .slider(0.05)]),
                             FXInstance(.glow, enabled: false, mix: 0.5, blendMode: .add)])
        let copy = chain.withNewInstanceIDs()
        XCTAssertTrue(Set(copy.effects.map(\.id)).isDisjoint(with: chain.effects.map(\.id)))
        XCTAssertTrue(copy.hasSameContent(as: chain))

        var defaulted = chain
        defaulted.effects[1].parameters["threshold"] = .slider(0.7)
        XCTAssertTrue(defaulted.hasSameContent(as: chain), "an override equal to the default matches its absence")
        for change in [{ (c: inout FXChain) in c.effects[0].enabled = false },
                       { (c: inout FXChain) in c.effects[1].mix = 0.4 },
                       { (c: inout FXChain) in c.effects[1].blendMode = .screen },
                       { (c: inout FXChain) in c.effects[0].parameters["radius"] = .slider(0.06) },
                       { (c: inout FXChain) in c.effects.swapAt(0, 1) },
                       { (c: inout FXChain) in c.effects.removeLast() }] {
            var changed = copy
            change(&changed)
            XCTAssertFalse(changed.hasSameContent(as: chain))
        }
    }

    func testParameterDefaultsOverridesAndCoding() throws {
        let definition = FXDefinition(id: "test", parameters: [
            FXParameter(id: "radius", kind: .slider(range: 0...0.5, default: 0.1)),
            FXParameter(id: "reverse", kind: .toggle(default: false)),
            FXParameter(id: "axis", kind: .dropdown(options: ["x", "y"], default: "x")),
            FXParameter(id: "color", kind: .color(default: .zero)),
            FXParameter(id: "center", kind: .point(default: SIMD2(0.5, 0.5))),
            FXParameter(id: "words", kind: .text(default: "GO"))
        ], fragment: "unused")
        var chain = FXChain([FXInstance(definition)])
        let defaults = chain.steps[0].uniforms.parameters
        XCTAssertEqual(defaults.0.x, 0.1)
        XCTAssertEqual(defaults.4, SIMD4(0.5, 0.5, 0, 0))
        let values: [String: FXValue] = [
            "radius": .slider(0.75), "reverse": .toggle(true), "axis": .dropdown("y"),
            "color": .color(SIMD4(1, 0.25, 0.5, 1)), "center": .point(SIMD2(0.25, 0.75)),
            "words": .text("새해 🎉")
        ]
        let initial = chain.version
        chain.effects[0].parameters = try JSONDecoder().decode(
            [String: FXValue].self, from: JSONEncoder().encode(values)
        )
        let updated = chain.version
        XCTAssertGreaterThan(updated, initial)
        XCTAssertEqual(chain.effects[0].parameters, values)
        let slots = chain.steps[0].uniforms.parameters
        XCTAssertEqual(slots.0.x, 0.5)
        XCTAssertEqual(slots.1.x, 1)
        XCTAssertEqual(slots.2.x, 1)
        XCTAssertEqual(slots.3, SIMD4(1, 0.25, 0.5, 1))
        XCTAssertEqual(slots.4, SIMD4(0.25, 0.75, 0, 0))
        XCTAssertEqual(slots.5, .zero)
        chain.effects[0].parameters["radius"] = .slider(0.2)
        XCTAssertGreaterThan(chain.version, updated)
        XCTAssertEqual(chain.steps[0].uniforms.parameters.0.x, 0.2)
    }

    func testTextResolvesDefaultsAndLengthAndCountsAsContent() {
        let words = FXParameter(id: "words", kind: .text(default: "GO"))
        XCTAssertEqual(words.text(nil), "GO")
        XCTAssertEqual(words.text(.slider(1)), "GO", "another type takes the default")
        XCTAssertEqual(words.text(.text("")), "", "an empty text stays empty")
        XCTAssertEqual(words.text(.text(String(repeating: "가", count: 200)))?.count, FXParameter.maxTextLength)
        XCTAssertNil(FXParameter(id: "on", kind: .toggle(default: true)).text(.text("GO")))

        let plain = FXInstance(.countdown)
        var other = plain
        XCTAssertEqual(FXChain([plain]).steps[0].text?.content.string, "HAPPY NEW YEAR")
        other.parameters["text"] = .text("HAPPY NEW YEAR")
        XCTAssertTrue(plain.hasSameContent(as: other), "an override equal to the default")
        other.parameters["text"] = .text("2027")
        XCTAssertFalse(plain.hasSameContent(as: other))
        XCTAssertEqual(FXChain([other]).steps[0].text?.content.string, "2027")
        XCTAssertEqual(FXChain([other]).steps[0].text?.id, other.id)
        XCTAssertNil(FXChain([FXInstance(.invert)]).steps[0].text)
    }

    func testProducesAlphaTracksEnabledNonZeroMixKeyers() {
        var chain = FXChain()
        XCTAssertFalse(chain.producesAlpha)
        chain.effects = [FXInstance(.invert), FXInstance(.duotone)]
        XCTAssertFalse(chain.producesAlpha)
        chain.effects.append(FXInstance(.lumaKey, enabled: false))
        XCTAssertFalse(chain.producesAlpha)
        chain.effects[2].enabled = true
        chain.effects[2].mix = 0
        XCTAssertFalse(chain.producesAlpha)
        chain.effects[2].mix = 0.5
        XCTAssertTrue(chain.producesAlpha)
    }

    func testProducesAlphaForTransformDependsOnIdentityAndNonTransformGeometryIsOpaque() {
        var chain = FXChain([FXInstance(.transform)])
        XCTAssertFalse(chain.producesAlpha)
        chain.effects[0].parameters = [
            "position": .point(SIMD2(0.5, 0.5)), "scale": .slider(1), "rotation": .slider(0)
        ]
        XCTAssertFalse(chain.producesAlpha)

        chain.effects[0].parameters["position"] = .point(SIMD2(0.6, 0.5))
        XCTAssertTrue(chain.producesAlpha)
        chain.effects[0].enabled = false
        XCTAssertFalse(chain.producesAlpha)
        chain.effects[0].enabled = true
        chain.effects[0].mix = 0
        XCTAssertFalse(chain.producesAlpha)
        chain.effects[0].mix = 1

        chain.effects[0].parameters = ["scale": .slider(0.5)]
        XCTAssertTrue(chain.producesAlpha)
        chain.effects[0].parameters = ["rotation": .slider(15)]
        XCTAssertTrue(chain.producesAlpha)

        // A zoom-in that still covers the frame stays opaque, centered or panned.
        chain.effects[0].parameters = ["scale": .slider(2)]
        XCTAssertFalse(chain.producesAlpha)
        chain.effects[0].parameters = ["scale": .slider(2), "position": .point(SIMD2(1, 0))]
        XCTAssertFalse(chain.producesAlpha)
        chain.effects[0].parameters = ["scale": .slider(1.5), "position": .point(SIMD2(0.8, 0.5))]
        XCTAssertTrue(chain.producesAlpha)
        chain.effects[0].parameters = ["scale": .slider(2), "rotation": .slider(1)]
        XCTAssertTrue(chain.producesAlpha)

        let opaqueGeometry = FXChain([
            FXInstance(.mirror), FXInstance(.kaleidoscope), FXInstance(.tile),
            FXInstance(.waveWarp), FXInstance(.pixelate)
        ])
        XCTAssertFalse(opaqueGeometry.producesAlpha)
        XCTAssertTrue(opaqueGeometry.isAnimated)
    }

    /// Cut nowhere, Crop is skipped and the output stays opaque. Any side makes it clear there.
    func testCropRunsAndProducesAlphaOnlyWhenASideIsCut() {
        XCTAssertTrue(FXChain([FXInstance(.crop)]).steps.isEmpty)
        XCTAssertFalse(FXChain([FXInstance(.crop)]).producesAlpha)
        XCTAssertFalse(FXChain([FXInstance(.crop, blendMode: .screen)]).producesAlpha)
        for side in ["left", "right", "top", "bottom"] {
            let chain = FXChain([FXInstance(.crop, parameters: [side: .slider(0.01)])])
            XCTAssertEqual(chain.steps.count, 1, side)
            XCTAssertTrue(chain.producesAlpha, side)
        }
    }

    func testMipmapNeedsFollowThresholdsAndAllocationFollowsMembership() {
        func needs(_ effect: FXInstance) -> Bool { FXChain([effect]).steps[0].mipmappedInput }
        XCTAssertFalse(needs(FXInstance(.tile, parameters: ["columns": .slider(1), "rows": .slider(1.4)])))
        XCTAssertTrue(needs(FXInstance(.tile, parameters: ["columns": .slider(1), "rows": .slider(1.5)])))
        XCTAssertTrue(needs(FXInstance(.tile)))
        XCTAssertFalse(needs(FXInstance(.transform)))
        XCTAssertFalse(needs(FXInstance(.transform, parameters: ["scale": .slider(3)])))
        XCTAssertTrue(needs(FXInstance(.transform, parameters: ["scale": .slider(0.99)])))
        XCTAssertFalse(needs(FXInstance(.pixelate)))
        XCTAssertTrue(needs(FXInstance(.asciiArt)))
        XCTAssertTrue(needs(FXInstance(.halftone)))

        XCTAssertFalse(FXChain([FXInstance(.invert), FXInstance(.pixelate)]).mipmappedTextures)
        // Bypassed or silent mip-capable effects keep the allocation, so
        // re-enabling them or raising their mix never allocates.
        var chain = FXChain([FXInstance(.invert), FXInstance(.tile, enabled: false)])
        XCTAssertTrue(chain.mipmappedTextures)
        chain.effects[1] = FXInstance(.tile, mix: 0)
        XCTAssertTrue(chain.mipmappedTextures)
        chain.effects.remove(at: 1)
        XCTAssertFalse(chain.mipmappedTextures)
    }

    func testIdentitySettingsSkipTheStepAndPyramidsFollowMembership() {
        let amount = FXParameter(id: "amount", kind: .slider(range: 0...1, default: 0))
        let identity = FXDefinition(id: "test-identity", parameters: [amount], fragment: "fxInvert",
                                    producesAlpha: true, identityWhen: { $0.float("amount") == 0 })
        let skipped = FXChain([FXInstance(identity)])
        XCTAssertTrue(skipped.steps.isEmpty)
        XCTAssertFalse(skipped.producesAlpha)
        XCTAssertEqual(FXChain([FXInstance(identity, parameters: ["amount": .slider(0.5)])]).steps.count, 1)

        let pyramid = FXDefinition(id: "test-pyramid", parameters: [amount], scratchFragments: ["fxInvert"],
                                   fragment: "fxInvert", pyramidTexelWhen: { $0.float("amount") / 2 })
        let chain = FXChain([FXInstance(.invert), FXInstance(pyramid, parameters: ["amount": .slider(0.5)])])
        XCTAssertNil(chain.steps[0].pyramidTexel)
        XCTAssertEqual(chain.steps[1].pyramidTexel, 0.25)
        XCTAssertTrue(chain.usesPyramid)
        // Like mips, a bypassed pyramid effect keeps the allocation.
        XCTAssertTrue(FXChain([FXInstance(.invert), FXInstance(pyramid, enabled: false)]).usesPyramid)
        XCTAssertFalse(FXChain([FXInstance(.invert), FXInstance(.tile)]).usesPyramid)
    }

    func testHistoryCountIncludesBypassedEffectsAndClocksFollowSteps() {
        let history = FXDefinition(id: "test-history", fragment: "fxInvert", needsPreviousFrame: true)
        let clock = FXDefinition(id: "test-clock", fragment: "fxInvert", timeFromAppearance: true)
        let a = FXInstance(history), b = FXInstance(history, enabled: false), c = FXInstance(clock, mix: 0)
        let chain = FXChain([a, b, c, FXInstance(clock)])
        XCTAssertEqual(chain.historyCount, 2)
        XCTAssertEqual(chain.steps.map(\.historyID), [a.id, nil])
        XCTAssertEqual(chain.steps[0].clockID, nil)
        XCTAssertEqual(chain.steps[1].clockID, chain.effects[3].id)
        XCTAssertEqual(FXChain([FXInstance(.invert)]).historyCount, 0)
    }

    func testIdentitySettingsSkipOnlyUnderNormalBlend() {
        let zero: [String: FXValue] = ["radius": .slider(0)]
        XCTAssertTrue(FXChain([FXInstance(.blur, parameters: zero)]).steps.isEmpty)
        for mode in FXBlendMode.allCases where mode != .normal {
            XCTAssertEqual(FXChain([FXInstance(.blur, blendMode: mode, parameters: zero)]).steps.count, 1, "\(mode)")
        }
    }

    func testPercentReadoutsRoundToWholePercentsAndRadiiKeepOneDecimal() {
        XCTAssertEqual(FXParameter.ValueFormat.percent.text(0.053), "5%")
        XCTAssertEqual(FXParameter.ValueFormat.percent.text(1), "100%")
        let fine = FXParameter.ValueFormat.finePercent
        XCTAssertEqual(fine.text(0), "0.0%")
        XCTAssertEqual(fine.text(0.0001), "0.0%")
        XCTAssertEqual(fine.text(0.002), "0.2%")
        XCTAssertEqual(fine.text(0.0994), "9.9%")
        // Just below the top rounds to the same text as the top.
        XCTAssertEqual(fine.text(0.0996), "10.0%")
        XCTAssertEqual(fine.text(0.1), "10.0%")
        XCTAssertEqual(fine.text(-0.1), "-10.0%")
        XCTAssertEqual(FXParameter.ValueFormat.fineDegrees.text(-1.5), "-1.5°")
        XCTAssertEqual(FXParameter.ValueFormat.hertz.text(8), "8.0 Hz")
    }
}
