//
//  HelperProtocol.h
//  PingWarden
//
//  XPC protocol for communication between main app and privileged helper daemon.
//  Based on james-howard/AWDLControl SMAppService architecture.
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

#import <Foundation/Foundation.h>

@protocol PingWardenHelperProtocol <NSObject>

- (void)isAWDLEnabledWithReply:(void (^_Nonnull)(BOOL enabled))reply NS_SWIFT_NAME(isAWDLEnabled(reply:));

- (void)setAWDLEnabled:(BOOL)enable withReply:(void (^_Nonnull)(BOOL success))reply NS_SWIFT_NAME(setAWDLEnabled(_:reply:));

- (void)getLastCommandFailureWithReply:(void (^_Nonnull)(NSInteger failure, NSInteger posixError))reply NS_SWIFT_NAME(getLastCommandFailure(reply:));

- (void)getAWDLStatusWithReply:(void (^_Nonnull)(NSString *_Nonnull status))reply NS_SWIFT_NAME(getAWDLStatus(reply:));

- (void)getVersionWithReply:(void (^_Nonnull)(NSString *_Nonnull version))reply NS_SWIFT_NAME(getVersion(reply:));

- (void)getAWDLInterventionCountWithReply:(void (^_Nonnull)(NSInteger count))reply NS_SWIFT_NAME(getAWDLInterventionCount(reply:));

- (void)resetAWDLInterventionCountWithReply:(void (^_Nonnull)(BOOL success))reply NS_SWIFT_NAME(resetAWDLInterventionCount(reply:));

@end
