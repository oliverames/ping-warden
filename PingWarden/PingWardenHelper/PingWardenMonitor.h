//
//  PingWardenMonitor.h
//  PingWardenHelper
//
//  Monitors AWDL interface state using AF_ROUTE socket.
//  Based on james-howard/AWDLControl and jamestut/awdlkiller.
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

#import <Foundation/Foundation.h>
#import <os/log.h>

NS_ASSUME_NONNULL_BEGIN

os_log_t PingWardenHelperLog(void);

// Raw values cross XPC and are mapped by `HelperDeclineReason` in the app, so they must not be renumbered.
typedef NS_ENUM(NSInteger, PingWardenCommandFailure) {
    PingWardenCommandFailureNone = 0,
    PingWardenCommandFailureShuttingDown = 1,
    PingWardenCommandFailureMonitorStopped = 2,
    PingWardenCommandFailureReadFailed = 3,
    PingWardenCommandFailureWriteFailed = 4,
    PingWardenCommandFailureConfirmReadFailed = 5,
    PingWardenCommandFailureNotConfirmed = 6,
};

@interface PingWardenMonitor : NSObject

@property (nonatomic, readonly) BOOL awdlEnabled;

- (BOOL)setAwdlEnabled:(BOOL)enabled;

- (PingWardenCommandFailure)lastCommandFailureWithPOSIXError:(NSInteger *_Nullable)posixError;

- (void)invalidate;

- (void)restoreInterfaceIfLowered;

- (NSInteger)getInterventionCount;

- (void)resetInterventionCount;

@end

NS_ASSUME_NONNULL_END
