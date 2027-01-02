// SPDX-License-Identifier: GPL-2.0-or-later
#import <Foundation/Foundation.h>
#import <MetalKit/MetalKit.h>
#import "KernariumRuntimeLoader.h"

NS_ASSUME_NONNULL_BEGIN
// The native Rust queue calls into Vision synchronously, one callback per file.
FOUNDATION_EXPORT uint32_t qd_capacity(int32_t thermal, uint64_t headroomMiB);
FOUNDATION_EXPORT void qd_batch(const uint8_t *paths, size_t length, uint32_t workers, void *context,
                                uint32_t (*capacity)(void),
                                void (*result)(void *, size_t, const uint8_t *, size_t));
// These functions use GuestHost from the pinned Kernarium source tree.
FOUNDATION_EXPORT NSString * _Nullable QDPrepare(void (^console)(NSString *line), int ram, BOOL lan, BOOL ssh, NSString * _Nullable webIP);
FOUNDATION_EXPORT int QDBoot(MTKView *view, NSString *image, NSString *dataPath, int ram, int cpus);
FOUNDATION_EXPORT uint64_t QDFootprintBytes(void);
FOUNDATION_EXPORT int QDThrottle(BOOL enabled);
FOUNDATION_EXPORT NSData * _Nullable QDExchange(NSData *request);
FOUNDATION_EXPORT void QDServeOCR(void (^connected)(void), NSData *(^recognize)(NSData *image));
FOUNDATION_EXPORT NSString * _Nullable QDAddress(void);
NS_ASSUME_NONNULL_END
