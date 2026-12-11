import Core

/// Compiled against Core's module; its objects and Core's reach the app, which links both.
public enum Storefront {
    public static func headline(items: Int) -> String {
        "Shop: " + Basket(count: items).summary
    }
}
