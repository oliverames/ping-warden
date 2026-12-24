//
//  PingWardenMonitor.m
//  PingWardenHelper
//
//  Core AWDL monitoring using AF_ROUTE socket.
//  Based on james-howard/AWDLControl and jamestut/awdlkiller.
//
//  Copyright (c) 2025-2026 Oliver Ames. All rights reserved.
//  Licensed under the MIT License.
//

#import "PingWardenMonitor.h"

#import <sys/types.h>
#import <sys/ioctl.h>
#import <sys/socket.h>
#import <net/if.h>
#import <net/if_dl.h>
#import <net/route.h>
#import <unistd.h>
#import <poll.h>
#import <errno.h>
#import <err.h>
#import <fcntl.h>
#import <string.h>
#import <stdatomic.h>

#define LOG PingWardenHelperLog()

os_log_t PingWardenHelperLog(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        log = os_log_create("com.amesvt.pingwarden", "helper");
    });
    return log;
}

static const char *TARGETIFNAM = "awdl0";

_Static_assert(sizeof("awdl0") <= IFNAMSIZ, "TARGETIFNAM must fit in IFNAMSIZ");

#define RTMSG_BUFFER_SIZE 512

// The default AF_ROUTE receive buffer is 8 KB, about 64 messages; the kernel drops overflow silently.
#define RTSOCK_RECEIVE_BUFFER_BYTES (256 * 1024)

#define DEFAULT_RECONCILE_INTERVAL_MS 5000
#define DEFAULT_RETRY_INTERVAL_MS 250

// macOS can still show, or put back, the old flags for a moment after a change.
#define CONFIRM_RETRIES 5
#define CONFIRM_RETRY_INTERVAL_US (50 * 1000)

// /var/run is cleared at boot, so a marker found at startup means an earlier helper died mid-session.
#define DEFAULT_LOWERED_MARKER_PATH @"/var/run/com.amesvt.pingwarden.helper.awdl-lowered"

#define INTERVENTION_LOG_BURST 10
#define INTERVENTION_LOG_EVERY 100

#define INVALID_FD (-1)

@interface PingWardenMonitor () {
    int _msgfds[2];

    atomic_bool _threadRunning;

    atomic_bool _awdlEnabledAtomic;

    atomic_bool _enforcementPending;

    // awdl0 disappeared while this helper had it lowered; raise it once it returns.
    atomic_bool _restorePending;

    dispatch_semaphore_t _ioctlThreadExitSemaphore;
    NSLock *_interfaceLock;
    BOOL _invalidating;

    // Guarded by _interfaceLock.
    BOOL _loweredByHelper;
    BOOL _loggedMissingInterface;
    // Guarded by _interfaceLock.
    PingWardenCommandFailure _ifconfigFailure;
    int _ifconfigErrno;
    PingWardenCommandFailure _lastCommandFailure;
    int _lastCommandErrno;
    atomic_bool _routeSocketBroken;

    atomic_long _interventionCount;
}

@property NSThread *ioctlThread;

@property int iocfd;

@property int rtfd;

@property (copy) NSString *loweredMarkerPath;

@property int reconcileIntervalMs;
@property int retryIntervalMs;

@end

@implementation PingWardenMonitor

- (instancetype)init {
    return [self initWithLoweredMarkerPath:DEFAULT_LOWERED_MARKER_PATH];
}

- (instancetype)initWithLoweredMarkerPath:(NSString *)markerPath {
    if (self = [super init]) {
        _interfaceLock = [NSLock new];
        _loweredMarkerPath = [markerPath copy];
        _reconcileIntervalMs = DEFAULT_RECONCILE_INTERVAL_MS;
        _retryIntervalMs = DEFAULT_RETRY_INTERVAL_MS;
        _rtfd = INVALID_FD;
        _iocfd = INVALID_FD;
        _msgfds[0] = INVALID_FD;
        _msgfds[1] = INVALID_FD;
        atomic_store(&_threadRunning, false);
        atomic_store(&_enforcementPending, false);
        atomic_store(&_restorePending, false);
        atomic_store(&_routeSocketBroken, false);

        atomic_store(&_interventionCount, 0);

        atomic_store(&_awdlEnabledAtomic, true);

        _rtfd = socket(AF_ROUTE, SOCK_RAW, 0);
        if (_rtfd < 0) {
            os_log_error(LOG, "Error creating AF_ROUTE socket: %d (%s)", errno, strerror(errno));
            [self cleanupFileDescriptors];
            return nil;
        }
        if (fcntl(_rtfd, F_SETFL, O_NONBLOCK) < 0) {
            os_log_error(LOG, "Error setting nonblock on AF_ROUTE socket: %d (%s)", errno, strerror(errno));
            [self cleanupFileDescriptors];
            return nil;
        }
        int receiveBuffer = RTSOCK_RECEIVE_BUFFER_BYTES;
        if (setsockopt(_rtfd, SOL_SOCKET, SO_RCVBUF, &receiveBuffer, sizeof(receiveBuffer)) < 0) {
            os_log_info(LOG, "Could not enlarge the AF_ROUTE receive buffer: %d (%s)", errno, strerror(errno));
        }

        _iocfd = socket(AF_INET, SOCK_DGRAM, 0);
        if (_iocfd < 0) {
            os_log_error(LOG, "Error creating AF_INET socket: %d (%s)", errno, strerror(errno));
            [self cleanupFileDescriptors];
            return nil;
        }

        if (0 != pipe(_msgfds)) {
            os_log_error(LOG, "Error creating pipe: %d (%s)", errno, strerror(errno));
            [self cleanupFileDescriptors];
            return nil;
        }
        // Non-blocking so XPC handler threads cannot hang behind a full control pipe.
        if (fcntl(_msgfds[0], F_SETFL, O_NONBLOCK) < 0) {
            os_log_error(LOG, "Error setting nonblock on pipe read fd: %d (%s)", errno, strerror(errno));
            [self cleanupFileDescriptors];
            return nil;
        }
        if (fcntl(_msgfds[1], F_SETFL, O_NONBLOCK) < 0) {
            os_log_error(LOG, "Error setting nonblock on pipe write fd: %d (%s)", errno, strerror(errno));
            [self cleanupFileDescriptors];
            return nil;
        }

        [self restoreAfterUncleanExitIfNeeded];

        _ioctlThreadExitSemaphore = dispatch_semaphore_create(0);
        _ioctlThread = [[NSThread alloc] initWithTarget:self selector:@selector(pollIoctl) object:nil];
        _ioctlThread.name = @"PingWardenMonitor.pollIoctl";
        _ioctlThread.qualityOfService = NSQualityOfServiceUserInteractive;
        atomic_store(&_threadRunning, true);
        [_ioctlThread start];

        os_log(LOG, "PingWardenMonitor initialized successfully");
    }
    return self;
}

- (void)cleanupFileDescriptors {
    [_interfaceLock lock];
    if (_iocfd != INVALID_FD) {
        close(_iocfd);
        _iocfd = INVALID_FD;
    }
    if (_rtfd != INVALID_FD) {
        close(_rtfd);
        _rtfd = INVALID_FD;
    }
    if (_msgfds[0] != INVALID_FD) {
        close(_msgfds[0]);
        _msgfds[0] = INVALID_FD;
    }
    if (_msgfds[1] != INVALID_FD) {
        close(_msgfds[1]);
        _msgfds[1] = INVALID_FD;
    }
    [_interfaceLock unlock];
}

#pragma mark - Lowered-interface marker

- (BOOL)loweredMarkerExists {
    NSString *path = self.loweredMarkerPath;
    return path.length > 0 && access(path.fileSystemRepresentation, F_OK) == 0;
}

/// Caller holds _interfaceLock.
- (void)recordLoweredLocked {
    if (_loweredByHelper) return;
    _loweredByHelper = YES;
    NSString *path = self.loweredMarkerPath;
    if (path.length == 0) return;
    int fd = open(path.fileSystemRepresentation, O_WRONLY | O_CREAT | O_NOFOLLOW | O_CLOEXEC, 0644);
    if (fd < 0) {
        os_log_error(LOG, "Could not write the lowered-interface marker: %d (%s)", errno, strerror(errno));
        return;
    }
    close(fd);
}

/// Caller holds _interfaceLock.
- (void)clearLoweredLocked {
    _loweredByHelper = NO;
    NSString *path = self.loweredMarkerPath;
    if (path.length == 0) return;
    if (unlink(path.fileSystemRepresentation) < 0 && errno != ENOENT) {
        os_log_error(LOG, "Could not remove the lowered-interface marker: %d (%s)", errno, strerror(errno));
    }
}

- (void)restoreAfterUncleanExitIfNeeded {
    if (![self loweredMarkerExists]) return;
    os_log(LOG, "An earlier helper left awdl0 down; restoring it before serving");
    [_interfaceLock lock];
    if (![self ifconfig:YES]) {
        BOOL missing = _ifconfigErrno == ENXIO;
        atomic_store(&_restorePending, missing);
        os_log_error(LOG, "Could not restore awdl0 after an unclean exit; will retry %{public}s",
                     missing ? "when it returns" : "on the next launch");
    }
    [_interfaceLock unlock];
}

#pragma mark - Interface control

- (BOOL)ifconfig:(BOOL)up {
    struct ifreq ifr = {0};
    strlcpy(ifr.ifr_name, TARGETIFNAM, IFNAMSIZ);
    _ifconfigFailure = PingWardenCommandFailureNone;
    _ifconfigErrno = 0;

    if (ioctl(_iocfd, SIOCGIFFLAGS, &ifr) < 0) {
        _ifconfigErrno = errno;
        _ifconfigFailure = PingWardenCommandFailureReadFailed;
        os_log_error(LOG, "Error getting current interface flags: %d (%s)", _ifconfigErrno, strerror(_ifconfigErrno));
        return NO;
    }

    if ((ifr.ifr_flags & IFF_UP) && !up) {
        ifr.ifr_flags &= ~IFF_UP;
        if (ioctl(_iocfd, SIOCSIFFLAGS, &ifr) < 0) {
            _ifconfigErrno = errno;
            _ifconfigFailure = PingWardenCommandFailureWriteFailed;
            os_log_error(LOG, "Error bringing interface down: %d (%s)", _ifconfigErrno, strerror(_ifconfigErrno));
            return NO;
        } else {
            os_log_debug(LOG, "Brought awdl0 DOWN");
            [self recordLoweredLocked];
        }
    } else if (!(ifr.ifr_flags & IFF_UP) && up) {
        ifr.ifr_flags |= IFF_UP;
        if (ioctl(_iocfd, SIOCSIFFLAGS, &ifr) < 0) {
            _ifconfigErrno = errno;
            _ifconfigFailure = PingWardenCommandFailureWriteFailed;
            os_log_error(LOG, "Error bringing interface up: %d (%s)", _ifconfigErrno, strerror(_ifconfigErrno));
            return NO;
        } else {
            os_log_debug(LOG, "Brought awdl0 UP");
        }
    }
    if (ioctl(_iocfd, SIOCGIFFLAGS, &ifr) < 0) {
        _ifconfigErrno = errno;
        _ifconfigFailure = PingWardenCommandFailureConfirmReadFailed;
        os_log_error(LOG, "Error confirming interface flags: %d (%s)", _ifconfigErrno, strerror(_ifconfigErrno));
        return NO;
    }
    BOOL confirmed = !!(ifr.ifr_flags & IFF_UP) == up;
    if (confirmed && up) {
        [self clearLoweredLocked];
    }
    if (!confirmed) {
        os_log_error(LOG, "awdl0 flags read back %{public}s after a request for %{public}s",
                     (ifr.ifr_flags & IFF_UP) ? "up" : "down", up ? "up" : "down");
        _ifconfigFailure = PingWardenCommandFailureNotConfirmed;
    }
    return confirmed;
}

// Caller holds _interfaceLock.
- (BOOL)enforceBlockingForFlagsLocked:(int)flags {
    if (_invalidating || !atomic_load(&_threadRunning) ||
        atomic_load(&_awdlEnabledAtomic) || !(flags & IFF_UP)) {
        return YES;
    }
    long count = atomic_fetch_add(&_interventionCount, 1) + 1;
    if (count <= INTERVENTION_LOG_BURST || count % INTERVENTION_LOG_EVERY == 0) {
        os_log(LOG, "AWDL intervention attempt #%ld", count);
    } else {
        os_log_debug(LOG, "AWDL intervention attempt #%ld", count);
    }
    return [self ifconfig:NO];
}

- (void)handleInterfaceFlags:(int)flags {
    [_interfaceLock lock];
    atomic_store(&_enforcementPending, ![self enforceBlockingForFlagsLocked:flags]);
    [_interfaceLock unlock];
}

// Route messages only say "look now": the kernel drops them silently when the socket buffer fills.
- (void)reconcileInterface {
    [_interfaceLock lock];
    BOOL pending = NO;
    BOOL blocking = !atomic_load(&_awdlEnabledAtomic);
    if (!_invalidating && atomic_load(&_threadRunning) && (blocking || atomic_load(&_restorePending))) {
        struct ifreq ifr = {0};
        strlcpy(ifr.ifr_name, TARGETIFNAM, IFNAMSIZ);
        if (ioctl(_iocfd, SIOCGIFFLAGS, &ifr) < 0) {
            if (errno == ENXIO) {
                if (!_loggedMissingInterface) {
                    os_log(LOG, "awdl0 does not exist right now; waiting for it");
                    _loggedMissingInterface = YES;
                }
            } else {
                os_log_error(LOG, "Error reading awdl0 flags during reconcile: %d (%s)", errno, strerror(errno));
                pending = blocking;
            }
        } else {
            _loggedMissingInterface = NO;
            if (blocking) {
                pending = ![self enforceBlockingForFlagsLocked:ifr.ifr_flags];
            } else if ([self ifconfig:YES]) {
                atomic_store(&_restorePending, false);
                os_log(LOG, "awdl0 returned; restored it");
            }
        }
    }
    atomic_store(&_enforcementPending, pending);
    [_interfaceLock unlock];
}

#pragma mark - Poll thread

- (BOOL)drainRouteSocket {
    uint8_t rtmsgbuff[RTMSG_BUFFER_SIZE];
    for (;;) {
        ssize_t len = read(_rtfd, rtmsgbuff, sizeof(rtmsgbuff));
        if (len > 0) continue;
        if (len < 0 && errno == EINTR) continue;
        if (len < 0 && errno == EAGAIN) return YES;
        if (len == 0) {
            os_log_error(LOG, "AF_ROUTE socket closed");
        } else {
            os_log_error(LOG, "Error reading AF_ROUTE socket: %d (%s)", errno, strerror(errno));
        }
        return NO;
    }
}

- (BOOL)drainControlPipe {
    char msg = 0;
    for (;;) {
        ssize_t len = read(_msgfds[0], &msg, 1);
        if (len < 0) {
            if (errno == EINTR) continue;
            if (errno != EAGAIN) {
                os_log_error(LOG, "Error reading message pipe: %d (%s)", errno, strerror(errno));
            }
            return NO;
        }
        if (len == 0) return NO;
        switch (msg) {
            case 'Q':
                os_log(LOG, "Received quit message");
                return YES;
            case 'W':
                break;
            default:
                os_log_debug(LOG, "Unknown message: %c", msg);
                break;
        }
    }
}

- (void)pollIoctl {
    os_log(LOG, "pollIoctl thread started");

    BOOL quit = NO;
    int consecutivePollErrors = 0;

    while (!quit) {
        @autoreleasepool {
            BOOL blocking = !atomic_load(&_awdlEnabledAtomic);
            BOOL watchRoutes = blocking && !atomic_load(&_routeSocketBroken);
            int timeout = -1;
            if (blocking || atomic_load(&_restorePending)) {
                timeout = atomic_load(&_enforcementPending) ? self.retryIntervalMs : self.reconcileIntervalMs;
            }

            struct pollfd fds[] = {
                { .fd = _msgfds[0], .events = POLLIN, .revents = 0 },
                { .fd = _rtfd, .events = POLLIN, .revents = 0 },
            };

            int ready = poll(fds, watchRoutes ? 2 : 1, timeout);
            if (ready < 0) {
                if (errno == EINTR) {
                    continue;
                }
                consecutivePollErrors++;
                if (consecutivePollErrors == 1 || consecutivePollErrors % 100 == 0) {
                    os_log_fault(LOG, "Poll error %d (%s), attempt %d; retrying",
                                 errno, strerror(errno), consecutivePollErrors);
                }
                usleep(100 * 1000);
                continue;
            }
            consecutivePollErrors = 0;

            if (ready == 0) {
                [self reconcileInterface];
                continue;
            }

            if (watchRoutes && fds[1].revents) {
                if (![self drainRouteSocket] || (fds[1].revents & (POLLERR | POLLHUP | POLLNVAL))) {
                    os_log_error(LOG, "AF_ROUTE socket failed; falling back to periodic checks");
                    atomic_store(&_routeSocketBroken, true);
                }
                [self reconcileInterface];
            }

            if (fds[0].revents) {
                quit = [self drainControlPipe];
            }
        }
    }

    atomic_store(&_threadRunning, false);
    dispatch_semaphore_signal(_ioctlThreadExitSemaphore);
    os_log(LOG, "pollIoctl thread exiting");
}

- (BOOL)writeMessageToPipe:(const char *)msg {
    if (_msgfds[1] == INVALID_FD) {
        os_log_error(LOG, "Cannot write to pipe: fd is invalid");
        return NO;
    }

    for (int retry = 0; retry < 3; retry++) {
        ssize_t written = write(_msgfds[1], msg, 1);
        if (written == 1) {
            return YES;
        }
        if (written < 0) {
            if (errno == EINTR) {
                os_log_debug(LOG, "Write interrupted, retrying (attempt %d)", retry + 1);
                continue;
            }
            os_log_error(LOG, "Error writing to message pipe: %d (%s)", errno, strerror(errno));
            return NO;
        }
        os_log_info(LOG, "Partial write to message pipe: wrote %zd bytes", written);
    }
    os_log_error(LOG, "Failed to write message after 3 retries");
    return NO;
}

// A full pipe already holds a pending wake, so EAGAIN is not an error here.
- (void)wakePoller {
    if (_msgfds[1] == INVALID_FD) return;
    const char msg = 'W';
    ssize_t written;
    do {
        written = write(_msgfds[1], &msg, 1);
    } while (written < 0 && errno == EINTR);
    if (written < 0 && errno != EAGAIN) {
        os_log_error(LOG, "Could not wake the poll thread: %d (%s)", errno, strerror(errno));
    }
}

#pragma mark - Public API

- (BOOL)awdlEnabled {
    [_interfaceLock lock];
    BOOL enabled = YES;
    if (!_invalidating && atomic_load(&_threadRunning) &&
        !atomic_load(&_awdlEnabledAtomic)) {
        struct ifreq ifr = {0};
        strlcpy(ifr.ifr_name, TARGETIFNAM, IFNAMSIZ);
        if (ioctl(_iocfd, SIOCGIFFLAGS, &ifr) < 0) {
            enabled = errno != ENXIO;
        } else if (ifr.ifr_flags & IFF_UP) {
            enabled = ![self enforceBlockingForFlagsLocked:ifr.ifr_flags];
        } else {
            enabled = NO;
        }
    }
    [_interfaceLock unlock];
    return enabled;
}

- (BOOL)setAwdlEnabled:(BOOL)enabled {
    [_interfaceLock lock];
    if (_invalidating || (!enabled && !atomic_load(&_threadRunning))) {
        os_log_error(LOG, "Cannot set AWDL state to %d: monitor thread is not running", enabled);
        _lastCommandFailure = _invalidating
            ? PingWardenCommandFailureShuttingDown
            : PingWardenCommandFailureMonitorStopped;
        _lastCommandErrno = 0;
        [_interfaceLock unlock];
        return NO;
    }
    BOOL success = [self ifconfig:enabled];
    for (int retry = 0; !success && _ifconfigFailure == PingWardenCommandFailureNotConfirmed &&
         retry < CONFIRM_RETRIES; retry++) {
        usleep(CONFIRM_RETRY_INTERVAL_US);
        success = [self ifconfig:enabled];
    }
    BOOL missing = !success && _ifconfigErrno == ENXIO;
    if (missing) {
        // The reconcile pass lowers awdl0 if it appears while blocking, or raises it if this helper left it down.
        os_log(LOG, "awdl0 does not exist; accepting the request for %{public}s", enabled ? "up" : "down");
        success = YES;
    }
    _lastCommandFailure = success ? PingWardenCommandFailureNone : _ifconfigFailure;
    _lastCommandErrno = success ? 0 : _ifconfigErrno;
    if (success) {
        atomic_store(&_awdlEnabledAtomic, enabled);
        atomic_store(&_enforcementPending, false);
        atomic_store(&_restorePending,
                     missing && enabled && (_loweredByHelper || [self loweredMarkerExists]));
    }
    [_interfaceLock unlock];
    if (success) {
        [self wakePoller];
    }
    return success;
}

- (PingWardenCommandFailure)lastCommandFailureWithPOSIXError:(NSInteger *)posixError {
    [_interfaceLock lock];
    PingWardenCommandFailure failure = _lastCommandFailure;
    if (posixError) *posixError = _lastCommandErrno;
    [_interfaceLock unlock];
    return failure;
}

- (void)restoreInterfaceIfLowered {
    [_interfaceLock lock];
    atomic_store(&_awdlEnabledAtomic, true);
    BOOL lowered = _loweredByHelper || [self loweredMarkerExists];
    if (!lowered) {
        os_log_debug(LOG, "awdl0 was not lowered by the helper; leaving it as macOS set it");
        [_interfaceLock unlock];
        return;
    }

    int fd = socket(AF_INET, SOCK_DGRAM, 0);
    if (fd < 0) {
        os_log_error(LOG, "restoreInterfaceIfLowered: socket failed: %d (%s)", errno, strerror(errno));
        [_interfaceLock unlock];
        return;
    }

    struct ifreq ifr = {0};
    strlcpy(ifr.ifr_name, TARGETIFNAM, IFNAMSIZ);
    if (ioctl(fd, SIOCGIFFLAGS, &ifr) < 0) {
        os_log_error(LOG, "restoreInterfaceIfLowered: SIOCGIFFLAGS failed: %d (%s)", errno, strerror(errno));
        close(fd);
        [_interfaceLock unlock];
        return;
    }

    BOOL up = !!(ifr.ifr_flags & IFF_UP);
    if (!up) {
        ifr.ifr_flags |= IFF_UP;
        if (ioctl(fd, SIOCSIFFLAGS, &ifr) < 0) {
            os_log_error(LOG, "restoreInterfaceIfLowered: SIOCSIFFLAGS failed: %d (%s)", errno, strerror(errno));
        } else {
            up = YES;
            os_log(LOG, "Restored awdl0 UP via direct ioctl before exit");
        }
    }
    if (up) {
        [self clearLoweredLocked];
    }
    close(fd);
    [_interfaceLock unlock];
}

- (void)invalidate {
    os_log(LOG, "PingWardenMonitor invalidating...");
    [_interfaceLock lock];
    _invalidating = YES;
    atomic_store(&_awdlEnabledAtomic, true);
    [_interfaceLock unlock];

    if (atomic_load(&_threadRunning) && _msgfds[1] != INVALID_FD) {
        if (![self writeMessageToPipe:"Q"]) {
            os_log_error(LOG, "Failed to send quit message to pipe - thread may not exit cleanly");
        }

        dispatch_time_t timeout = dispatch_time(DISPATCH_TIME_NOW, (int64_t)(5.0 * NSEC_PER_SEC));
        long result = dispatch_semaphore_wait(_ioctlThreadExitSemaphore, timeout);
        if (result != 0) {
            os_log_error(LOG, "Timeout waiting for pollIoctl thread to exit");
            atomic_store(&_threadRunning, false);
            // Deliberately leak the fds: the poller may still be blocked in poll()/read() on them.
            os_log(LOG, "PingWardenMonitor invalidated (fds leaked pending process exit)");
            return;
        }
    }

    [self cleanupFileDescriptors];

    os_log(LOG, "PingWardenMonitor invalidated");
}

- (void)dealloc {
    if (atomic_load(&_threadRunning)) {
        [self invalidate];
    } else {
        [self cleanupFileDescriptors];
    }
}

#pragma mark - Intervention Counter

- (NSInteger)getInterventionCount {
    return (NSInteger)atomic_load(&_interventionCount);
}

- (void)resetInterventionCount {
    atomic_store(&_interventionCount, 0);
    os_log(LOG, "Intervention counter reset to 0");
}

@end
