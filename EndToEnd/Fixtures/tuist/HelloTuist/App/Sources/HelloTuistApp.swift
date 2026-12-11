import GreetingKit
import SwiftUI

@main
struct HelloTuistApp: App {
    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

struct ContentView: View {
    var body: some View {
        VStack(spacing: 12) {
            Text(Greeting.text(name: "Tuist"))
            Text(Self.resourceText)
            Text(Self.farewell)
        }
        .tint(Color("AccentColor"))
    }

    /// A plain file of the resources glob, copied to the bundle's root.
    static var resourceText: String {
        guard let url = Bundle.main.url(forResource: "greeting", withExtension: "txt"),
              let text = try? String(contentsOf: url, encoding: .utf8) else {
            return "greeting.txt is missing"
        }
        return text
    }

    /// A localized table, kept under its language folder.
    static var farewell: String {
        NSLocalizedString("farewell", comment: "")
    }
}
