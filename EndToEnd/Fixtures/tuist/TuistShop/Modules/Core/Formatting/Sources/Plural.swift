/// The end of the static chain: linked into the app, never into Core.
public enum Plural {
    public static func items(_ count: Int) -> String {
        count == 1 ? "1 item" : "\(count) items"
    }
}
