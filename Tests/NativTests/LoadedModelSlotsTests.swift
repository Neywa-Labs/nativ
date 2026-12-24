import Combine
import XCTest

@testable import NativServerKit

@MainActor
final class LoadedModelSlotsTests: XCTestCase {
    func testRuntimeModelsDeterminePreloadSlotsAndPreventDeletion() throws {
        let data = Data("""
            {
                "server": {
                    "loaded_models": {
                        "text_generation": {"model": "org/language"},
                        "image_generation": {"model": "org/image"},
                        "tts": {"model": "org/tts"},
                        "stt": {"model": "org/stt"},
                        "embedding": {"model": "org/embed"},
                        "reranker": {"model": "org/reranker"}
                    }
                }
            }
            """.utf8)
        let metrics = try JSONDecoder().decode(NativMetrics.self, from: data)
        let state = LoadedModelSlots(
            settings: NativSettings(languageModelID: "org/previous"),
            runtime: metrics.server
        )

        XCTAssertEqual(state.modelIDBySlot, [
            .language: "org/language",
            .imageGeneration: "org/image",
            .textToSpeech: "org/tts",
            .speechToText: "org/stt",
            .embeddings: "org/embed",
        ])
        XCTAssertEqual(state.inUseModelIDs, Set(state.modelIDBySlot.values).union(["org/reranker"]))
    }

    func testExternalUnloadUpdatesModelsPageAndMenuWithoutChangingSettings() async throws {
        let language = "org/language"
        let speech = "org/stt"
        let saved = NativSettings(languageModelID: language, speechToTextModelID: speech)
        let model = NativModel(settings: saved, saveSettings: { _ in XCTFail("A poll must not save settings") })
        let loaded = try JSONDecoder().decode(NativMetrics.self, from: Data("""
            {"server":{"loaded_models":{
                "text_generation":{"model":"org/language"},
                "stt":{"model":"org/stt"}
            }}}
            """.utf8))
        model.applyServerMetrics(loaded)
        let page = ModelsNativState(model: model)
        XCTAssertEqual(model.activeLanguageModelID, language)
        XCTAssertTrue(model.isSavedSelectionLoaded(language, for: .language))
        XCTAssertEqual(buttonMode(page, language), .unload)
        XCTAssertTrue(page.isModelInUse(language))
        XCTAssertTrue(page.isModelInUse(speech))

        let changed = expectation(description: "Models page observed the unload")
        let observation = page.objectWillChange.sink { changed.fulfill() }
        defer { observation.cancel() }
        let unloaded = try JSONDecoder().decode(
            NativMetrics.self,
            from: Data(#"{"server":{"loaded_model":null,"loaded_models":{}}}"#.utf8)
        )
        model.applyServerMetrics(unloaded)
        await fulfillment(of: [changed], timeout: 1)

        XCTAssertNil(model.activeLanguageModelID)
        XCTAssertEqual(buttonMode(page, language), .preload)
        XCTAssertTrue(page.loadedModelSlots.modelIDBySlot.isEmpty)
        XCTAssertFalse(page.isModelInUse(language))
        XCTAssertFalse(page.isModelInUse(speech))
        XCTAssertFalse(model.isSavedSelectionLoaded(language, for: .language))
        XCTAssertEqual(model.settings, saved)
    }

    func testMalformedRegistryFailsThePollInsteadOfFallingBackToSettings() {
        let data = Data(#"{"server":{"loaded_models":{"stt":123}}}"#.utf8)
        XCTAssertThrowsError(try JSONDecoder().decode(NativMetrics.self, from: data))
    }

    func testLoadingModelIsProtectedUntilTheLoadEnds() throws {
        let runtime = try JSONDecoder().decode(
            NativRuntimeSnapshot.self,
            from: Data(#"{"loaded_models":{},"model_load_progress":{"stage":"starting","model":"org/new"}}"#.utf8)
        )
        let state = LoadedModelSlots(settings: NativSettings(), runtime: runtime)
        XCTAssertTrue(state.modelIDBySlot.isEmpty)
        XCTAssertEqual(state.inUseModelIDs, ["org/new"])
    }

    func testEmptyAndPartialPreloadKeepPendingRolesVisibleAndBlockSwitches() throws {
        let settings = NativSettings(languageModelID: "org/language", speechToTextModelID: "org/stt")
        for registry in ["{}", #"{"stt":{"model":"org/stt"}}"#] {
            let model = NativModel(settings: settings, saveSettings: { _ in XCTFail("Restarted during preload") })
            let metrics = try JSONDecoder().decode(NativMetrics.self, from: Data("""
                {"server":{"preload_in_progress":true,"loaded_models":\(registry)}}
                """.utf8))
            model.applyServerMetrics(metrics)
            let page = ModelsNativState(model: model)

            XCTAssertEqual(page.loadedModelSlots.modelIDBySlot, [.language: "org/language", .speechToText: "org/stt"])
            XCTAssertEqual(buttonMode(page, "org/language"), .unload)
            XCTAssertTrue(page.isModelSelectionLocked)
            XCTAssertTrue(page.isModelInUse("org/language"))
            XCTAssertTrue(page.isModelInUse("org/stt"))
            XCTAssertTrue(model.isModelLoading)
            XCTAssertEqual(model.activeLanguageModelID, "org/language")
            model.switchPreloadedModel(to: "org/other", for: .language)
            model.removeSavedPreload(for: .speechToText, matching: "org/stt")
            XCTAssertFalse(model.modelSwitchInProgress)
            XCTAssertEqual(model.settings, settings)
        }
    }

    func testRemovingUnloadedSelectionLeavesOtherRolesAlone() throws {
        let settings = NativSettings(languageModelID: "org/language", speechToTextModelID: "org/stt")
        let model = NativModel(settings: settings, saveSettings: { _ in })
        let metrics = try JSONDecoder().decode(NativMetrics.self, from: Data("""
            {"server":{"loaded_models":{"stt":{"model":"org/stt"}}}}
            """.utf8))
        model.recordServerStart(preloads: settings.savedPreloadSelections)
        model.applyServerMetrics(metrics)
        model.removeSavedPreload(for: .speechToText, matching: "org/stt")
        model.removeSavedPreload(for: .language, matching: "org/language")
        XCTAssertEqual(model.settings.speechToTextModelID, "org/stt")
        XCTAssertNil(model.settings.languageModelID)
        XCTAssertFalse(model.settingsRequireRestart)
        XCTAssertFalse(model.modelSwitchInProgress)
    }

    func testMalformedOptionalMetadataDoesNotDiscardRegistry() throws {
        let metrics = try JSONDecoder().decode(NativMetrics.self, from: Data("""
            {"server":{"loaded_context_size":"unknown","model_load_progress":false,
                       "loaded_models":{"stt":{"model":"org/stt"}}}}
            """.utf8))
        XCTAssertEqual(metrics.server.loadedModels?["stt"]?.model, "org/stt")
        XCTAssertNil(metrics.server.loadedContextSize)
    }

    func testLegacyMetricsDoNotPresentSavedRolesAsLoaded() throws {
        let settings = NativSettings(languageModelID: "org/previous", speechToTextModelID: "org/stt")
        let runtime = try JSONDecoder().decode(
            NativRuntimeSnapshot.self,
            from: Data(#"{"loaded_model":"org/current"}"#.utf8)
        )
        let state = LoadedModelSlots(settings: settings, runtime: runtime)

        XCTAssertEqual(state.modelIDBySlot, [.language: "org/current"])
        XCTAssertEqual(state.inUseModelIDs, ["org/current", "org/stt"])
        XCTAssertTrue(LoadedModelSlots(settings: settings, runtime: NativRuntimeSnapshot()).modelIDBySlot.isEmpty)
    }

    func testDeletingUnloadedModelClearsOnlyItsSelectionsAndKeepsOtherRestartChanges() throws {
        for changePort in [false, true] {
            var settings = NativSettings(
                languageModelID: "org/model",
                speechToTextModelID: "org/stt",
                embeddingModelID: "org/model"
            )
            settings.pinnedModelIDs = ["org/model", "org/stt"]
            let model = NativModel(settings: settings, saveSettings: { _ in })
            model.recordServerStart(preloads: settings.savedPreloadSelections)
            model.applyServerMetrics(try unloadedMetrics())
            if changePort { model.settings.serverPort += 1 }

            model.didDeleteModel("org/model")

            XCTAssertNil(model.settings.languageModelID)
            XCTAssertNil(model.settings.embeddingModelID)
            XCTAssertEqual(model.settings.pinnedModelIDs, ["org/stt"])
            XCTAssertEqual(model.settings.speechToTextModelID, "org/stt")
            XCTAssertEqual(model.settingsRequireRestart, changePort)
        }
    }

    func testChoosingOnDemandAfterUnloadDoesNotRestartOrForgetStartupModel() throws {
        let settings = NativSettings(languageModelID: "org/model")
        let model = NativModel(settings: settings, saveSettings: { _ in XCTFail("Changed startup settings") })
        model.recordServerStart(preloads: settings.savedPreloadSelections)
        model.applyServerMetrics(try unloadedMetrics())
        model.switchLanguageModel(to: nil)
        XCTAssertEqual(model.settings.languageModelID, "org/model")
        XCTAssertFalse(model.modelSwitchInProgress)
    }

    func testFirstPollFailureUnlocksSelectionWithoutShowingPendingModelsAsLoaded() {
        let settings = NativSettings(languageModelID: "org/model")
        let model = NativModel(settings: settings, saveSettings: { _ in })
        model.recordServerStart(preloads: settings.savedPreloadSelections)
        XCTAssertFalse(model.canChangeModelSelection)

        model.handleMetricsFetchFailure(DecodingError.dataCorrupted(
            .init(codingPath: [], debugDescription: "Malformed registry")
        ))

        XCTAssertTrue(model.canChangeModelSelection)
        XCTAssertNil(model.activeLanguageModelID)
        XCTAssertTrue(model.loadedModelSlots.isInUse("org/model"))
    }

    func testHTTPFailureDuringPreloadRetainsOnlyConfirmedModelsAndUnlocksSelection() throws {
        let settings = NativSettings(languageModelID: "org/model", speechToTextModelID: "org/stt")
        let model = NativModel(settings: settings, saveSettings: { _ in })
        model.recordServerStart(preloads: settings.savedPreloadSelections)
        model.applyServerMetrics(try JSONDecoder().decode(NativMetrics.self, from: Data("""
            {"server":{"preload_in_progress":true,"loaded_models":{"stt":{"model":"org/stt"}}}}
            """.utf8)))
        XCTAssertTrue(model.isPreloading)

        model.handleMetricsFetchFailure(NativMetricsError.httpStatus(503))

        XCTAssertFalse(model.isPreloading)
        XCTAssertTrue(model.canChangeModelSelection)
        XCTAssertEqual(model.loadedModelSlots.modelIDBySlot, [.speechToText: "org/stt"])
        model.applyServerMetrics(try unloadedMetrics())
        XCTAssertTrue(model.loadedModelSlots.loadedModelIDs.isEmpty)
        XCTAssertNil(model.lastMetricsError)
    }

    private func unloadedMetrics() throws -> NativMetrics {
        try JSONDecoder().decode(NativMetrics.self, from: Data(#"{"server":{"loaded_models":{}}}"#.utf8))
    }

    private func buttonMode(_ page: ModelsNativState, _ repoID: String) -> ModelLoadButtonMode {
        ModelLoadButtonMode(
            slot: .language,
            loadedSlots: page.loadedModelSlots.slots(holding: repoID),
            savedSlots: page.settings.slots(holding: repoID)
        )
    }
}
