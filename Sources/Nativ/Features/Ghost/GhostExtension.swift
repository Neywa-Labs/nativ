import Foundation
import NativExtensionSDK
import SwiftUI

@MainActor
final class GhostExtension: NativHostExtension {
    static let extensionID = "com.nativ.ghost"
    static let phonePageID = "com.nativ.ghost.phone"

    let manifest: NativExtensionManifest

    private var controller: GhostController?

    init(bundle: Bundle = .main) {
        manifest = Self.loadBundledManifest(bundle: bundle) ?? Self.fallbackManifest
    }

    func activate(context: NativExtensionHostContext) {
        if controller == nil {
            controller = GhostController()
        }
    }

    /// Stops the agent, the screen mirroring and Ghost's server process.
    func deactivate() {
        controller?.disconnect()
        controller = nil
    }

    func makePage(id: String, context: NativExtensionPageContext) -> AnyView? {
        guard id == Self.phonePageID, let controller else { return nil }
        return AnyView(
            GhostView(
                model: context.model,
                ghost: controller,
                titleLeadingInset: context.titleLeadingInset
            )
        )
    }

    private static func loadBundledManifest(bundle: Bundle) -> NativExtensionManifest? {
        // Both included extensions ship a Manifest.json, so the resource is renamed on copy.
        guard let url = bundle.url(forResource: "GhostManifest", withExtension: "json"),
              let data = try? Data(contentsOf: url)
        else { return nil }
        return try? JSONDecoder().decode(NativExtensionManifest.self, from: data)
    }

    private static let fallbackManifest = NativExtensionManifest(
        id: extensionID,
        version: "1.0.0",
        minimumNativVersion: "0.1.0",
        displayName: "Ghost",
        summary: "Connect an Android phone and let a local model operate it, powered by Ghost in the Droid.",
        developer: "Ghost in the Droid",
        systemImage: "iphone.gen3",
        included: true,
        enabledByDefault: false,
        runtime: .extensionFoundation,
        runtimeBundleIdentifier: "dev.local.Nativ.GhostExtension",
        contributions: .init(sidebar: [
            .init(id: phonePageID, title: "Ghost", systemImage: "iphone.gen3", order: 260)
        ]),
        permissions: [.androidDevices, .namespacedStorage]
    )
}
