#import <Foundation/Foundation.h>
extern void idjtv_start(void);
__attribute__((constructor)) static void IDJTVInit(void) {
    dispatch_async(dispatch_get_main_queue(), ^{ idjtv_start(); });
}
