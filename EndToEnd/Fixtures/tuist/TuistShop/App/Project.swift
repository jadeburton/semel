import ProjectDescription
import ProjectDescriptionHelpers

// The app, which links Feature from the project beside it; Feature's own static
// dependencies, in another project, are linked into the app too.
let project = Project(
    name: "Shop",
    targets: [
        .target(
            name: "Shop",
            destinations: .iOS,
            product: .app,
            bundleId: "dev.semel.shop",
            deploymentTargets: Module.deploymentTargets,
            infoPlist: .extendingDefault(with: ["UILaunchScreen": [:]]),
            sources: ["Sources/**"],
            dependencies: [
                .project(target: "Feature", path: "../Modules/Feature"),
            ]
        ),
    ]
)
