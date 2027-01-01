import Combine
import Foundation
import Observation
import SwiftUI

/// Filters the app-wide model publisher down to values that can actually
/// change the Models page. In particular, the one-second server metrics poll
/// must not invalidate the full Discover list just because uptime changed.
@MainActor
final class ModelsNativState: ObservableObject {
    private struct Snapshot: Equatable {
        var settings: NativSettings
        var isRunning: Bool
        var isModelSelectionLocked: Bool
        var modelLoadingID: String?
        var modelLoadingPercentage: Int?
        var skippedSpeechModelID: String?
        var modelLoadFailure: ModelLoadFailure?
        var systemHuggingFaceCredential: HuggingFaceCredential?
        var loadedModelSlots: LoadedModelSlots
        var externalModelCacheState: ExternalModelCacheReference.State
    }

    @Published private var snapshot: Snapshot
    private let model: NativModel

    init(model: NativModel) {
        self.model = model
        snapshot = Self.capture(model)
        observeModel()
    }

    private static func capture(_ model: NativModel) -> Snapshot {
        Snapshot(
            settings: model.settings,
            isRunning: model.isRunning,
            isModelSelectionLocked: !model.canChangeModelSelection,
            modelLoadingID: model.modelLoadingID,
            modelLoadingPercentage: model.modelLoadingPercentage,
            skippedSpeechModelID: model.skippedSpeechModelID,
            modelLoadFailure: model.modelLoadFailure,
            systemHuggingFaceCredential: model.systemHuggingFaceCredential,
            loadedModelSlots: model.loadedModelSlots,
            externalModelCacheState: model.externalModelCacheState
        )
    }

    private func observeModel() {
        let next = withObservationTracking {
            Self.capture(model)
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in self?.observeModel() }
        }
        if next != snapshot { snapshot = next }
    }

    var settings: NativSettings { snapshot.settings }
    var isRunning: Bool { snapshot.isRunning }
    var isModelSelectionLocked: Bool { snapshot.isModelSelectionLocked }
    var modelLoadingID: String? { snapshot.modelLoadingID }
    var modelLoadingPercentage: Int? { snapshot.modelLoadingPercentage }
    var skippedSpeechModelID: String? { snapshot.skippedSpeechModelID }
    var modelLoadFailure: ModelLoadFailure? { snapshot.modelLoadFailure }
    var systemHuggingFaceCredential: HuggingFaceCredential? {
        snapshot.systemHuggingFaceCredential
    }
    var loadedModelSlots: LoadedModelSlots { snapshot.loadedModelSlots }
    var externalModelCacheState: ExternalModelCacheReference.State {
        snapshot.externalModelCacheState
    }

    func isModelInUse(_ repoID: String) -> Bool {
        isRunning && (loadedModelSlots.isInUse(repoID) || modelLoadingID == repoID)
    }

    var effectiveHuggingFaceToken: String? {
        HuggingFaceAuthentication.effectiveToken(
            customToken: settings.huggingFaceToken,
            environmentToken: systemHuggingFaceCredential?.token
        )
    }
}

enum ModelLoadButtonMode {
    case preload, unload, select, deselect

    init(slot: ModelPreloadSlot, loadedSlots: Set<ModelPreloadSlot>, savedSlots: Set<ModelPreloadSlot>) {
        if slot.supportsPreload {
            self = loadedSlots.contains(slot) ? .unload : .preload
        } else {
            self = savedSlots.contains(slot) ? .deselect : .select
        }
    }

    var enablesSelection: Bool { self == .preload || self == .select }

    var tint: Color { self == .unload ? .red : .accentColor }

    var icon: String {
        switch self {
        case .preload: "play.fill"
        case .unload: "stop.fill"
        case .select: "plus"
        case .deselect: "checkmark"
        }
    }

    func label(for repoID: String, slot: ModelPreloadSlot) -> String {
        switch self {
        case .preload: "Preload \(repoID) for \(slot.displayName)"
        case .unload: "Unload \(repoID) from \(slot.displayName)"
        case .select: "Select \(repoID) for \(slot.displayName) on demand"
        case .deselect: "Deselect \(repoID) for \(slot.displayName) on demand"
        }
    }
}
