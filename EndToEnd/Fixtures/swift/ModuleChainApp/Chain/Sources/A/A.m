#import "A.h"

@implementation ChainA
- (ChainB *)below {
    return [[ChainB alloc] init];
}

- (int)value {
    return [[self below] value] + 1;
}
@end
