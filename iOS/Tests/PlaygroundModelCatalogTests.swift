import Foundation
import XCTest
@testable import GGGateway

final class PlaygroundModelCatalogTests: XCTestCase {
    func testCatalogFiltersUseFamilies() {
        XCTAssertEqual(PlaygroundCatalogFilter.allCases, [.all, .gemini3, .gemini4, .gemma])
        let groups: [(String, PlaygroundCatalogFilter)] = [
            ("gemini-3.8-flash", .gemini3), ("gemini-4-carbon", .gemini4),
            ("gemma-3", .gemma), ("gemma-4-31b-it", .gemma)
        ]
        for (id, filter) in groups {
            let model = PlaygroundCatalogModel(upstreamModel: id, displayName: id)
            XCTAssertEqual(PlaygroundCatalogFilter.allCases.filter { $0.includes(model) }, [.all, filter])
        }
    }

    func testCarbonRejectsMinimalAndAllModelsRejectNoThinkingSuffix() {
        let model = "gemini-4-carbon"
        XCTAssertFalse(PlaygroundModelCatalog.supportsThinkingVariant("MINIMAL", for: model))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-\(model)-minimal"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-\(model)-nothinking", availableModels: [model]))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-4-neon-nothinking"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-3-flash-preview-nothinking"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-pro-nothinking"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-flash-nothinking"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-flash-lite-nothinking"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-flash-low"))
        XCTAssertNotNil(PlaygroundModelCatalog.resolve("pg-\(model)"))
        XCTAssertEqual(PlaygroundModelCatalog.resolve("pg-\(model)-high")?.thinkingLevel, "HIGH")
        XCTAssertEqual(PlaygroundModelCatalog.resolve("pg-gemini-4-neon-xhigh")?.thinkingLevel, "XHIGH")
    }

    func testListModelsKeepsChatAndRejectsMediaAndInteractionModels() throws {
        var neon = modelRow("gemini-4-neon")
        neon[2] = .string("3.0")
        neon[3] = .string("Gemini 4 Neon")
        neon[5] = .int(2_097_152)
        neon[6] = .int(65_536)
        neon[64] = .array([.int(1), .int(91)])
        neon[78] = .array([.null, .null, .int(1), .int(2)])
        neon[82] = .array([.int(1), .int(3)])
        neon[85] = .int(1_048_576)

        var image = modelRow("new-image-model")
        image[64] = .array([.int(1), .int(21)])
        var mixedOutput = modelRow("another-model")
        mixedOutput[76] = .array([.int(1)])
        var transcription = modelRow("new-transcription-model")
        transcription[64] = .array([.int(1)])
        transcription[68] = .array([.array([.string("en"), .string("English")])])
        var tts = modelRow("new-tts-model")
        tts[64] = .array([.int(1), .int(22)])
        tts[66] = .array([.array([.string("VoiceA")])])
        var music = modelRow("new-music-model")
        music[64] = .array([.int(1)])
        music[89] = .array([.string("preset")])
        var interaction = modelRow("new-agent")
        interaction[78] = .array([.null, .null, .int(1), .int(1)])
        var omniVideo = modelRow("gemini-omni-1.2-flash")
        omniVideo[70] = .array([.int(1)])
        omniVideo[78] = .array([.null, .null, .null, .int(2)])
        var live = modelRow("new-live-model")
        live[7] = .array([.string("bidiGenerateContent")])
        let latestAlias = modelRow("gemini-flash-latest")

        let wire = JSONValue.array([.array([neon, image, mixedOutput, transcription, tts, music, interaction, omniVideo, live, latestAlias].map(JSONValue.array))])
        let models = try PlaygroundCatalogModel.parseListModels(Data((")]}'\n" + wire.encodedString()).utf8))
        let model = try XCTUnwrap(models.first)
        XCTAssertEqual(models.map(\.id), ["pg-gemini-4-neon"])
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-flash-latest", availableModels: ["gemini-flash-latest"]))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-pro-latest-high", availableModels: ["gemini-pro-latest"]))
        XCTAssertEqual(model.version, "3.0")
        XCTAssertEqual(model.inputTokenLimit, 2_097_152)
        XCTAssertEqual(model.outputTokenLimit, 65_536)
        XCTAssertEqual(model.continuedOutputTokenLimit, 1_048_576)
        XCTAssertFalse(model.isAvailable(to: .free))
        XCTAssertTrue(model.isAvailable(to: .pro))
        XCTAssertEqual(PlaygroundModelCatalog.resolve("models/pg-gemini-4-neon-xhigh", availableModels: [model.upstreamModel])?.thinkingLevel, "XHIGH")
        XCTAssertNil(PlaygroundModelCatalog.resolve("new-image-model", availableModels: [model.upstreamModel]))
    }

    func testNewIDsResolveWithTheSamePrefixAsBuiltInModels() {
        let model = "gemini-new-chat"
        XCTAssertEqual(PlaygroundModelCatalog.resolve("pg-\(model)", availableModels: [model])?.upstreamModel, model)
        XCTAssertNil(PlaygroundModelCatalog.resolve(model))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-pro"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-flash"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-flash-lite"))
    }

    func testUnexpectedWireLayoutFailsInsteadOfReplacingTheCacheWithAnEmptyList() throws {
        XCTAssertThrowsError(try PlaygroundCatalogModel.parseListModels(Data("[[{}]]".utf8)))
        XCTAssertEqual(try PlaygroundCatalogModel.parseListModels(Data("[[]]".utf8)), [])
    }

    func testTierBadgeDisappearsWhenAnyAccountCanUseTheModel() {
        let model = PlaygroundCatalogModel(upstreamModel: "gemini-4-carbon", displayName: "Gemini 4 Carbon", accessModes: [4])
        var entry = PlaygroundCatalogEntry(model: model)
        let pro = UUID()
        let ultra = UUID()

        entry.add(model, accountID: pro, tier: .pro)
        XCTAssertEqual(entry.requiredTier, .ultra)
        XCTAssertTrue(entry.accountIDs.isEmpty)

        entry.add(model, accountID: ultra, tier: .ultra)
        XCTAssertNil(entry.requiredTier)
        XCTAssertEqual(entry.accountIDs, [ultra])
    }

    func testTierBadgeShowsTheLowestTierAmongLoadedDirectories() {
        let ultraModel = PlaygroundCatalogModel(upstreamModel: "gemini-4-carbon", displayName: "Gemini 4 Carbon", accessModes: [4])
        var proModel = ultraModel
        proModel.accessModes = [3]
        var entry = PlaygroundCatalogEntry(model: ultraModel)
        entry.add(ultraModel, accountID: UUID(), tier: .free)
        entry.add(proModel, accountID: UUID(), tier: .free)
        XCTAssertEqual(entry.requiredTier, .pro)
    }

    func testListsUseProtocolFieldsAndPageThroughTheSameIDs() throws {
        let models = [
            PlaygroundCatalogModel(upstreamModel: "gemini-4-neon", displayName: "Gemini 4 Neon",
                                   version: "3.0", inputTokenLimit: 1_048_576, outputTokenLimit: 65_536,
                                   continuedOutputTokenLimit: 1_048_576),
            PlaygroundCatalogModel(upstreamModel: "gemini-4-hydrogen", displayName: "Gemini 4 Hydrogen")
        ]
        let openAI = try PlaygroundCatalogModel.listResponse(models, kind: .openAI, query: [:])
        XCTAssertEqual(openAI["object"], .string("list"))
        XCTAssertEqual(openAI["data"]?[0]?["id"], .string(models[0].id))

        let gemini = try PlaygroundCatalogModel.listResponse(models, kind: .gemini, query: ["pageSize": "1"])
        XCTAssertEqual(gemini["models"]?[0]?["name"], .string("models/\(models[0].id)"))
        XCTAssertEqual(gemini["models"]?[0]?["version"], .string("3.0"))
        XCTAssertEqual(gemini["models"]?[0]?["inputTokenLimit"], .int(1_048_576))
        XCTAssertEqual(gemini["models"]?[0]?["outputTokenLimit"], .int(1_048_576))
        let pageToken = try XCTUnwrap(gemini["nextPageToken"]?.stringValue)
        let next = try PlaygroundCatalogModel.listResponse(models, kind: .gemini, query: ["pageToken": pageToken])
        XCTAssertEqual(next["models"]?[0]?["baseModelId"], .string(models[1].upstreamModel))
        XCTAssertNil(next["nextPageToken"])
    }

    func testListModelsParsesThinkingLevelsAndRejectsNoThinking() throws {
        var neon = modelRow("gemini-4-neon")
        neon[64] = .array([.int(1), .int(25), .int(52)])
        neon[71] = .array([.null, .null, .null, .null, .null, .int(3), .array([.int(5), .int(3), .int(1), .int(4), .int(2), .int(3)])])

        var restrictedFlash = modelRow("gemini-3-flash-preview")
        restrictedFlash[64] = .array([.int(1), .int(25), .int(52)])
        restrictedFlash[71] = .array([.null, .null, .null, .int(1), .null, .int(2), .array([.int(1), .int(2), .int(3)])])

        // Model without capability 52 (even with row[71][3] = 1) has empty thinkingLevels and no suffixes.
        var flash25 = modelRow("gemini-2.5-flash")
        flash25[64] = .array([.int(1), .int(25), .int(35)])
        flash25[71] = .array([.int(0), .int(24_576), .int(0), .int(1)])

        // New unknown model with capability 52 and empty row[71][6] uses safe fallback levels.
        var fallbackLevelModel = modelRow("gemini-5-preview")
        fallbackLevelModel[64] = .array([.int(1), .int(25), .int(52)])
        fallbackLevelModel[71] = .array([.null, .null, .null, .null, .null, .int(2), .array([])])

        // Non-thinking model has empty thinkingLevels and empty suffixes.
        var gemma = modelRow("gemma-3-27b-it")
        gemma[64] = .array([.int(1)])
        gemma[71] = .array([.null, .null, .null, .int(1)])

        let wire = JSONValue.array([.array([neon, restrictedFlash, flash25, fallbackLevelModel, gemma].map(JSONValue.array))])
        let models = try PlaygroundCatalogModel.parseListModels(Data(wire.encodedString().utf8))
        let byID = Dictionary(uniqueKeysWithValues: models.map { ($0.upstreamModel, $0) })

        let parsedNeon = try XCTUnwrap(byID["gemini-4-neon"])
        XCTAssertEqual(parsedNeon.thinkingLevels, ["MINIMAL", "LOW", "MEDIUM", "HIGH", "XHIGH"])
        XCTAssertEqual(parsedNeon.supportedThinkingSuffixes.map(\.suffix), ["-minimal", "-low", "-medium", "-high", "-xhigh"])
        XCTAssertTrue(parsedNeon.supportsThinkingVariant("XHIGH"))

        let parsedFlash3 = try XCTUnwrap(byID["gemini-3-flash-preview"])
        XCTAssertEqual(parsedFlash3.thinkingLevels, ["LOW", "MEDIUM", "HIGH"])
        XCTAssertEqual(parsedFlash3.supportedThinkingSuffixes.map(\.suffix), ["-low", "-medium", "-high"])
        XCTAssertFalse(parsedFlash3.supportsThinkingVariant("MINIMAL"))

        let parsedFlash25 = try XCTUnwrap(byID["gemini-2.5-flash"])
        XCTAssertEqual(parsedFlash25.thinkingLevels, [])
        XCTAssertTrue(parsedFlash25.supportedThinkingSuffixes.isEmpty)
        XCTAssertFalse(parsedFlash25.supportsThinkingVariant("LOW"))

        let parsedFallback = try XCTUnwrap(byID["gemini-5-preview"])
        XCTAssertEqual(parsedFallback.thinkingLevels, ["LOW", "MEDIUM", "HIGH"])

        let parsedGemma = try XCTUnwrap(byID["gemma-3-27b-it"])
        XCTAssertEqual(parsedGemma.thinkingLevels, [])
        XCTAssertTrue(parsedGemma.supportedThinkingSuffixes.isEmpty)
    }

    func testResolveAndConvertersHonorLiveCatalogThinkingCapabilities() throws {
        // Brand-new model ID with XHIGH from ListModels (not in hardcoded list).
        let nova = PlaygroundCatalogModel(
            upstreamModel: "gemini-5-nova", displayName: "Gemini 5 Nova",
            thinkingLevels: ["LOW", "HIGH", "XHIGH"]
        )
        // Known model whose live catalog omits MINIMAL and XHIGH.
        let restrictedNeon = PlaygroundCatalogModel(
            upstreamModel: "gemini-4-neon", displayName: "Gemini 4 Neon",
            thinkingLevels: ["LOW", "MEDIUM", "HIGH"]
        )
        let flash25 = PlaygroundCatalogModel(
            upstreamModel: "gemini-2.5-flash", displayName: "Gemini 2.5 Flash",
            thinkingLevels: []
        )

        let accountID = UUID()
        let entries = [nova, restrictedNeon, flash25].map { model -> PlaygroundCatalogEntry in
            var entry = PlaygroundCatalogEntry(model: model)
            entry.add(model, accountID: accountID, tier: .pro)
            return entry
        }

        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-5-nova-minimal", discoveredEntries: entries))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-5-nova-nothinking", discoveredEntries: entries))
        let novaXHigh = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-5-nova-xhigh", discoveredEntries: entries))
        XCTAssertEqual(novaXHigh.thinkingLevel, "XHIGH")
        XCTAssertEqual(novaXHigh.catalogAccountIDs, [accountID])

        // Live metadata overrides built-in fallback and rejects -minimal / -xhigh / -nothinking on restrictedNeon.
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-4-neon-minimal", discoveredEntries: entries))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-4-neon-xhigh", discoveredEntries: entries))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-4-neon-nothinking", discoveredEntries: entries))
        let neonBase = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-neon", discoveredEntries: entries))

        // Non-level models reject both thinking levels and -nothinking.
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-flash-nothinking", discoveredEntries: entries))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-2.5-flash-low", discoveredEntries: entries))

        // APIConverters uses spec's live capabilities instead of hardcoded model names.
        let messages: JSONValue = .array([.object(["role": .string("user"), "content": .string("Think")])])
        let novaBase = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-5-nova", discoveredEntries: entries))
        let novaGemini = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("xhigh")]), spec: novaBase
        )
        XCTAssertEqual(novaGemini["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("XHIGH"))
        let novaWire = try MakerSuiteWireEncoder.encodeRequest(novaGemini, upstreamModel: novaBase.upstreamModel)
        XCTAssertEqual(novaWire[MakerSuiteWireEncoder.RequestSlot.config][MakerSuiteWireEncoder.ConfigSlot.thinking]?[3], .int(6))

        let neonDegraded = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("xhigh")]), spec: neonBase
        )
        XCTAssertEqual(neonDegraded["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("HIGH"))
    }

    func testLegacyCachedCatalogModelsDecodeWithConservativeDefaults() throws {
        let legacyJSON = """
            [
              {"upstreamModel":"gemini-4-neon","displayName":"Neon","accessModes":[]},
              {"upstreamModel":"gemini-4-carbon","displayName":"Carbon","accessModes":[4]},
              {"upstreamModel":"gemini-3-flash-preview","displayName":"Flash 3","accessModes":[]},
              {"upstreamModel":"gemini-2.5-flash","displayName":"Flash 2.5","accessModes":[],"canDisableThinking":true},
              {"upstreamModel":"gemini-2.5-pro","displayName":"Pro 2.5","accessModes":[]},
              {"upstreamModel":"gemma-3-27b-it","displayName":"Gemma 3","accessModes":[]}
            ]
            """
        let decoded = try JSONDecoder().decode([PlaygroundCatalogModel].self, from: Data(legacyJSON.utf8))
        let byID = Dictionary(uniqueKeysWithValues: decoded.map { ($0.upstreamModel, $0) })

        let neon = try XCTUnwrap(byID["gemini-4-neon"])
        XCTAssertNil(neon.thinkingLevels)
        XCTAssertEqual(neon.effectiveThinkingLevels, ["LOW", "MEDIUM", "HIGH", "XHIGH"])
        XCTAssertEqual(neon.supportedThinkingSuffixes.map(\.suffix), ["-low", "-medium", "-high", "-xhigh"])

        let carbon = try XCTUnwrap(byID["gemini-4-carbon"])
        XCTAssertEqual(carbon.effectiveThinkingLevels, ["LOW", "MEDIUM", "HIGH"])

        let flash3 = try XCTUnwrap(byID["gemini-3-flash-preview"])
        XCTAssertEqual(flash3.effectiveThinkingLevels, ["MINIMAL", "LOW", "MEDIUM", "HIGH"])

        let flash25 = try XCTUnwrap(byID["gemini-2.5-flash"])
        XCTAssertEqual(flash25.effectiveThinkingLevels, [])
        XCTAssertTrue(flash25.supportedThinkingSuffixes.isEmpty)

        let pro25 = try XCTUnwrap(byID["gemini-2.5-pro"])
        XCTAssertEqual(pro25.effectiveThinkingLevels, [])
        XCTAssertTrue(pro25.supportedThinkingSuffixes.isEmpty)

        let gemma = try XCTUnwrap(byID["gemma-3-27b-it"])
        XCTAssertTrue(gemma.supportedThinkingSuffixes.isEmpty)
    }

    func testThinkingLevelsClampToModelMinAndMaxAcrossOpenAIAndGemini() throws {
        let messages: JSONValue = .array([.object(["role": .string("user"), "content": .string("Think")])])
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-4-argon"))
        let carbon = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-carbon"))
        let hydrogen = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-hydrogen"))
        let flash3 = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-3-flash-preview"))

        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-4-carbon-minimal"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-4-hydrogen-minimal"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-3.8-flash-minimal"))
        XCTAssertNil(PlaygroundModelCatalog.resolve("pg-gemini-3.1-pro-preview-minimal"))

        let argonMinimal = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("minimal")]), spec: carbon
        )
        XCTAssertEqual(argonMinimal["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("LOW"))

        let argonMax = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("max")]), spec: carbon
        )
        XCTAssertEqual(argonMax["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("HIGH"))

        let hydrogenMin = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("minimal")]), spec: hydrogen
        )
        XCTAssertEqual(hydrogenMin["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("LOW"))

        let hydrogenMax = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("max")]), spec: hydrogen
        )
        XCTAssertEqual(hydrogenMax["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("XHIGH"))

        let flashXHigh = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("xhigh")]), spec: flash3
        )
        XCTAssertEqual(flashXHigh["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("HIGH"))

        let nativeMinimal = try APIConverters.prepareNativeGeminiRequest(
            .object([
                "contents": .array([.object(["parts": .array([.object(["text": .string("hi")])])])]),
                "generationConfig": .object(["thinkingConfig": .object(["thinkingLevel": .string("MINIMAL")])])
            ]),
            spec: carbon
        )
        XCTAssertEqual(nativeMinimal["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("LOW"))

        let nativeMax = try APIConverters.prepareNativeGeminiRequest(
            .object([
                "contents": .array([.object(["parts": .array([.object(["text": .string("hi")])])])]),
                "generationConfig": .object(["thinkingConfig": .object(["thinkingLevel": .string("MAX")])])
            ]),
            spec: hydrogen
        )
        XCTAssertEqual(nativeMax["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("XHIGH"))

        let disabledArgon = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("none")]), spec: carbon
        )
        XCTAssertEqual(disabledArgon["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(true))
        XCTAssertEqual(disabledArgon["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("LOW"))
        XCTAssertNil(disabledArgon["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])
        let disabledArgonWire = try MakerSuiteWireEncoder.encodeRequest(disabledArgon, upstreamModel: carbon.upstreamModel)
        let disabledArgonWireThinking = disabledArgonWire[MakerSuiteWireEncoder.RequestSlot.config][MakerSuiteWireEncoder.ConfigSlot.thinking]
        XCTAssertEqual(disabledArgonWireThinking?[0], .int(1))
        XCTAssertEqual(disabledArgonWireThinking?[1], .null)
        XCTAssertEqual(disabledArgonWireThinking?[3], .int(1))

        let disabledArgonExplicitHide = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("none"), "include_thoughts": .bool(false)]), spec: carbon
        )
        XCTAssertEqual(disabledArgonExplicitHide["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(false))
        XCTAssertEqual(disabledArgonExplicitHide["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("LOW"))
        XCTAssertNil(disabledArgonExplicitHide["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])

        let disabledFlash = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "thinking": .object(["type": .string("disabled")])]), spec: flash3
        )
        XCTAssertEqual(disabledFlash["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(true))
        XCTAssertEqual(disabledFlash["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("MINIMAL"))
        XCTAssertNil(disabledFlash["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])
        let disabledFlashWire = try MakerSuiteWireEncoder.encodeRequest(disabledFlash, upstreamModel: flash3.upstreamModel)
        let disabledFlashWireThinking = disabledFlashWire[MakerSuiteWireEncoder.RequestSlot.config][MakerSuiteWireEncoder.ConfigSlot.thinking]
        XCTAssertEqual(disabledFlashWireThinking?[0], .int(1))
        XCTAssertEqual(disabledFlashWireThinking?[1], .null)
        XCTAssertEqual(disabledFlashWireThinking?[3], .int(4))

        for zeroBudget in [JSONValue.double(0.0), JSONValue.string("0"), JSONValue.string("0.0")] {
            let nativeDisabledArgon = try APIConverters.prepareNativeGeminiRequest(
                .object([
                    "contents": .array([.object(["parts": .array([.object(["text": .string("hi")])])])]),
                    "generationConfig": .object(["thinkingConfig": .object(["thinkingBudget": zeroBudget])])
                ]),
                spec: carbon
            )
            XCTAssertEqual(nativeDisabledArgon["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(true))
            XCTAssertEqual(nativeDisabledArgon["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("LOW"))
            XCTAssertNil(nativeDisabledArgon["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])
        }
        XCTAssertEqual(JSONValue.string("1024").protoIntValue, 1024)
        XCTAssertNil(JSONValue.string("0.5").protoIntValue)

        let legacySpec = PlaygroundModelSpec(
            displayModel: "pg-gemini-2.5-flash",
            upstreamModel: "gemini-2.5-flash",
            thinkingLevel: nil,
            supportedThinkingLevels: []
        )
        let disabledLegacy = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("none")]), spec: legacySpec
        )
        XCTAssertEqual(disabledLegacy["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(false))
        XCTAssertEqual(disabledLegacy["generationConfig"]?["thinkingConfig"]?["thinkingBudget"], .int(0))
        XCTAssertNil(disabledLegacy["generationConfig"]?["thinkingConfig"]?["thinkingLevel"])
        let disabledLegacyString = try APIConverters.prepareNativeGeminiRequest(
            .object([
                "contents": .array([.object(["parts": .array([.object(["text": .string("hi")])])])]),
                "generationConfig": .object(["thinkingConfig": .object(["thinkingBudget": .string("0")])])
            ]),
            spec: legacySpec
        )
        XCTAssertEqual(disabledLegacyString["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(false))
        XCTAssertEqual(disabledLegacyString["generationConfig"]?["thinkingConfig"]?["thinkingBudget"], .int(0))

        let carbonHigh = try XCTUnwrap(PlaygroundModelCatalog.resolve("pg-gemini-4-carbon-high"))
        let nativeDisabledWithSuffix = try APIConverters.prepareNativeGeminiRequest(
            .object([
                "contents": .array([.object(["parts": .array([.object(["text": .string("hi")])])])]),
                "generationConfig": .object(["thinkingConfig": .object(["thinkingLevel": .string("NONE")])])
            ]),
            spec: carbonHigh
        )
        XCTAssertEqual(nativeDisabledWithSuffix["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(true))
        XCTAssertEqual(nativeDisabledWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("HIGH"))
        XCTAssertNil(nativeDisabledWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])

        let openAIDisabledWithSuffix = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("none")]), spec: carbonHigh
        )
        XCTAssertEqual(openAIDisabledWithSuffix["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(true))
        XCTAssertEqual(openAIDisabledWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("HIGH"))
        XCTAssertNil(openAIDisabledWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])

        let openAIExplicitHideWithSuffix = try APIConverters.openAIToGeminiRequest(
            .object(["messages": messages, "reasoning_effort": .string("none"), "include_thoughts": .bool(false)]), spec: carbonHigh
        )
        XCTAssertEqual(openAIExplicitHideWithSuffix["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(false))
        XCTAssertEqual(openAIExplicitHideWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("HIGH"))
        XCTAssertNil(openAIExplicitHideWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])

        let nativeExplicitHideWithSuffix = try APIConverters.prepareNativeGeminiRequest(
            .object([
                "contents": .array([.object(["parts": .array([.object(["text": .string("hi")])])])]),
                "generationConfig": .object(["thinkingConfig": .object(["thinkingBudget": .int(0), "includeThoughts": .bool(false)])])
            ]),
            spec: carbonHigh
        )
        XCTAssertEqual(nativeExplicitHideWithSuffix["generationConfig"]?["thinkingConfig"]?["includeThoughts"], .bool(false))
        XCTAssertEqual(nativeExplicitHideWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingLevel"], .string("HIGH"))
        XCTAssertNil(nativeExplicitHideWithSuffix["generationConfig"]?["thinkingConfig"]?["thinkingBudget"])

        let gapSpec = PlaygroundModelSpec(
            displayModel: "pg-gemini-gap",
            upstreamModel: "gemini-gap",
            thinkingLevel: nil,
            supportedThinkingLevels: ["MINIMAL", "HIGH"]
        )
        XCTAssertEqual(gapSpec.clampThinkingLevel("low"), "MINIMAL")
        XCTAssertEqual(gapSpec.clampThinkingLevel("medium"), "HIGH")
        XCTAssertEqual(gapSpec.clampThinkingLevel("max"), "HIGH")
        XCTAssertNil(gapSpec.clampThinkingLevel("turbo"))
    }

    func testBenefitTierDecodingTreatsOmittedDefaultEnumAsFree() throws {
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[]"), .free)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[null]"), .free)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse(")]}'\n[]"), .free)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[0]"), .free)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[1]"), .pro)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[1,null,1]"), .pro)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[1,null,0]"), .proTrial)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[2]"), .ultra)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[2,null,1]"), .ultra)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[2,null,0]"), .ultraTrial)
        XCTAssertEqual(AccountTier.parseBenefitTierResponse("[3]"), .free)
        XCTAssertNil(AccountTier.parseBenefitTierResponse("[99]"))
        XCTAssertNil(AccountTier.parseBenefitTierResponse("{}"))
        XCTAssertNil(AccountTier.parseBenefitTierResponse(""))

        XCTAssertEqual(AccountTier.proTrial.displayName, "ProTrial")
        XCTAssertEqual(AccountTier.ultraTrial.displayName, "UltraTrial")
        XCTAssertEqual(AccountTier.proTrial.headerValue, "TIER1")
        XCTAssertEqual(AccountTier.ultraTrial.headerValue, "TIER2")
        XCTAssertEqual(AccountTier.proTrial.mergingHeaderTier(.pro), .proTrial)
        XCTAssertEqual(AccountTier.ultraTrial.mergingHeaderTier(.ultra), .ultraTrial)
        XCTAssertEqual(AccountTier.proTrial.mergingHeaderTier(.ultra), .ultra)

        let legacySession = try JSONDecoder().decode(StoredSession.self, from: Data(#"{"accountTier":"plus"}"#.utf8))
        XCTAssertEqual(legacySession.accountTier, .free)
        XCTAssertNil(legacySession.accountTier.headerValue)

        var neonRow = modelRow("gemini-4-neon")
        neonRow[82] = .array([.int(1), .int(3)])
        neonRow[95] = .int(1)
        var pro31Row = modelRow("gemini-3.1-pro-preview")
        pro31Row[82] = .array([.int(1), .int(3)])
        var carbonRow = modelRow("gemini-4-carbon")
        carbonRow[82] = .array([.int(1), .int(4)])
        carbonRow[95] = .int(1)
        let hydrogenRow = modelRow("gemini-4-hydrogen")

        let data = try JSONValue.array([.array([.array(neonRow), .array(pro31Row), .array(carbonRow), .array(hydrogenRow)])]).encodedData()
        let parsed = try PlaygroundCatalogModel.parseListModels(data)
        let byName = Dictionary(uniqueKeysWithValues: parsed.map { ($0.upstreamModel, $0) })

        let neon = try XCTUnwrap(byName["gemini-4-neon"])
        let pro31 = try XCTUnwrap(byName["gemini-3.1-pro-preview"])
        let carbon = try XCTUnwrap(byName["gemini-4-carbon"])
        let hydrogen = try XCTUnwrap(byName["gemini-4-hydrogen"])

        XCTAssertTrue(neon.requiresPaidPlan)
        XCTAssertFalse(pro31.requiresPaidPlan)
        XCTAssertTrue(carbon.requiresPaidPlan)

        XCTAssertFalse(neon.isAvailable(to: .proTrial))
        XCTAssertFalse(neon.isAvailable(to: .ultraTrial))
        XCTAssertTrue(neon.isAvailable(to: .pro))
        XCTAssertTrue(neon.isAvailable(to: .ultra))

        XCTAssertTrue(pro31.isAvailable(to: .proTrial))
        XCTAssertTrue(pro31.isAvailable(to: .ultraTrial))
        XCTAssertFalse(pro31.isAvailable(to: .free))

        XCTAssertFalse(carbon.isAvailable(to: .ultraTrial))
        XCTAssertTrue(carbon.isAvailable(to: .ultra))
        XCTAssertTrue(hydrogen.isAvailable(to: .proTrial))

        // P2-2: Paid-only models must advertise "需付费 Pro/Ultra", while Trial-compatible models keep "需 Pro".
        var neonEntry = PlaygroundCatalogEntry(model: neon)
        neonEntry.add(neon, accountID: UUID(), tier: .proTrial)
        XCTAssertEqual(neonEntry.requiredTierLabel, "需付费 Pro")

        var pro31Entry = PlaygroundCatalogEntry(model: pro31)
        pro31Entry.add(pro31, accountID: UUID(), tier: .free)
        XCTAssertEqual(pro31Entry.requiredTierLabel, "需 Pro")

        var carbonEntry = PlaygroundCatalogEntry(model: carbon)
        carbonEntry.add(carbon, accountID: UUID(), tier: .ultraTrial)
        XCTAssertEqual(carbonEntry.requiredTierLabel, "需付费 Ultra")

        // P1-2: Legacy cached catalog JSON (missing requiresPaidPlan) falls back to built-in paid restrictions,
        // while fresh JSON with explicit requiresPaidPlan=false trusts the server response.
        let legacyNeon = try JSONDecoder().decode(
            PlaygroundCatalogModel.self,
            from: Data(#"{"upstreamModel":"gemini-4-neon","displayName":"Gemini 4 Neon","accessModes":[3]}"#.utf8)
        )
        XCTAssertTrue(legacyNeon.requiresPaidPlan)
        XCTAssertFalse(legacyNeon.isAvailable(to: .proTrial))

        let legacyPro31 = try JSONDecoder().decode(
            PlaygroundCatalogModel.self,
            from: Data(#"{"upstreamModel":"gemini-3.1-pro-preview","displayName":"Gemini 3.1 Pro","accessModes":[3]}"#.utf8)
        )
        XCTAssertFalse(legacyPro31.requiresPaidPlan)
        XCTAssertTrue(legacyPro31.isAvailable(to: .proTrial))

        let liveNeonUnlocked = try JSONDecoder().decode(
            PlaygroundCatalogModel.self,
            from: Data(#"{"upstreamModel":"gemini-4-neon","displayName":"Gemini 4 Neon","accessModes":[3],"requiresPaidPlan":false}"#.utf8)
        )
        XCTAssertFalse(liveNeonUnlocked.requiresPaidPlan)
        XCTAssertTrue(liveNeonUnlocked.isAvailable(to: .proTrial))
    }

    private func modelRow(_ id: String) -> [JSONValue] {
        var row = Array(repeating: JSONValue.null, count: 96)
        row[0] = .string("models/\(id)")
        row[7] = .array([.string("generateContent")])
        row[64] = .array([.int(1)])
        return row
    }
}
