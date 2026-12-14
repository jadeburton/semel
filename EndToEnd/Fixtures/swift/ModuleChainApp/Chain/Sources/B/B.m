#import "B.h"

@implementation ChainB
- (int)value {
    return chain_c_value() + 2;
}
@end
