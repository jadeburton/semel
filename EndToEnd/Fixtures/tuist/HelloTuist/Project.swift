import ProjectDescription

// An iOS app and the static framework it links, as Tuist describes them: sources and
// resources by glob, Tuist's default settings and an Info.plist Tuist generates from its
// defaults and the keys below. Semel reads this file itself — no Tuist binary runs.
let project = Project(
    name: "HelloTuist",
    targets: [
        .target(
            name: "HelloTuist",
            destinations: .iOS,
            product: .app,
            bundleId: "dev.semel.hellotuist",
            deploymentTargets: .iOS("18.0"),
            infoPlist: .extendingDefault(with: [
                "CFBundleDisplayName": "Hello Tuist",
                "UILaunchScreen": [:],
            ]),
            sources: ["App/Sources/**"],
            resources: ["App/Resources/**"],
            dependencies: [
                .target(name: "GreetingKit"),
            ]
        ),
        .target(
            name: "GreetingKit",
            destinations: .iOS,
            product: .staticFramework,
            bundleId: "dev.semel.greetingkit",
            deploymentTargets: .iOS("18.0"),
            sources: ["GreetingKit/Sources/**"]
        ),
    ]
)
