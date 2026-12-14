@import Foundation;
@import B;

/// The top of the chain: its header imports B as a module, and the app's Swift exposes it.
@interface ChainA : NSObject
- (ChainB *)below;
- (int)value;
@end
