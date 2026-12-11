import Feature
import SwiftUI

@main
struct ShopApp: App {
    var body: some Scene {
        WindowGroup {
            Text(Storefront.headline(items: 3))
        }
    }
}
