#import "ModuleChainApp-Swift.h"

int chain_second(void) {
    return [[[ChainSource top] below] value];
}
