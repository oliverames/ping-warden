//
//  main.m
//  PingWardenHelper
//
//  XPC service entry point for the privileged helper daemon.
//  Registered via SMAppService, runs as LaunchDaemon.
//  Based on james-howard/AWDLControl architecture.
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

#import <Foundation/Foundation.h>
#import <Security/Security.h>
#import <SystemConfiguration/SystemConfiguration.h>
#import <os/log.h>

#import "../Common/HelperProtocol.h"
#import "PingWardenMonitor.h"

#define LOG PingWardenHelperLog()
#define HELPER_VERSION @"4.4.4"

#define TEAM_ID @"PV3W52NDZ3"

#define EXIT_GRACE_PERIOD_SECONDS 60.0

@class PingWardenService;

static NSInteger activeConnectionCount = 0;
static dispatch_queue_t connectionCountQueue;
static BOOL isExiting = NO;
// Mutated only on the main queue.
static dispatch_source_t exitTimer = nil;
// ARC may release locals after their last use, and main() never returns from dispatch_main().
static PingWardenService *gService = nil;
static NSXPCListener *gListener = nil;

#pragma mark - Version

static NSString *helperVersionString(void) {
    NSString *bundleVersion = [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"];
    if ([bundleVersion isKindOfClass:[NSString class]] && bundleVersion.length > 0) {
        return bundleVersion;
    }
    return HELPER_VERSION;
}

#pragma mark - Console User

static uid_t consoleUserID(void) {
    uid_t uid = (uid_t)-1;
    gid_t gid = (gid_t)-1;
    CFStringRef name = SCDynamicStoreCopyConsoleUser(NULL, &uid, &gid);
    if (name) {
        CFRelease(name);
        return uid;
    }
    return (uid_t)-1;
}

#pragma mark - Code Signing Helpers

static BOOL isProperlyCodeSigned(void) {
    SecCodeRef code = NULL;
    OSStatus status = SecCodeCopySelf(kSecCSDefaultFlags, &code);
    if (status != errSecSuccess || !code) {
        os_log_fault(LOG, "SecCodeCopySelf failed: %d", (int)status);
        return NO;
    }

    SecRequirementRef requirement = NULL;
    NSString *reqString = [NSString stringWithFormat:
        @"anchor apple generic and certificate leaf[subject.OU] = \"%@\"", TEAM_ID];
    status = SecRequirementCreateWithString((__bridge CFStringRef)reqString,
                                            kSecCSDefaultFlags, &requirement);
    if (status != errSecSuccess || !requirement) {
        os_log_fault(LOG, "SecRequirementCreateWithString failed: %d", (int)status);
        CFRelease(code);
        return NO;
    }

    CFErrorRef error = NULL;
    status = SecCodeCheckValidityWithErrors(code, kSecCSDefaultFlags, requirement, &error);
    if (status != errSecSuccess) {
        NSString *detail = error ? CFBridgingRelease(CFErrorCopyDescription(error)) : @"no detail";
        os_log_fault(LOG, "Helper signature check failed: %d (%{public}@)", (int)status, detail);
    }
    if (error) CFRelease(error);
    CFRelease(code);
    CFRelease(requirement);

    return status == errSecSuccess;
}

#pragma mark - AWDLService

@interface PingWardenService : NSObject <PingWardenHelperProtocol, NSXPCListenerDelegate>

@property (strong) PingWardenMonitor *monitor;

@end

@implementation PingWardenService

- (instancetype)init {
    if (self = [super init]) {
        self.monitor = [PingWardenMonitor new];
        if (!self.monitor) {
            os_log_error(LOG, "Failed to initialize PingWardenMonitor");
            return nil;
        }
    }
    return self;
}

#pragma mark - PingWardenHelperProtocol

- (void)isAWDLEnabledWithReply:(void (^)(BOOL))reply {
    BOOL enabled = self.monitor.awdlEnabled;
    os_log_debug(LOG, "isAWDLEnabled: %d", enabled);
    reply(enabled);
}

- (void)setAWDLEnabled:(BOOL)enable withReply:(void (^)(BOOL))reply {
    os_log(LOG, "setAWDLEnabled: %d", enable);

    BOOL success = [self.monitor setAwdlEnabled:enable];
    if (!success) {
        os_log_error(LOG, "setAWDLEnabled failed: could not confirm requested state %d", enable);
    }

    reply(success);
}

- (void)getLastCommandFailureWithReply:(void (^)(NSInteger, NSInteger))reply {
    NSInteger posixError = 0;
    PingWardenCommandFailure failure = [self.monitor lastCommandFailureWithPOSIXError:&posixError];
    os_log_debug(LOG, "getLastCommandFailure: %ld errno %ld", (long)failure, (long)posixError);
    reply(failure, posixError);
}

- (void)getAWDLStatusWithReply:(void (^)(NSString *))reply {
    NSString *status = self.monitor.awdlEnabled ? @"AWDL Enabled (allowing UP)" : @"AWDL Disabled (keeping DOWN)";
    os_log_debug(LOG, "getAWDLStatus: %{public}@", status);
    reply(status);
}

- (void)getVersionWithReply:(void (^)(NSString *))reply {
    NSString *version = helperVersionString();
    os_log_debug(LOG, "getVersion: %{public}@", version);
    reply(version);
}

- (void)getAWDLInterventionCountWithReply:(void (^)(NSInteger))reply {
    NSInteger count = [self.monitor getInterventionCount];
    os_log_debug(LOG, "getAWDLInterventionCount: %ld", (long)count);
    reply(count);
}

- (void)resetAWDLInterventionCountWithReply:(void (^)(BOOL))reply {
    [self.monitor resetInterventionCount];
    os_log_debug(LOG, "resetAWDLInterventionCount called");
    reply(YES);
}

#pragma mark - Lifecycle

- (void)cancelExitTimer {
    if (exitTimer) {
        dispatch_source_cancel(exitTimer);
        exitTimer = nil;
        os_log_debug(LOG, "Exit timer cancelled - new connection established");
    }
}

- (void)scheduleExit {
    [self scheduleExitWithReason:@"All XPC connections closed"];
}

- (void)scheduleExitWithReason:(NSString *)reason {
    os_log(LOG, "%{public}@, scheduling exit in %.1f seconds", reason, EXIT_GRACE_PERIOD_SECONDS);

    [self cancelExitTimer];

    exitTimer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());

    __weak typeof(self) weakSelf = self;
    dispatch_source_set_event_handler(exitTimer, ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) {
            os_log(LOG, "Exit timer fired but service deallocated");
            exit(0);
        }

        dispatch_async(connectionCountQueue, ^{
            if (activeConnectionCount > 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    os_log(LOG, "Exit cancelled - active connection(s) present");
                });
                return;
            }
            isExiting = YES;

            dispatch_async(dispatch_get_main_queue(), ^{
                os_log(LOG, "Grace period expired, releasing AWDL and exiting");

                [strongSelf.monitor invalidate];
                [strongSelf.monitor restoreInterfaceIfLowered];

                dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                               dispatch_get_main_queue(), ^{
                    os_log(LOG, "PingWardenHelper exiting");
                    exit(0);
                });
            });
        });
    });

    dispatch_source_set_timer(exitTimer,
                              dispatch_time(DISPATCH_TIME_NOW, (int64_t)(EXIT_GRACE_PERIOD_SECONDS * NSEC_PER_SEC)),
                              DISPATCH_TIME_FOREVER, 0);
    dispatch_resume(exitTimer);
}

#pragma mark - NSXPCListenerDelegate

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)conn {
    os_log(LOG, "New XPC connection from PID %d (euid: %d)", conn.processIdentifier, conn.effectiveUserIdentifier);

    uid_t callerEUID = conn.effectiveUserIdentifier;
    uid_t myEUID = geteuid();
    uid_t consoleUID = consoleUserID();
    BOOL isConsoleUser = (consoleUID != (uid_t)-1 && callerEUID == consoleUID);
    if (callerEUID != 0 && callerEUID != myEUID && !isConsoleUser) {
        os_log_error(LOG, "Rejecting XPC connection from unexpected euid %d (helper euid %d, console uid %d)",
                     callerEUID, myEUID, consoleUID);
        return NO;
    }

    __block BOOL acceptedForCounting = NO;
    dispatch_sync(connectionCountQueue, ^{
        if (isExiting) {
            return;
        }
        activeConnectionCount++;
        acceptedForCounting = YES;
        os_log_debug(LOG, "Active connections: %ld", (long)activeConnectionCount);
    });
    if (!acceptedForCounting) {
        os_log(LOG, "Rejecting XPC connection: helper is exiting");
        return NO;
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        [self cancelExitTimer];
    });

    __weak typeof(self) weakSelf = self;

    conn.interruptionHandler = ^{
        os_log(LOG, "XPC connection interrupted");
    };

    conn.invalidationHandler = ^{
        os_log(LOG, "XPC connection invalidated");

        // Use dispatch_async to avoid deadlock
        dispatch_async(connectionCountQueue, ^{
            if (activeConnectionCount > 0) {
                activeConnectionCount--;
            } else {
                os_log_error(LOG, "XPC connection count underflow avoided");
                activeConnectionCount = 0;
            }
            os_log_debug(LOG, "Active connections after invalidation: %ld", (long)activeConnectionCount);

            if (activeConnectionCount <= 0) {
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf scheduleExit];
                });
            }
        });
    };

    conn.exportedInterface = [NSXPCInterface interfaceWithProtocol:@protocol(PingWardenHelperProtocol)];
    conn.exportedObject = self;
    [conn resume];

    return YES;
}

@end

#pragma mark - Signal Handling

static dispatch_source_t setupSignalHandler(PingWardenService *service) {
    // Block SIGTERM so we can handle it via dispatch
    signal(SIGTERM, SIG_IGN);

    dispatch_source_t signalSource = dispatch_source_create(
        DISPATCH_SOURCE_TYPE_SIGNAL,
        SIGTERM,
        0,
        dispatch_get_main_queue()
    );

    if (signalSource) {
        dispatch_source_set_event_handler(signalSource, ^{
            os_log(LOG, "Received SIGTERM via dispatch, performing graceful shutdown");
            if (service && service.monitor) {
                [service.monitor invalidate];
                [service.monitor restoreInterfaceIfLowered];
            }
            os_log(LOG, "PingWardenHelper exiting due to SIGTERM");
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.1 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                exit(0);
            });
        });
        dispatch_resume(signalSource);
    }

    return signalSource;
}

#pragma mark - Refusing Service

// Exiting before check-in leaves a client's message queued while launchd respawns the helper under throttling.
@interface PingWardenRefusingDelegate : NSObject <NSXPCListenerDelegate>
@property (copy) NSString *reason;
@end

@implementation PingWardenRefusingDelegate

- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)conn {
    os_log_error(LOG, "Rejecting XPC connection from PID %d: %{public}@", conn.processIdentifier, self.reason);
    return NO;
}

@end

static PingWardenRefusingDelegate *gRefusingDelegate = nil;

static void runRefusingService(NSXPCListener *listener, NSString *reason) __attribute__((noreturn));
static void runRefusingService(NSXPCListener *listener, NSString *reason) {
    os_log_fault(LOG, "Refusing to serve: %{public}@", reason);
    gRefusingDelegate = [PingWardenRefusingDelegate new];
    gRefusingDelegate.reason = reason;
    gListener = listener;
    listener.delegate = gRefusingDelegate;
    [listener activate];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(EXIT_GRACE_PERIOD_SECONDS * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        os_log(LOG, "PingWardenHelper exiting after refusing to serve");
        exit(EXIT_FAILURE);
    });
    dispatch_main();
}

#pragma mark - Main

int main(int argc, const char * argv[]) {
    @autoreleasepool {
        // With the next line, shows how long the signature check holds up the first reply.
        os_log(LOG, "PingWardenHelper launched");
        BOOL isSigned = isProperlyCodeSigned();
        os_log(LOG, "PingWardenHelper v%{public}@ starting (%{public}s)",
               helperVersionString(), isSigned ? "signed" : "unsigned/ad-hoc");

        connectionCountQueue = dispatch_queue_create("com.amesvt.pingwarden.helper.connectionCount",
                                                     DISPATCH_QUEUE_SERIAL);

        // The service name must match the MachServices key in the plist.
        NSXPCListener *listener = [[NSXPCListener alloc] initWithMachServiceName:@"com.amesvt.pingwarden.xpc"];

        if (!listener) {
            os_log_error(LOG, "Failed to create XPC listener - Mach service may not be registered");
            os_log_error(LOG, "Ensure the helper plist is in Contents/Library/LaunchDaemons/");
            return EXIT_FAILURE;
        }

        // A root daemon must never downgrade to UID-only authorization.
        if (!isSigned) {
            runRefusingService(listener, @"helper code signature validation failed");
        }

        NSString *requirement = [NSString stringWithFormat:
            @"anchor apple generic "
            @"and (identifier \"com.amesvt.pingwarden\" or identifier \"com.amesvt.pingwarden.widget\") "
            @"and certificate leaf[subject.OU] = \"%@\"", TEAM_ID];
        if (@available(macOS 13.0, *)) {
            listener.connectionCodeSigningRequirement = requirement;
            os_log(LOG, "Enforcing code signing requirement for XPC connections (app and widget)");
        } else {
            runRefusingService(listener, @"connection signing requirements are unavailable");
        }

        PingWardenService *service = [PingWardenService new];
        if (!service) {
            runRefusingService(listener, @"the AWDL monitor could not initialize");
        }

        gService = service;
        gListener = listener;

        dispatch_source_t signalSource = setupSignalHandler(service);
        if (!signalSource) {
            os_log_error(LOG, "Failed to set up signal handler - graceful SIGTERM handling disabled");
        }
        (void)signalSource;  // Suppress unused variable warning - dispatch retains internally

        listener.delegate = service;
        [listener activate];

        os_log(LOG, "XPC listener activated on com.amesvt.pingwarden.xpc");

        // A peer the signing requirement rejects never reaches the delegate, so arm the idle exit now.
        [service scheduleExitWithReason:@"Helper started"];

        os_log(LOG, "Entering run loop");

        dispatch_main();
    }
}
