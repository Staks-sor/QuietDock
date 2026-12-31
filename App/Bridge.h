// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>
#import <MetalKit/MetalKit.h>
#import "KernariumRuntimeLoader.h"

NS_ASSUME_NONNULL_BEGIN
// These functions use GuestHost from the pinned Kernarium source tree.
FOUNDATION_EXPORT NSString * _Nullable QDPrepare(void (^console)(NSString *line), int ram, BOOL lan, BOOL ssh);
FOUNDATION_EXPORT int QDBoot(MTKView *view, NSString *image, NSString *dataPath, int ram);
FOUNDATION_EXPORT uint64_t QDFootprintBytes(void);
FOUNDATION_EXPORT int QDThrottle(BOOL enabled);
FOUNDATION_EXPORT NSData * _Nullable QDExchange(NSData *request);
FOUNDATION_EXPORT void QDServeOCR(void (^connected)(void), NSData *(^recognize)(NSData *image));
FOUNDATION_EXPORT NSString * _Nullable QDAddress(void);
NS_ASSUME_NONNULL_END
