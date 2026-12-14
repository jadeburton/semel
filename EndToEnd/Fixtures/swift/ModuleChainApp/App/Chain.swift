import A
import Foundation

/// The app's Swift, exposed to its Objective-C: a subclass of A's `ChainA`, so the
/// interface Swift writes for it, `ModuleChainApp-Swift.h`, imports module A — a class it
/// names only in a signature would be a forward declaration — and through it B and C.
@objc public final class ChainSource: ChainA {
    @objc public static func top() -> ChainSource {
        ChainSource()
    }
}
