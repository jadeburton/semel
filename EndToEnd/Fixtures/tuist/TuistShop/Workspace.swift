import ProjectDescription

// The workspace: the app's project and every project under Modules, by glob.
let workspace = Workspace(name: "TuistShop", projects: ["App", "Modules/*"])
