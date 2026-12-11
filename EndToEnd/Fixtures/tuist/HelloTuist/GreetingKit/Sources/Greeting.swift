import Foundation

/// A static framework the app links: its code ends up in the app's executable, and no
/// framework is embedded in the bundle.
public enum Greeting {
    public static func text(name: String) -> String {
        "Hello, \(name)!"
    }
}
