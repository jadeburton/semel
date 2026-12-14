@import Foundation;
@import C;

/// The middle of the chain: its header imports C as a module.
@interface ChainB : NSObject
- (int)value;
@end
