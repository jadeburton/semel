import ProjectDescription
import ProjectDescriptionHelpers

// Two static frameworks in one project, the first depending on the second.
let project = Project(
    name: "Core",
    targets: [
        Module.framework("Core", dependencies: [.target(name: "Formatting")]),
        Module.framework("Formatting", folder: "Formatting"),
    ]
)
