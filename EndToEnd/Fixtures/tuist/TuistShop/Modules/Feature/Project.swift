import ProjectDescription
import ProjectDescriptionHelpers

// A static framework made by a helper, depending on a static framework of another project.
let project = Project(
    name: "Feature",
    targets: [
        Module.framework("Feature", dependencies: [.project(target: "Core", path: "../Core")]),
    ]
)
