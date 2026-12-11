import ProjectDescription

/// What every project of the shop is made with: the helpers module the manifests import,
/// compiled from this folder before any manifest runs.
public enum Module {
    public static let deploymentTargets: DeploymentTargets = .iOS("18.0")

    /// A static framework of `name`, its sources under `Sources/` beside the manifest.
    public static func framework(_ name: String, folder: String = "", dependencies: [TargetDependency] = []) -> Target {
        let prefix = folder.isEmpty ? "" : "\(folder)/"
        return .target(name: name,
                       destinations: .iOS,
                       product: .staticFramework,
                       bundleId: "dev.semel.shop.\(name.lowercased())",
                       deploymentTargets: deploymentTargets,
                       sources: ["\(prefix)Sources/**"],
                       dependencies: dependencies)
    }
}
