import Foundation

/// Prints what each Objective-C source makes of the chain, read through the module A its
/// `ModuleChainApp-Swift.h` imports: the app runs only if every source compiled against the
/// modules and linked.
@main
struct ChainApp {
    static func main() {
        print("first \(chain_first())")
        print("second \(chain_second())")
    }
}
