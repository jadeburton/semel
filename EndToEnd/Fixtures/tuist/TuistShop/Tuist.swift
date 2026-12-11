import ProjectDescription

// Swift 6 for every target that names no language mode, which changes how the code is
// compiled; caching, which changes nothing Semel builds and is said so.
let tuist = Tuist(project: .tuist(generationOptions: .options(enableCaching: true, defaultSwiftVersion: "6")))
