#import "SinchPush.h"

#import <React/RCTEventEmitter.h>
#import <React/RCTLog.h>
#import <UIKit/UIKit.h>
#import <UserNotifications/UserNotifications.h>

#ifdef RCT_NEW_ARCH_ENABLED
#import <RNSinchPushSpec/RNSinchPushSpec.h>
#endif

// The Swift socket client (RN-032). The generated header's name is derived from
// the pod name, so it is probed rather than assumed: a host that has not
// re-run `pod install` since the Swift target appeared still compiles, and the
// socket methods degrade to the pre-RN-032 behaviour instead of failing the
// whole app build on an import.
#if __has_include(<react_native_sinch_push/react_native_sinch_push-Swift.h>)
#import <react_native_sinch_push/react_native_sinch_push-Swift.h>
#define SINCH_PUSH_SWIFT_AVAILABLE 1
#elif __has_include("react_native_sinch_push-Swift.h")
#import "react_native_sinch_push-Swift.h"
#define SINCH_PUSH_SWIFT_AVAILABLE 1
#endif

static NSString *const kSinchPushTokenNotification = @"SinchPushTokenNotification";
static NSString *const kSinchPushMessageNotification = @"SinchPushMessageNotification";
// Spelled out because a build without the Swift target has no generated header to read it from.
static NSString *const kSinchPushReportQueuedNotification = @"SinchPushReportQueuedNotification";

static NSString *const kEventTokenReceived = @"SinchPush:onTokenReceived";
static NSString *const kEventPushReceived = @"SinchPush:onPushReceived";
static NSString *const kEventSocketMessage = @"SinchPush:onSocketMessage";
static NSString *const kEventSocketState = @"SinchPush:onSocketState";
static NSString *const kEventReportQueued = @"SinchPush:onReportQueued";
/** An OTP push or relay message arrived; body `{messageId}`. A hint only: JS fetches the request. */
static NSString *const kEventOtpHint = @"SinchPush:onOtpHint";
/** iOS: `UIScreen.isCaptured` changed while the OTP screen is secured; body `{captured: BOOL}` (D31). */
static NSString *const kEventOtpScreenCaptured = @"SinchPush:onOtpScreenCaptured";
/** Tag of the opaque cover view put over each window while the app is inactive (D31). */
static const NSInteger kOtpCoverTag = 0x51C0DE;

/** Banner, list and sound: what a foreground notification presents unless it is suppressed. */
static UNNotificationPresentationOptions SinchPushDefaultPresentationOptions(void) {
  if (@available(iOS 14.0, *)) {
    return UNNotificationPresentationOptionBanner | UNNotificationPresentationOptionList |
           UNNotificationPresentationOptionSound;
  }
  return UNNotificationPresentationOptionAlert | UNNotificationPresentationOptionSound;
}
/** A background push left a DELIVERED report for JS to flush; JS answers `completeBackgroundWake`. */
static NSString *const kEventBackgroundWake = @"SinchPushBackgroundWake";

// A wake caused only by a pending E2EE re-send flag costs up to the whole JS wake deadline. A flag that cannot clear
// yet (no key to offer before first unlock, no identity) must not cost that on every push: one such wake per interval.
static NSString *const kSinchPushResubscribeWakeAtKey = @"SinchPushE2eeResubscribeWakeAt";
static const NSTimeInterval kSinchPushResubscribeWakeInterval = 15 * 60;

static BOOL SinchPushTakeResubscribeWake(void) {
  NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
  id last = [defaults objectForKey:kSinchPushResubscribeWakeAtKey];
  NSDate *now = [NSDate date];
  if ([last isKindOfClass:NSDate.class]) {
    NSTimeInterval since = [now timeIntervalSinceDate:(NSDate *)last];
    // A clock that went backwards (since < 0) does not block the wake.
    if (since >= 0 && since < kSinchPushResubscribeWakeInterval) return NO;
  }
  [defaults setObject:now forKey:kSinchPushResubscribeWakeAtKey];
  return YES;
}

/** iOS gives a background fetch ~30 s; the handler must be called before then. */
static const NSTimeInterval kBackgroundWakeTimeoutSeconds = 25.0;

/**
 * How long a wake waits for JS to add its listener. If none appears (JS not
 * loaded, or the app never subscribes) the handler completes `.noData` at once:
 * iOS throttles apps that burn their fetch time. Once the wake has been emitted
 * to JS only `kBackgroundWakeTimeoutSeconds` applies.
 */
static const NSTimeInterval kBackgroundWakeListenerGraceSeconds = 6.0;

/** userInfo key the Swift poster stamps on a socket notification (RN-019). */
static NSString *const kSocketNotificationMessageId = @"messageId";
static NSString *const kSocketNotificationSource = @"source";
static NSString *const kSocketNotificationSourceValue = @"socket";

static NSDictionary *gLatestToken = nil;

// Background wakes (see +didReceiveRemoteNotification:fetchCompletionHandler:).
// Class-level and main-queue-only: the AppDelegate callback can arrive before
// the module instance exists (cold background launch) and must still be answered.
static NSMutableDictionary<NSString *, void (^)(UIBackgroundFetchResult)> *gWakeHandlers = nil;
/** Wakes that have no JS listener yet; flushed by `addListener:` for the wake event. */
static NSMutableArray<NSString *> *gPendingWakeIds = nil;
/** The module instance whose JS currently listens for events. */
static __weak SinchPush *gWakeListener = nil;

static void SinchPushRunOnMain(void (^block)(void)) {
  if ([NSThread isMainThread]) {
    block();
  } else {
    dispatch_async(dispatch_get_main_queue(), block);
  }
}

/** Calls and forgets the wake's completion handler. Main queue only; no-op if already answered. */
static void SinchPushFinishWake(NSString *wakeId, UIBackgroundFetchResult result) {
  void (^handler)(UIBackgroundFetchResult) = gWakeHandlers[wakeId];
  if (handler == nil) {
    return;
  }
  [gWakeHandlers removeObjectForKey:wakeId];
  [gPendingWakeIds removeObject:wakeId];
  NSLog(@"[SinchPush] background wake %@ completed (%@)", wakeId,
             result == UIBackgroundFetchResultNewData ? @"newData" : @"noData");
  handler(result);
}

#ifdef SINCH_PUSH_SWIFT_AVAILABLE
/**
 * Set (main queue) when the module installed its own notification delegate. From then on the module routes the taps, and
 * the early delegate, which another library's delegate may still forward to, only forwards (H19, no second route).
 */
static BOOL gSinchPushModuleOwnsDelegate = NO;

/**
 * S7: the one handoff of a default-action OTP tap, used by both delegates: emitted to JS's ready OTP
 * hint listener, else kept for consumeLaunchOtpHint. One lock decides (SinchPushLaunchOtpHint).
 */
static void SinchPushHandOffOtpTap(NSDictionary *userInfo, BOOL isRemote) {
  [SinchPushE2ee handOffOtpTap:userInfo isRemote:isRemote emit:^{
    [[SinchPushSocket sharedInstance] emitOtpHintWithUserInfo:userInfo];
  }];
}

// Declared here for the helper below; defined in the module's implementation.
@interface SinchPush (SinchPushTapMessage)
+ (NSDictionary *)messageDictFromUserInfo:(NSDictionary *)userInfo source:(NSString *)source;
@end

/**
 * H19 (R1): the one routing of a tap on a sealed push, used by both delegates (the early one sees a cold-start tap before
 * JS and the module exist; the mode is persisted, so `resolveTap` works there). Does DELIVERED (M8), the open or the tapped
 * fetch, and the retry entry, then hands the content to JS: the OTP hint path for an OTP, else a message that JS gets once
 * its push listener is ready (`SinchPushLaunchTaps`: emitted at once when ready, else kept). `emit` is the module's own
 * emit, `nil` for the early delegate, which always keeps it. Only the default action of a non-socket notification.
 */
static void SinchPushRouteSealedTap(UNNotificationResponse *response, NSDictionary *userInfo,
                                    BOOL isPushTrigger, void (^emit)(NSDictionary *message)) {
  if (![response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier]) { return; }
  NSDictionary *tapped = [SinchPushE2ee resolveTap:(userInfo ?: @{})
                                          isRemote:isPushTrigger
                                 requestIdentifier:response.notification.request.identifier
                                             title:response.notification.request.content.title
                                              body:response.notification.request.content.body];
  if (!tapped) { return; }
  NSDictionary *tappedInfo = tapped[@"userInfo"];
  NSString *generation = tapped[@"generation"];
  if ([SinchPushOtpPolicy isOtpPayload:tappedInfo]) {
    // A sealed push that opened to an OTP: the OTP path only, never the generic event (S2, K4).
    [SinchPushE2ee handOffOpenedOtpTap:tappedInfo generation:generation emit:^{
      [[SinchPushSocket sharedInstance] emitOtpHintWithUserInfo:tappedInfo];
    }];
    return;
  }
  NSMutableDictionary *message = [[SinchPush messageDictFromUserInfo:tappedInfo source:@"apns"] mutableCopy];
  if (tapped[@"title"]) message[@"title"] = tapped[@"title"];
  if (tapped[@"body"]) message[@"body"] = tapped[@"body"];
  // R2: a tap is told apart from a receipt, so a host can drop the message it holds already for this id.
  message[@"tapped"] = @YES;
  void (^emitNow)(void) = nil;
  if (emit) { emitNow = ^{ emit(message); }; }
  [SinchPushE2ee handOffOpenedTap:message generation:generation emit:emitNow];
}
#endif

static BOOL SinchPushDeliverCurrentNotification(UNNotification *notification, void (^deliver)(void)) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  return [SinchPushE2ee withCurrentNotification:(notification.request.content.userInfo ?: @{})
                                       isRemote:[notification.request.trigger isKindOfClass:[UNPushNotificationTrigger class]]
                                        perform:deliver];
#else
  deliver();
  return YES;
#endif
}

static void SinchPushPresentCurrentNotification(UNNotification *notification, UNNotificationPresentationOptions options,
                                                void (^completion)(UNNotificationPresentationOptions)) {
  if (!SinchPushDeliverCurrentNotification(notification, ^{ completion(options); })) {
    completion(UNNotificationPresentationOptionNone);
  }
}

/**
 * S7: a minimal delegate installed at app launch, before the bridge creates the module. The system
 * hands a cold-start notification tap to whatever delegate exists shortly after launch, and the
 * module's own install (a `dispatch_async` in `init`) comes too late for it. Installed from a
 * `UIApplicationDidFinishLaunchingNotification` observer: it runs on the main thread right after the
 * host's `didFinishLaunching` returned, so a delegate the host set there is already in place and is
 * chained to. It only buffers the OTP tap id; when the module installs itself it takes
 * `previousDelegate` as its own previous one, so this delegate drops out of the chain.
 */
@interface SinchPushEarlyDelegate : NSObject <UNUserNotificationCenterDelegate>
@property(nonatomic, weak) id<UNUserNotificationCenterDelegate> previousDelegate;
@end

@implementation SinchPushEarlyDelegate

+ (void)load {
  [[NSNotificationCenter defaultCenter]
      addObserverForName:UIApplicationDidFinishLaunchingNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *note) {
    if ([NSBundle mainBundle].bundleIdentifier.length == 0) { return; }
    UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
    id<UNUserNotificationCenterDelegate> current = center.delegate;
    // The module already owns the delegate (it did everything this one does).
    if ([current isKindOfClass:[SinchPush class]]) { return; }
    static SinchPushEarlyDelegate *early;
    early = [SinchPushEarlyDelegate new];
    early.previousDelegate = current;
    center.delegate = early;
  }];
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  BOOL isRemote = [notification.request.trigger isKindOfClass:[UNPushNotificationTrigger class]];
  if ([SinchPushE2ee isRetiredDelivery:(notification.request.content.userInfo ?: @{}) isRemote:isRemote]) {
    completionHandler(UNNotificationPresentationOptionNone);
    return;
  }
  // S2: an OTP payload never reaches the previous delegate. M2: with no previous delegate the
  // system's own foreground behaviour (present nothing) stands until the module takes over.
  BOOL forwards = [SinchPushOtpPolicy
      launchDelegateForwards:(notification.request.content.userInfo ?: @{})
         hasPreviousDelegate:[self.previousDelegate respondsToSelector:_cmd]];
#else
  BOOL forwards = [self.previousDelegate respondsToSelector:_cmd];
#endif
  if (forwards && SinchPushDeliverCurrentNotification(notification, ^{
    [self.previousDelegate userNotificationCenter:center
                           willPresentNotification:notification
                             withCompletionHandler:^(UNNotificationPresentationOptions options) {
      SinchPushPresentCurrentNotification(notification, options, completionHandler);
    }];
  })) { return; }
  completionHandler(UNNotificationPresentationOptionNone);
}

- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  NSDictionary *userInfo = response.notification.request.content.userInfo ?: @{};
  BOOL isRemote = [response.notification.request.trigger isKindOfClass:[UNPushNotificationTrigger class]];
  if ([SinchPushE2ee isRetiredDelivery:userInfo isRemote:isRemote]) {
    completionHandler();
    return;
  }
  // Same rule as the module (S2/S3): an OTP push tap is a hint, never forwarded.
  if ([SinchPushOtpPolicy isOtpPayload:userInfo]) {
    if ([response.notification.request.trigger isKindOfClass:[UNPushNotificationTrigger class]] &&
        [response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier]) {
      SinchPushHandOffOtpTap(userInfo, isRemote);
    }
    completionHandler();
    return;
  }
  // H19 (R1): a cold-start tap on a sealed push of the mode without an extension arrives here, before JS and the module:
  // routed now (DELIVERED, open or fetch) and kept for JS's push listener. The host's own handling follows as before.
  // Not once the module owns the delegate: another library (e.g. RNFirebase) may have installed its own delegate after
  // ours, chained to the module's and forwarding to this one too, and the module routed this tap already (a second route
  // would fetch the hint again and hand JS a stale duplicate). Then this delegate only forwards.
  if (!gSinchPushModuleOwnsDelegate &&
      ![userInfo[kSocketNotificationSource] isEqualToString:kSocketNotificationSourceValue]) {
    SinchPushRouteSealedTap(
        response, userInfo,
        [response.notification.request.trigger isKindOfClass:[UNPushNotificationTrigger class]], nil);
  }
#endif
  if ([self.previousDelegate respondsToSelector:_cmd] &&
      SinchPushDeliverCurrentNotification(response.notification, ^{
    [self.previousDelegate userNotificationCenter:center
                    didReceiveNotificationResponse:response
                             withCompletionHandler:completionHandler];
  })) { return; }
  completionHandler();
}

@end

// New Architecture: the class conforms to `NativeSinchPushSpec` here, next to the
// `RCT_EXPORT_METHOD`s that implement it (see `getTurboModule:` at the end). A
// category in another file cannot see them and warns about every missing method.
@interface SinchPush () <UNUserNotificationCenterDelegate
#ifdef RCT_NEW_ARCH_ENABLED
                          , NativeSinchPushSpec
#endif
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
                          , SinchPushSocketFacadeDelegate
#endif
                          >
@end

@implementation SinchPush {
  BOOL _hasListeners;
  BOOL _invalidated;
  /** OTP screen security is on: the observers below are registered. Main thread only. */
  BOOL _otpScreenSecure;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  SinchPushOtpMedia *_otpMedia;
#endif
  /**
   * RN-019: the delegate this module replaced. `init` below takes over
   * `UNUserNotificationCenter.delegate` so foreground pushes are routed here,
   * and every method the previous delegate implemented is still called — an app
   * that had its own delegate keeps working.
   */
  __weak id<UNUserNotificationCenterDelegate> _previousNotificationDelegate;
}

RCT_EXPORT_MODULE()

- (instancetype)init {
  if ((self = [super init])) {
    _hasListeners = NO;
    _invalidated = NO;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
    _otpMedia = [[SinchPushOtpMedia alloc] init];
#endif
    NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
    [center addObserver:self
               selector:@selector(handleTokenNotification:)
                   name:kSinchPushTokenNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(handleMessageNotification:)
                   name:kSinchPushMessageNotification
                 object:nil];
    [center addObserver:self
               selector:@selector(handleReportQueuedNotification:)
                   name:kSinchPushReportQueuedNotification
                 object:nil];
    // Become the UNUserNotificationCenter delegate so foreground pushes are
    // routed through `willPresentNotification:withCompletionHandler:` below,
    // and so a socket notification's dismiss action reaches DISMISSED (RN-019).
    // setDelegate: must be called on the main thread.
    dispatch_async(dispatch_get_main_queue(), ^{
      UNUserNotificationCenter *notificationCenter =
          [UNUserNotificationCenter currentNotificationCenter];
      // Keep whatever was there before; see _previousNotificationDelegate.
      if (notificationCenter.delegate != self) {
        id<UNUserNotificationCenterDelegate> found = notificationCenter.delegate;
        // S7: the early delegate drops out of the chain; its previous delegate is ours.
        if ([found isKindOfClass:[SinchPushEarlyDelegate class]]) {
          found = ((SinchPushEarlyDelegate *)found).previousDelegate;
        }
        self->_previousNotificationDelegate = found;
        notificationCenter.delegate = self;
      }
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
      gSinchPushModuleOwnsDelegate = YES;
      [SinchPushSocket sharedInstance].delegate = self;
#endif
    });
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
    // E2EE: the socket client opens sealed messages through this; it must be attached before any client exists.
    [SinchPushE2ee install];
    // Reconnect to the report uploads' background sessions now, not only when iOS relaunches
    // the app for one (it does not for a force-quit app): their results are delivered to the
    // sessions once they exist in this process. Off the main queue - it reads the App Group.
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      [SinchPushReports resumeSessions];
      // The sealed pushes the extension could not open become type-700 reports of the outbox (K13).
      [SinchPushE2ee replayExtensionFailures];
    });
#endif
  }
  return self;
}

- (void)dealloc {
  [[NSNotificationCenter defaultCenter] removeObserver:self];
}

- (void)invalidate {
  _invalidated = YES;
  SinchPushRunOnMain(^{
    [self otpScreenSecurityOff];
    if (gWakeListener == self) {
      gWakeListener = nil;
    }
  });
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // The bridge is going away, so the socket must not be left polling into a
  // module that can no longer emit. `stop` is terminal until JS starts it again
  // (SB-53: no timer survives that could open a socket).
  [[SinchPushSocket sharedInstance] stop];
  // S7: the next JS buffers taps until it says its OTP listener is ready.
  [SinchPushLaunchOtpHint.shared jsGone];
  [SinchPushLaunchTaps.shared jsGone];
#endif
}

- (NSArray<NSString *> *)supportedEvents {
  return @[kEventTokenReceived, kEventPushReceived, kEventSocketMessage, kEventSocketState,
           kEventReportQueued, kEventBackgroundWake, kEventOtpHint, kEventOtpScreenCaptured];
}

- (void)startObserving {
  _hasListeners = YES;
  NSDictionary *token = gLatestToken;
  if (token) {
    [self sendEventWithName:kEventTokenReceived body:token];
  }
}

/**
 * `startObserving` fires for the first listener of *any* event, so it cannot say
 * that JS can already receive `SinchPushBackgroundWake`: an event emitted before
 * its own listener exists is dropped by JS. The wake listener is therefore
 * detected here, and the wakes that arrived before it (cold background launch)
 * are emitted now.
 */
- (void)addListener:(NSString *)eventName {
  [super addListener:eventName];
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if ([eventName isEqualToString:kEventPushReceived]) {
    // R1: JS's push listener exists now. The taps kept until here (a cold-start tap on a sealed push, or one while no
    // listener existed) are emitted, oldest first; from now on a tap is emitted at once.
    // The block is also the sink of every later hand-off without an emit of its own (a tapped hint's fetch that ends later),
    // so it holds the module weakly; `jsGone` drops it.
    __weak SinchPush *weakSelf = self;
    [SinchPushE2ee markLaunchTapsReady:^(NSDictionary *message) {
      [weakSelf sendEventWithName:kEventPushReceived body:message];
    }];
    return;
  }
#endif
  if (![eventName isEqualToString:kEventBackgroundWake]) {
    return;
  }
  SinchPushRunOnMain(^{
    gWakeListener = self;
    NSArray<NSString *> *pending = [gPendingWakeIds copy];
    [gPendingWakeIds removeAllObjects];
    for (NSString *wakeId in pending) {
      NSLog(@"[SinchPush] background wake %@: emitting to JS (was queued)", wakeId);
      [self sendEventWithName:kEventBackgroundWake body:@{@"wakeId" : wakeId}];
    }
  });
}

- (void)stopObserving {
  _hasListeners = NO;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [SinchPushLaunchTaps.shared jsGone];  // R1: with no listener a tap is kept again.
#endif
  SinchPushRunOnMain(^{
    if (gWakeListener == self) {
      gWakeListener = nil;
    }
  });
}

+ (BOOL)requiresMainQueueSetup {
  return NO;
}

#pragma mark - Promised methods

RCT_EXPORT_METHOD(getDeviceToken:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
  resolve(gLatestToken ?: @{});
}

RCT_EXPORT_METHOD(registerForToken:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
  [self requestNotificationAuthorizationAndRegister];
  resolve(nil);
}

/**
 * The per-install id.
 *
 * Map unavailable storage to E_INSTALLATION_ID_UNAVAILABLE, and a build without
 * the Swift socket target to E_UNAVAILABLE.
 */
RCT_EXPORT_METHOD(getInstallationId:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  NSString *installationId = [[SinchPushSocket sharedInstance] installationId];
  if (installationId == nil) {
    reject(@"E_INSTALLATION_ID_UNAVAILABLE",
           @"the installation id could not be read or persisted (the Keychain is locked or unavailable)",
           nil);
    return;
  }
  resolve(installationId);
#else
  RCTLogWarn(@"[SinchPush] getInstallationId is unavailable: the Swift socket "
             @"target is not in this build (run `pod install`).");
  reject(@"E_UNAVAILABLE", @"the installation id is not available in this build", nil);
#endif
}

/**
 * The device facts `Subscribe` and `Hello` both carry.
 *
 * Map unavailable storage to E_INSTALLATION_ID_UNAVAILABLE.
 */
RCT_EXPORT_METHOD(getDeviceInfo:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  NSDictionary *info = [[SinchPushSocket sharedInstance] deviceInfo];
  if (info == nil) {
    reject(@"E_INSTALLATION_ID_UNAVAILABLE",
           @"the installation id could not be read or persisted (the Keychain is locked or unavailable)",
           nil);
    return;
  }
  resolve(info);
#else
  RCTLogWarn(@"[SinchPush] getDeviceInfo is unavailable: the Swift socket "
             @"target is not in this build (run `pod install`).");
  reject(@"E_UNAVAILABLE", @"device info is not available in this build", nil);
#endif
}

/**
 * The relay off switch (SB-66).
 */
RCT_EXPORT_METHOD(setRelayEnabled:(BOOL)enabled
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [[SinchPushSocket sharedInstance] setRelayEnabled:enabled];
  resolve(nil);
#else
  RCTLogWarn(@"[SinchPush] setRelayEnabled is unavailable: the Swift socket "
             @"target is not in this build (run `pod install`).");
  reject(@"E_UNAVAILABLE", @"the relay switch is not available in this build", nil);
#endif
}

RCT_EXPORT_METHOD(isRelayEnabled:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  resolve(@([[SinchPushSocket sharedInstance] isRelayEnabled]));
#else
  RCTLogWarn(@"[SinchPush] isRelayEnabled is unavailable: the Swift socket "
             @"target is not in this build (run `pod install`).");
  reject(@"E_UNAVAILABLE", @"the relay switch is not available in this build", nil);
#endif
}

#pragma mark - Persistent push socket channel
//
// The socket is native on every platform now (RN-032 iOS, RN-034 Android), so
// these methods are real. They translate a promise block and an NSDictionary
// into calls on the Swift facade and nothing else: no frames, no timers, no
// reports live on this side.

RCT_EXPORT_METHOD(startPushSocket:(NSDictionary *)config
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  NSError *startError = nil;
  if (![[SinchPushSocket sharedInstance] startWithConfig:config error:&startError]) {
    // The relay is off in the SDK (SB-66): nothing was started. Same code JS
    // produces for an unavailable relay and Android rejects with.
    // Domain *and* code, not the code alone: the relay-off code is 1, which other
    // domains use too, and matching on it alone would report a relay switch that
    // is on.
    if ([startError.domain isEqualToString:SinchPushSocket.relayDisabledErrorDomain]
        && startError.code == SinchPushSocket.relayDisabledErrorCode) {
      reject(@"E_RELAY_DISABLED", startError.localizedDescription, startError);
    } else {
      reject(@"E_START_PUSH_SOCKET", startError.localizedDescription, startError);
    }
    return;
  }
  resolve(nil);
#else
  RCTLogWarn(@"[SinchPush] startPushSocket is unavailable: the Swift socket "
             @"target is not in this build (run `pod install`).");
  reject(@"E_UNAVAILABLE", @"the native push socket is not available in this build", nil);
#endif
}

RCT_EXPORT_METHOD(stopPushSocket:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [[SinchPushSocket sharedInstance] stop];
#endif
  resolve(nil);
}

RCT_EXPORT_METHOD(getPushSocketState:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // The real state, never a hard-coded `idle`: JS polls this to recover what it
  // missed while detached.
  resolve([[SinchPushSocket sharedInstance] stateDictionary]);
#else
  resolve(@{@"status": @"idle", @"transport": @"native"});
#endif
}

RCT_EXPORT_METHOD(getPendingPushMessages:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [SinchPushE2ee withPendingMessages:^(NSArray *messages) { resolve(messages); }];
#else
  resolve(@[]);
#endif
}

RCT_EXPORT_METHOD(clearPendingPushMessages:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [[SinchPushSocket sharedInstance] clearPendingMessages];
#endif
  resolve(nil);
}

RCT_EXPORT_METHOD(reportPushMessageStatus:(NSString *)messageId
                  status:(NSString *)status
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // Queued, not sent: a dismissal can happen while the socket is suspended and
  // the report still has to reach the relay (SB-35).
  [[SinchPushSocket sharedInstance] reportWithMessageId:messageId status:status];
  resolve(nil);
#else
  reject(@"E_UNAVAILABLE", @"the native push socket is not available in this build", nil);
#endif
}

RCT_EXPORT_METHOD(setSocketHandlerRegistered:(BOOL)registered
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [[SinchPushSocket sharedInstance] setHandlerRegistered:registered];
#endif
  resolve(nil);
}

/**
 * The queued provider-push reports, oldest first. Reports the Notification
 * Service Extension or a background upload already sent (or is sending) are
 * left out - and dropped from the queue once sent - so JS does not report them
 * again; reports the extension could not send are added.
 */
RCT_EXPORT_METHOD(getReportOutbox:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [SinchPushE2ee replayExtensionFailures];
  NSArray<NSDictionary *> *entries = (NSArray<NSDictionary *> *)[[SinchPushSocket sharedInstance] reportOutboxEntries];
  NSArray<NSDictionary *> *sent = [SinchPushReports sentReportsFrom:entries];
  if (sent.count > 0) {
    [[SinchPushSocket sharedInstance] removeReportOutboxEntries:sent];
  }
  resolve([SinchPushReports pendingReportsFrom:entries]);
#else
  resolve(@[]);
#endif
}

/** Drops the provider-push reports JS flushed. */
RCT_EXPORT_METHOD(removeReportOutboxEntries:(NSArray *)entries
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [[SinchPushSocket sharedInstance] removeReportOutboxEntries:(NSArray<NSDictionary *> *)entries];
  // Reported by JS: neither the extension nor a background upload sends them again.
  [SinchPushReports markReported:(NSArray<NSDictionary *> *)entries];
#endif
  resolve(nil);
}

/** Drops every queued provider-push report. */
RCT_EXPORT_METHOD(clearReportOutbox:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [[SinchPushSocket sharedInstance] clearReportOutbox];
  [SinchPushReports clearRetries];
#endif
  resolve(nil);
}

#pragma mark - E2EE (docs/e2ee-native-contract.md section 5; none of these returns a private key)

/** iOS: the host's Notification Service Extension can open a sealed push (`ios.e2eeExtension`). Persisted. */
RCT_EXPORT_METHOD(configureE2ee:(BOOL)extensionConfigured
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if (![SinchPushE2ee applyExtensionConfiguration:extensionConfigured]) {
    reject(@"E_E2EE_CONFIGURE", @"Could not update the extension's shared authorization", nil);
    return;
  }
#endif
  resolve(nil);
}

/**
 * iOS: the host opts in to E2EE without a Notification Service Extension (`ios.e2eeWithoutExtension`, H19). Persisted, then
 * the mode is applied: the key moves with a mode switch, and the notification centre is swept (not in a background launch).
 * The extension mode (`configureE2ee`) wins when both are set.
 */
RCT_EXPORT_METHOD(configureE2eeWithoutExtension:(BOOL)enabled
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if (![SinchPushE2ee applyWithoutExtensionConfiguration:enabled]) {
    reject(@"E_E2EE_CONFIGURE", @"Could not change app-only E2EE authorization", nil);
    return;
  }
#endif
  resolve(nil);
}

/** Binds the JWT `appId` (byte-exact) and the user; another user wipes every key. */
RCT_EXPORT_METHOD(bindE2eeIdentity:(NSString *)appId
                  userId:(NSString *)userId
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if (![SinchPushE2ee bindIdentityWithAppId:appId userId:userId]) {
    reject(@"E_E2EE_BIND", @"Could not bind the E2EE identity", nil);
    return;
  }
#endif
  resolve(nil);
}

/** `{publicKey (base64), keyId, createdAtSeconds}`, `{withdraw: true}` or null. */
RCT_EXPORT_METHOD(getE2eeKey:(NSString *)appId
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  resolve([SinchPushE2ee keyWithAppId:appId]);
#else
  resolve(nil);
#endif
}

/** After the Subscribe that carried `keyId` succeeded: pending becomes current. */
RCT_EXPORT_METHOD(confirmE2eeKey:(NSString *)keyId
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [SinchPushE2ee confirmKey:keyId];
#endif
  resolve(nil);
}

/** After the withdraw Subscribe succeeded: wipes the keys, the seen set and the ledger. */
RCT_EXPORT_METHOD(confirmE2eeWithdraw:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if (![SinchPushE2ee retireKeysWithdrawing:YES]) {
    reject(@"E_E2EE_WITHDRAW", @"Could not delete the retired E2EE keys", nil);
    return;
  }
#endif
  resolve(nil);
}

/** Logout: wipes everything E2EE holds. Never arms or sends a withdraw. */
RCT_EXPORT_METHOD(clearE2eeKeys:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if (![SinchPushE2ee retireKeysWithdrawing:NO]) {
    reject(@"E_E2EE_CLEAR", @"Could not delete the retired E2EE keys", nil);
    return;
  }
#endif
  resolve(nil);
}

/** Once: native met an envelope it holds no key for (at most one flag an hour). */
RCT_EXPORT_METHOD(consumeE2eeResubscribe:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  resolve(@([SinchPushE2ee consumeResubscribe]));
#else
  resolve(@NO);
#endif
}

/**
 * iOS only. The App Group the Notification Service Extension shares with the app
 * (`ios.appGroup` of `initialize`), or null for none. Persisted natively so a
 * background relaunch knows it before JS runs.
 */
RCT_EXPORT_METHOD(configureSharedReports:(NSString *_Nullable)appGroup
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // Also reconnects to the background sessions (see +resumeSessions).
  if (![SinchPushReports applyGroupConfiguration:appGroup]) {
    reject(@"E_E2EE_CONFIGURE", @"Could not retire the previous App Group's E2EE authorization", nil);
    return;
  }
#endif
  resolve(nil);
}

/**
 * Mirrors the minimal record the extension and background uploads report with
 * - { accessToken, reportBaseURL, userId, appId } - or clears it (null). Never
 * the HMAC secret. Goes to the App Group container when one is configured (iOS
 * only, see `configureSharedReports`), else to app-private storage.
 */
RCT_EXPORT_METHOD(setSharedReportSession:(NSDictionary *_Nullable)record
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [SinchPushReports setSession:record];
#endif
  resolve(nil);
}

/**
 * JS's answer to a `SinchPushBackgroundWake` event: calls the stored
 * `fetchCompletionHandler` with `.newData` if the delivery report was sent,
 * `.noData` if not. An unknown or already-answered `wakeId` (late answer after
 * the 25 s timeout) is ignored.
 */
RCT_EXPORT_METHOD(completeBackgroundWake:(NSString *)wakeId
                  sent:(BOOL)sent
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
  SinchPushRunOnMain(^{
    SinchPushFinishWake(wakeId, sent ? UIBackgroundFetchResultNewData : UIBackgroundFetchResultNoData);
    resolve(nil);
  });
}

RCT_EXPORT_METHOD(displayNotification:(NSString *)title
                  body:(NSString *)body
                  data:(NSDictionary *)data
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
  UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
  [center getNotificationSettingsWithCompletionHandler:^(UNNotificationSettings *settings) {
    void (^postBlock)(void) = ^{
      UNMutableNotificationContent *content = [[UNMutableNotificationContent alloc] init];
      if (title.length > 0) {
        content.title = title;
      }
      if (body.length > 0) {
        content.body = body;
      }
      content.sound = [UNNotificationSound defaultSound];
      if (data) {
        content.userInfo = data;
      }

      NSString *identifier = [[NSUUID UUID] UUIDString];
      UNNotificationRequest *request = [UNNotificationRequest
          requestWithIdentifier:identifier
                        content:content
                        trigger:nil];
      [center addNotificationRequest:request
               withCompletionHandler:^(NSError *_Nullable error) {
        if (error) {
          reject(@"E_NOTIFICATION", error.localizedDescription, error);
        } else {
          resolve(nil);
        }
      }];
    };

    if (settings.authorizationStatus == UNAuthorizationStatusNotDetermined) {
      UNAuthorizationOptions options = UNAuthorizationOptionAlert |
                                       UNAuthorizationOptionBadge |
                                       UNAuthorizationOptionSound;
      [center requestAuthorizationWithOptions:options
                          completionHandler:^(BOOL granted, NSError *_Nullable error) {
        if (error) {
          reject(@"E_NOTIFICATION_AUTH", error.localizedDescription, error);
          return;
        }
        postBlock();
      }];
    } else {
      postBlock();
    }
  }];
}

#pragma mark - OTP

/**
 * The request was answered (or expired): the delivered and the pending notifications whose payload
 * `sinch.push.message_id` is the id are removed (D18). An unknown id resolves.
 */
RCT_EXPORT_METHOD(dismissOtpNotification:(NSString *)requestId
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
  [center getDeliveredNotificationsWithCompletionHandler:^(NSArray<UNNotification *> *delivered) {
    NSMutableArray<NSDictionary *> *items = [NSMutableArray array];
    for (UNNotification *notification in delivered) {
      [items addObject:@{@"identifier" : notification.request.identifier,
                         @"userInfo" : notification.request.content.userInfo ?: @{}}];
    }
    NSArray<NSString *> *ids =
        [SinchPushOtpPolicy identifiersToRemoveWithMessageId:requestId notifications:items];
    if (ids.count > 0) {
      [center removeDeliveredNotificationsWithIdentifiers:ids];
    }
    [center getPendingNotificationRequestsWithCompletionHandler:^(NSArray<UNNotificationRequest *> *pending) {
      NSMutableArray<NSDictionary *> *pendingItems = [NSMutableArray array];
      for (UNNotificationRequest *request in pending) {
        [pendingItems addObject:@{@"identifier" : request.identifier,
                                  @"userInfo" : request.content.userInfo ?: @{}}];
      }
      NSArray<NSString *> *pendingIds =
          [SinchPushOtpPolicy identifiersToRemoveWithMessageId:requestId notifications:pendingItems];
      if (pendingIds.count > 0) {
        [center removePendingNotificationRequestsWithIdentifiers:pendingIds];
      }
      resolve(nil);
    }];
  }];
#else
  resolve(nil);
#endif
}

/**
 * S7: JS's OTP hint listener is ready (the explicit signal). Returns the OTP message id of a tap
 * that came before it, once; else null. Completed on the main queue, after `init`'s main-queue block
 * has made this module the socket facade's delegate, so a tap is never emitted before that.
 */
RCT_EXPORT_METHOD(consumeLaunchOtpHint:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [SinchPushE2ee consumeLaunchOtpHint:^(NSString *pending) {
    resolve(pending ?: [NSNull null]);
  }];
#else
  resolve([NSNull null]);
#endif
}

/** The template blob JS keeps, or null. Opaque to native. */
RCT_EXPORT_METHOD(getOtpTemplateCache:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  resolve([[SinchPushSocket sharedInstance] otpTemplateCache] ?: [NSNull null]);
#else
  resolve([NSNull null]);
#endif
}

/** Stores the template blob; null clears it. */
RCT_EXPORT_METHOD(setOtpTemplateCache:(NSString *_Nullable)json
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [[SinchPushSocket sharedInstance] setOtpTemplateCache:([json isKindOfClass:[NSString class]] ? json : nil)];
#endif
  resolve(nil);
}

RCT_EXPORT_METHOD(loadOtpMedia:(NSString *)url
                  requestId:(NSString *)requestId
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject)
{
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [_otpMedia load:url requestId:requestId completion:^(NSString *dataURI) {
    resolve(dataURI ?: (id)kCFNull);
  }];
#else
  resolve((id)kCFNull);
#endif
}

RCT_EXPORT_METHOD(cancelOtpMedia:(NSString *)requestId)
{
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [_otpMedia cancel:requestId];
#endif
}

/**
 * OTP screen security (CONTRACT D31). iOS has no hard block: while the screen is secured, an opaque
 * view covers every window when the app resigns active (app-switcher snapshot), and a change of
 * `UIScreen.isCaptured` (recording, mirroring) is sent to JS, which hides the digits. Resolves with
 * the current `isCaptured`. `viewTag` is only used on Android.
 */
RCT_EXPORT_METHOD(setOtpScreenSecure:(BOOL)secure
                  viewTag:(double)viewTag
                  resolve:(RCTPromiseResolveBlock)resolve
                  reject:(RCTPromiseRejectBlock)reject) {
  SinchPushRunOnMain(^{
    if (secure) {
      [self otpScreenSecurityOn];
    } else {
      [self otpScreenSecurityOff];
    }
    resolve(@(secure && [UIScreen mainScreen].isCaptured));
  });
}

/** Main thread. Idempotent. */
- (void)otpScreenSecurityOn {
  if (_otpScreenSecure) return;
  _otpScreenSecure = YES;
  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  [center addObserver:self selector:@selector(otpAppWillResignActive:)
                 name:UIApplicationWillResignActiveNotification object:nil];
  [center addObserver:self selector:@selector(otpAppDidBecomeActive:)
                 name:UIApplicationDidBecomeActiveNotification object:nil];
  [center addObserver:self selector:@selector(otpScreenCapturedDidChange:)
                 name:UIScreenCapturedDidChangeNotification object:nil];
}

/** Main thread. Idempotent. */
- (void)otpScreenSecurityOff {
  if (!_otpScreenSecure) return;
  _otpScreenSecure = NO;
  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  [center removeObserver:self name:UIApplicationWillResignActiveNotification object:nil];
  [center removeObserver:self name:UIApplicationDidBecomeActiveNotification object:nil];
  [center removeObserver:self name:UIScreenCapturedDidChangeNotification object:nil];
  [self otpRemoveCovers];
}

- (NSArray<UIWindow *> *)otpAllWindows {
  NSMutableArray<UIWindow *> *windows = [NSMutableArray array];
  for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
    if ([scene isKindOfClass:[UIWindowScene class]]) {
      [windows addObjectsFromArray:((UIWindowScene *)scene).windows];
    }
  }
  return windows;
}

- (void)otpAppWillResignActive:(NSNotification *)note {
  if (!_otpScreenSecure) return;
  for (UIWindow *window in [self otpAllWindows]) {
    if ([window viewWithTag:kOtpCoverTag]) continue;
    UIView *cover = [[UIView alloc] initWithFrame:window.bounds];
    cover.tag = kOtpCoverTag;
    cover.backgroundColor = [UIColor systemBackgroundColor];
    cover.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [window addSubview:cover];
  }
}

- (void)otpAppDidBecomeActive:(NSNotification *)note {
  [self otpRemoveCovers];
}

- (void)otpRemoveCovers {
  for (UIWindow *window in [self otpAllWindows]) {
    [[window viewWithTag:kOtpCoverTag] removeFromSuperview];
  }
}

- (void)otpScreenCapturedDidChange:(NSNotification *)note {
  if (!_hasListeners || !_otpScreenSecure) return;
  [self sendEventWithName:kEventOtpScreenCaptured
                     body:@{@"captured" : @([UIScreen mainScreen].isCaptured)}];
}

#pragma mark - APNs registration

- (void)requestNotificationAuthorizationAndRegister {
  UNUserNotificationCenter *center = [UNUserNotificationCenter currentNotificationCenter];
  UNAuthorizationOptions options = UNAuthorizationOptionAlert |
                                   UNAuthorizationOptionBadge |
                                   UNAuthorizationOptionSound;
  [center requestAuthorizationWithOptions:options
                        completionHandler:^(BOOL granted, NSError *_Nullable error) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [[UIApplication sharedApplication] registerForRemoteNotifications];
    });
  }];
}

#pragma mark - Notification handlers

- (void)handleTokenNotification:(NSNotification *)notification {
  if (!_hasListeners) return;
  NSDictionary *userInfo = notification.userInfo;
  if (!userInfo) return;
  [self sendEventWithName:kEventTokenReceived body:userInfo];
}

- (void)handleMessageNotification:(NSNotification *)notification {
  if (!_hasListeners) return;
  NSDictionary *userInfo = notification.userInfo;
  if (!userInfo) return;
  [self sendEventWithName:kEventPushReceived body:userInfo];
}

/** The payload is empty: JS reads the report back with `getReportOutbox()`. */
- (void)handleReportQueuedNotification:(NSNotification *)notification {
  if (!_hasListeners) return;
  [self sendEventWithName:kEventReportQueued body:@{}];
}

#pragma mark - SinchPushSocketFacadeDelegate

#ifdef SINCH_PUSH_SWIFT_AVAILABLE

/**
 * The socket's own events. JS also polls the native store (RN-020), so these are
 * the low-latency path, not the only one — a message that arrives while JS is
 * detached is still recovered by `getPendingPushMessages`.
 */
- (void)socketFacadeDidEmitMessage:(NSDictionary<NSString *, id> *)message {
  if (!_hasListeners) return;
  [self sendEventWithName:kEventSocketMessage body:message];
}

- (void)socketFacadeDidEmitState:(NSDictionary<NSString *, id> *)state {
  if (!_hasListeners) return;
  [self sendEventWithName:kEventSocketState body:state];
}

/** An OTP hint (relay socket, push, tap). Not buffered: JS also fetches pending requests on start. */
- (void)socketFacadeDidEmitOtpHint:(NSString *)messageId {
  if (!_hasListeners) return;
  [self sendEventWithName:kEventOtpHint body:@{@"messageId" : messageId}];
}

/**
 * SB-48 / OPEN-6: the relay closed with UNAUTHORIZED and the client has stopped.
 * Only a credential refresh revives it, and that is the identity layer's job,
 * not the socket's — so the host is asked for one and hands back the new token.
 */
- (void)socketFacadeRequiresTokenRefresh {
  RCTLogInfo(@"[SinchPush] socket reported auth_required; a credential refresh "
            @"is required before the socket can reconnect.");
}

#endif

#pragma mark - UNUserNotificationCenterDelegate

// Called when a push arrives while the app is in the foreground. Returning
// presentation options causes the system to display the banner / list entry
// even though the app is active.
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
       willPresentNotification:(UNNotification *)notification
         withCompletionHandler:(void (^)(UNNotificationPresentationOptions))completionHandler {
  // S3: a local notification never creates an OTP request; the trigger is checked before any payload
  // field is read.
  BOOL isPushTrigger = [notification.request.trigger isKindOfClass:[UNPushNotificationTrigger class]];
  NSDictionary *userInfo = notification.request.content.userInfo;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if ([SinchPushE2ee isRetiredDelivery:(userInfo ?: @{}) isRemote:isPushTrigger]) {
    completionHandler(UNNotificationPresentationOptionNone);
    return;
  }
  // F3: the silent replacement of an APNs notification (the decrypted content of a hint) is a local request this SDK
  // posted itself, and the system asks about it in the foreground like about any other. It only updates the entry in
  // the notification centre: the list, no banner, no sound, no JS event, no previous delegate.
  if ([[SinchPushSocket sharedInstance] isE2eeReplacementWithUserInfo:(userInfo ?: @{}) isRemote:isPushTrigger]) {
    if (@available(iOS 14.0, *)) {
      SinchPushPresentCurrentNotification(notification, UNNotificationPresentationOptionList, completionHandler);
    } else {
      completionHandler(UNNotificationPresentationOptionNone);
    }
    return;
  }
  // S2: an OTP payload (valid or rejected) goes only to the OTP intake. It never reaches the generic
  // JS event or the previous delegate (a UNNotification cannot be redacted), and it presents nothing.
  BOOL isOtp = [SinchPushOtpPolicy isOtpPayload:(userInfo ?: @{})];
#else
  BOOL isOtp = NO;
#endif
  BOOL isSocketNotification =
      !isOtp && [userInfo[kSocketNotificationSource] isEqualToString:kSocketNotificationSourceValue];

#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if (isOtp) {
    if (isPushTrigger) {
      [SinchPushE2ee withCurrentDelivery:(userInfo ?: @{}) isRemote:YES perform:^{
        [[SinchPushSocket sharedInstance] emitOtpHintWithUserInfo:(userInfo ?: @{})];
      }];
    }
    // S6: only a message with the full P1 envelope is treated as OTP (banner suppressed, deduped,
    // reported). An unverified kind=otp message is a hint at most: no dedupe, no report, and the
    // banner is not suppressed. It still reaches neither the generic JS event nor the previous delegate.
    if (![SinchPushOtpPolicy isVerifiedOtp:(userInfo ?: @{})]) {
      completionHandler(SinchPushDefaultPresentationOptions());
      return;
    }
    if (isPushTrigger) {
      // Delivery reporting is unchanged: marks the id in the seen set and queues the DELIVERED report.
      [[SinchPushSocket sharedInstance] shouldPresentPushWithUserInfo:(userInfo ?: @{})
                                                    requestIdentifier:notification.request.identifier];
    }
    completionHandler(UNNotificationPresentationOptionNone);
    return;
  }
  // RN-045 / SB-64: the shared seen set. A copy of a message another channel
  // (socket, FCM-equivalent) already delivered presents nothing and emits no JS
  // event; an unseen Sinch push is marked and handled as before. Socket-originated
  // local notifications always pass (the socket marks the id before it posts, so
  // the registry would call its own banner a duplicate), and a push without a
  // message id is never deduped. Decided in Swift (PushPresentation.swift).
  if (!isSocketNotification &&
      ![[SinchPushSocket sharedInstance] shouldPresentPushWithUserInfo:(userInfo ?: @{})
                                                     requestIdentifier:notification.request.identifier]) {
    // The host's own delegate is still told (SB-64): it may do work of its own for the
    // notification (analytics, badge). Whatever it answers, this copy presents nothing, and the
    // system's handler is called exactly once.
    SEL willPresentSelector = @selector(userNotificationCenter:willPresentNotification:withCompletionHandler:);
    if ([_previousNotificationDelegate respondsToSelector:willPresentSelector] &&
        SinchPushDeliverCurrentNotification(notification, ^{
      __block BOOL completed = NO;
      NSObject *completionGuard = [NSObject new];
      [_previousNotificationDelegate userNotificationCenter:center
                                   willPresentNotification:notification
                                     withCompletionHandler:^(UNNotificationPresentationOptions) {
        @synchronized (completionGuard) {
          if (completed) { return; }
          completed = YES;
        }
        completionHandler(UNNotificationPresentationOptionNone);
      }];
    })) { return; }
    completionHandler(UNNotificationPresentationOptionNone);
    return;
  }
#endif

  // E2EE (R3-4 order): the DELIVERED was queued above on the visible map; only now is a sealed push opened.
  // A push without `enc` / `fetch` only loses a wire `kid` / `dec`. `enc`, `fetch` and `kid` never reach JS.
  BOOL e2eeAlreadyEmitted = NO;
  NSDictionary *emitted = userInfo;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  NSString *generation = nil;
  if (userInfo && !isSocketNotification) {
    NSDictionary *resolved = [SinchPushE2ee resolve:userInfo fromWillPresent:YES isRemote:isPushTrigger];
    emitted = resolved[@"userInfo"];
    generation = resolved[@"generation"];
    if ([resolved[@"sealed"] boolValue]) {
      // K1: `duplicate` (the `enc` set, which the extension fills) says only that the banner exists already,
      // and the system presents the extension's rewritten one. The JS event is decided by `emit`: once per
      // message id across the extension's push, `willPresent` and `didReceiveRemoteNotification`.
      e2eeAlreadyEmitted = ![resolved[@"emit"] boolValue];
      // The OTP branch on the opened map, reusing the decision above (it never decides again).
      if ([SinchPushOtpPolicy isOtpPayload:emitted]) {
        if (![SinchPushE2ee withDeliveryGeneration:generation perform:^{
          if (isPushTrigger) {
            [[SinchPushSocket sharedInstance] emitOtpHintWithUserInfo:emitted];
          }
          completionHandler([SinchPushOtpPolicy isVerifiedOtp:emitted]
                                ? UNNotificationPresentationOptionNone
                                : SinchPushDefaultPresentationOptions());
        }]) {
          completionHandler(UNNotificationPresentationOptionNone);
        }
        return;
      }
    }
  }
#endif
  // K1: a message whose JS event another entry point sent already is not a second JS event; the banner
  // still shows.
  if (emitted && !isSocketNotification && !e2eeAlreadyEmitted) {
    NSDictionary *message = [self messageDictFromUserInfo:emitted source:@"apns"];
    if (_hasListeners) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
      [SinchPushE2ee withDeliveryGeneration:generation perform:^{
        [self sendEventWithName:kEventPushReceived body:message];
      }];
#else
      [self sendEventWithName:kEventPushReceived body:message];
#endif
    }
  }

  // RN-031: a socket message still shows its banner in the foreground.
  UNNotificationPresentationOptions options = SinchPushDefaultPresentationOptions();

  // Chain rather than replace: a host delegate that wanted this notification
  // handled its own way still gets to decide.
  if ([_previousNotificationDelegate respondsToSelector:@selector(userNotificationCenter:willPresentNotification:withCompletionHandler:)] &&
      SinchPushDeliverCurrentNotification(notification, ^{
    [_previousNotificationDelegate userNotificationCenter:center
                                  willPresentNotification:notification
                                    withCompletionHandler:^(UNNotificationPresentationOptions hostOptions) {
      SinchPushPresentCurrentNotification(notification, hostOptions, completionHandler);
    }];
  })) { return; }
  SinchPushPresentCurrentNotification(notification, options, completionHandler);
}

// RN-019: the dismiss branch of `sinchpush.socket` is the iOS route to
// DISMISSED, and it is the reason the category is registered with
// `UNNotificationCategoryOptionCustomDismissAction`. Reported natively rather
// than through a JS event so the report is queued in the outbox when the socket
// is suspended — which is the normal state on iOS at that moment.
- (void)userNotificationCenter:(UNUserNotificationCenter *)center
    didReceiveNotificationResponse:(UNNotificationResponse *)response
             withCompletionHandler:(void (^)(void))completionHandler {
  // S3: only a real push can create an OTP request; checked before any payload field is read.
  BOOL isPushTrigger =
      [response.notification.request.trigger isKindOfClass:[UNPushNotificationTrigger class]];
  NSDictionary *userInfo = response.notification.request.content.userInfo;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  if ([SinchPushE2ee isRetiredDelivery:(userInfo ?: @{}) isRemote:isPushTrigger]) {
    completionHandler();
    return;
  }
  // S2: an OTP notification is not forwarded to the previous delegate (it cannot be redacted) and
  // is neither a socket default-action event: the SDK completes the response itself. A tap is a hint.
  BOOL isOtp = [SinchPushOtpPolicy isOtpPayload:(userInfo ?: @{})];
  if (isOtp) {
    if (isPushTrigger &&
        [response.actionIdentifier isEqualToString:UNNotificationDefaultActionIdentifier]) {
      // S7: emitted to JS's ready OTP listener, else kept for consumeLaunchOtpHint.
      SinchPushHandOffOtpTap(userInfo ?: @{}, isPushTrigger);
    }
    completionHandler();
    return;
  }
#endif
  BOOL isSocketNotification =
      [userInfo[kSocketNotificationSource] isEqualToString:kSocketNotificationSourceValue];

#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // H19, E2EE without an extension: a tap on a sealed fallback, or on the replacement the foreground sweep made, always
  // routes its content to JS: nothing else would (the app was not woken for an alert push, and the sweep routes nothing).
  // Another mode, a plain push and any other action are the host's own, as before.
  // The message goes to JS at once when its push listener is ready, else it is kept for the listener (R1, `SinchPushLaunchTaps`).
  if (!isSocketNotification) {
    SinchPushRouteSealedTap(response, userInfo, isPushTrigger, ^(NSDictionary *message) {
      [self sendEventWithName:kEventPushReceived body:message];
    });
  }
#endif

  if (isSocketNotification && response.actionIdentifier == UNNotificationDismissActionIdentifier) {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
    NSString *messageId = userInfo[kSocketNotificationMessageId];
    if (messageId.length > 0) {
      [[SinchPushSocket sharedInstance] notificationDidDismissWithMessageId:messageId];
    }
#endif
  } else if (isSocketNotification && response.actionIdentifier == UNNotificationDefaultActionIdentifier) {
    // The default action is the host's business; routed through the event the
    // host already has a handler for rather than a new one.
    if (_hasListeners) {
      NSMutableDictionary *data = [userInfo mutableCopy] ?: [NSMutableDictionary dictionary];
      [data removeObjectForKey:@"sinch.push.env.delivery_generation"];
      [data removeObjectForKey:@"sinch.push.otp.code"];
      void (^emit)(void) = ^{
        [self sendEventWithName:kEventPushReceived
                           body:@{@"source" : kSocketNotificationSourceValue, @"data" : data}];
      };
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
      [SinchPushE2ee withCurrentDelivery:(userInfo ?: @{}) isRemote:isPushTrigger perform:emit];
#else
      emit();
#endif
    }
  }

  if ([_previousNotificationDelegate respondsToSelector:@selector(userNotificationCenter:didReceiveNotificationResponse:withCompletionHandler:)] &&
      SinchPushDeliverCurrentNotification(response.notification, ^{
    [_previousNotificationDelegate userNotificationCenter:center
                               didReceiveNotificationResponse:response
                                        withCompletionHandler:completionHandler];
  })) { return; }
  completionHandler();
}

#pragma mark - App delegate forwarding

+ (void)didRegisterForRemoteNotificationsWithDeviceToken:(NSData *)deviceToken {
  NSMutableString *hex = [NSMutableString stringWithCapacity:deviceToken.length * 2];
  const unsigned char *bytes = (const unsigned char *)deviceToken.bytes;
  for (NSUInteger i = 0; i < deviceToken.length; i++) {
    [hex appendFormat:@"%02x", bytes[i]];
  }
  NSDictionary *token = @{@"token": hex, @"type": @"apns"};
  gLatestToken = token;
  [[NSNotificationCenter defaultCenter] postNotificationName:kSinchPushTokenNotification
                                                      object:nil
                                                    userInfo:token];
}

+ (void)didFailToRegisterForRemoteNotificationsWithError:(NSError *)error {
  RCTLogError(@"[SinchPush] APNs registration failed: %@", error.localizedDescription);
}

+ (void)didReceiveRemoteNotification:(NSDictionary *)userInfo {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // An OTP push that wakes the app (silent or content-available) is a hint for the live module (the
  // facade's delegate). S2: such a payload goes only there: no generic JS or NSNotification event.
  // A copy of the id is for JS to dedupe.
  if ([SinchPushE2ee isRetiredDelivery:(userInfo ?: @{}) isRemote:YES]) { return; }
  BOOL isOtp = [SinchPushOtpPolicy isOtpPayload:(userInfo ?: @{})];
  if (isOtp) {
    [SinchPushE2ee withCurrentDelivery:(userInfo ?: @{}) isRemote:YES perform:^{
      [[SinchPushSocket sharedInstance] emitOtpHintWithUserInfo:(userInfo ?: @{})];
    }];
    // S6: an unverified kind=otp message is a hint only: no dedupe mark, no delivery report.
    if (![SinchPushOtpPolicy isVerifiedOtp:(userInfo ?: @{})]) { return; }
  }
  // RN-045 / SB-64: mark the push's message id in the shared seen set so the
  // socket's copy is a duplicate, and drop the JS event for a copy of a message
  // another channel already delivered. An active app with an alert push is left
  // to `willPresentNotification:` (marking it here would make that path swallow
  // the only copy); see PushPresentationDecider.
  BOOL appIsActive = [UIApplication sharedApplication].applicationState == UIApplicationStateActive;
  if (![[SinchPushSocket sharedInstance] shouldHandleRemotePushWithUserInfo:(userInfo ?: @{})
                                                                appIsActive:appIsActive]) {
    return;
  }
  if (isOtp) { return; }
  // E2EE (R3-4 order): the DELIVERED is queued above on the visible map; now the sealed push is opened.
  NSDictionary *resolved = [SinchPushE2ee resolve:(userInfo ?: @{}) fromWillPresent:NO];
  NSString *generation = resolved[@"generation"];
  if ([resolved[@"sealed"] boolValue]) {
    userInfo = resolved[@"userInfo"];
    if ([SinchPushOtpPolicy isOtpPayload:userInfo]) {
      [SinchPushE2ee withDeliveryGeneration:generation perform:^{
        [[SinchPushSocket sharedInstance] emitOtpHintWithUserInfo:userInfo];
      }];
      return;
    }
    // K1: an `enc` the extension opened (so `duplicate`) still reaches JS here: the background push the
    // extension rewrote arrives with the original payload. Only a message whose event `willPresent` (or an
    // earlier call) sent already stops: JS events are once per message id; `duplicate` is for banners.
    if (![resolved[@"emit"] boolValue]) { return; }
  } else {
    userInfo = resolved[@"userInfo"];
  }
#endif
  NSDictionary *message = [self messageDictFromUserInfo:userInfo source:@"apns"];
  void (^emit)(void) = ^{
    [[NSNotificationCenter defaultCenter] postNotificationName:kSinchPushMessageNotification object:nil userInfo:message];
  };
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  [SinchPushE2ee withDeliveryGeneration:generation perform:emit];
#else
  emit();
#endif
}

/**
 * `application:didReceiveRemoteNotification:fetchCompletionHandler:`.
 *
 * Does everything `+didReceiveRemoteNotification:` does. When that queued a
 * provider-push DELIVERED report (a push carrying `sinch.push.message_id` and
 * `sinch.push.subscriber_id` that no other channel delivered first), the
 * completion handler is kept and JS is woken with `SinchPushBackgroundWake
 * { wakeId }`: JS reads `getReportOutbox()`, sends the report and answers
 * `completeBackgroundWake(wakeId, sent)`. If JS does not answer within 25 s the
 * handler is called with `.noData`. Any other push completes immediately.
 *
 * A cold background launch (the push relaunched a terminated app) runs
 * `didFinishLaunching` first, so RCTAppDelegate creates the bridge and loads the
 * JS bundle as in a normal launch; the wake event is queued until JS adds its
 * wake listener, so a listener registered at module load (not in a component)
 * still receives it. JS must be loaded (the SDK subscribes at module load) within
 * 6 s of the push; otherwise the handler completes `.noData` without waking JS.
 *
 * Requirements: the push must carry `content-available: 1` (and the app the
 * `remote-notification` background mode), otherwise iOS does not call this method
 * in the background. iOS never delivers background pushes to an app the user
 * force-quit, so no wake (and no delivery report from this path) happens until the
 * user opens the app again.
 */
+ (void)didReceiveRemoteNotification:(NSDictionary *)userInfo
              fetchCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler {
  __block BOOL reportQueued = NO;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // The decider posts this synchronously, on this thread, only when it enqueued a report.
  id observer = [[NSNotificationCenter defaultCenter]
      addObserverForName:kSinchPushReportQueuedNotification
                  object:nil
                   queue:nil
              usingBlock:^(NSNotification *note) { reportQueued = YES; }];
  [self didReceiveRemoteNotification:userInfo];
  [[NSNotificationCenter defaultCenter] removeObserver:observer];
#else
  [self didReceiveRemoteNotification:userInfo];
#endif

  // AO-07b: a push this device could not open (`unknown_kid` / `no_key`) flagged a key re-send. Native re-subscribes on
  // any wake; here JS owns the Subscribe, so a pending flag wakes JS even when nothing else needs it (a background
  // upload, a deduped push), where it re-sends the key under the wake's deadline instead of at the next foreground.
  BOOL resubscribePending = NO;
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  resubscribePending = [SinchPushE2ee consumeResubscribe] && SinchPushTakeResubscribeWake();
#endif

  if (!reportQueued) {
    if (resubscribePending) {
      // Only the re-send flag woke JS: no report was sent, whatever JS answers about its outbox.
      [self wakeJSWithCompletionHandler:^(__unused UIBackgroundFetchResult result) {
        completionHandler(UIBackgroundFetchResultNoData);
      }];
    } else {
      completionHandler(UIBackgroundFetchResultNoData);
    }
    return;
  }

#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // The app has a usable mirrored token: a background URLSession sends the reports,
  // so this wake can finish at once and JS is not needed. Otherwise fall through to JS.
  // The upload can wait on the cross-process report lock for a couple of seconds, so it runs off
  // the main thread (this handler is called on it); the result comes back to main.
  NSArray<NSDictionary *> *queued =
      (NSArray<NSDictionary *> *)[[SinchPushSocket sharedInstance] reportOutboxEntries];
  void (^done)(UIBackgroundFetchResult) = [completionHandler copy];
  dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
    SinchPushBackgroundUpload result = [SinchPushReports uploadInBackground:queued];
    dispatch_async(dispatch_get_main_queue(), ^{
      switch (result) {
        case SinchPushBackgroundUploadHandedOff:
          NSLog(@"[SinchPush] background wake: reports handed to a background URLSession");
          if (resubscribePending) {
            // The reports are already on their way: `newData`, even if JS times out on the re-send.
            [self wakeJSWithCompletionHandler:^(__unused UIBackgroundFetchResult result) {
              done(UIBackgroundFetchResultNewData);
            }];
          } else {
            done(UIBackgroundFetchResultNewData);
          }
          return;
        case SinchPushBackgroundUploadNothingToSend:
          if (resubscribePending) {
            [self wakeJSWithCompletionHandler:^(__unused UIBackgroundFetchResult result) {
              done(UIBackgroundFetchResultNoData);
            }];
          } else {
            done(UIBackgroundFetchResultNoData);
          }
          return;
        case SinchPushBackgroundUploadUnavailable:
          [self wakeJSWithCompletionHandler:done];
          return;
      }
    });
  });
#else
  [self wakeJSWithCompletionHandler:completionHandler];
#endif
}

/**
 * Hands a background wake to JS (see `didReceiveRemoteNotification:fetchCompletionHandler:`):
 * JS sends the report and answers `completeBackgroundWake`.
 */
+ (void)wakeJSWithCompletionHandler:(void (^)(UIBackgroundFetchResult))completionHandler {
  NSString *wakeId = [[NSUUID UUID] UUIDString];
  void (^handler)(UIBackgroundFetchResult) = [completionHandler copy];
  SinchPushRunOnMain(^{
    if (gWakeHandlers == nil) {
      gWakeHandlers = [NSMutableDictionary dictionary];
      gPendingWakeIds = [NSMutableArray array];
    }
    gWakeHandlers[wakeId] = handler;
    SinchPush *listener = gWakeListener;
    if (listener != nil) {
      NSLog(@"[SinchPush] background wake %@: emitting to JS", wakeId);
      [listener sendEventWithName:kEventBackgroundWake body:@{@"wakeId" : wakeId}];
    } else {
      NSLog(@"[SinchPush] background wake %@: no JS listener yet, queued", wakeId);
      [gPendingWakeIds addObject:wakeId];
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kBackgroundWakeTimeoutSeconds * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
      SinchPushFinishWake(wakeId, UIBackgroundFetchResultNoData);
    });
    if (listener == nil) {
      dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kBackgroundWakeListenerGraceSeconds * NSEC_PER_SEC)),
                     dispatch_get_main_queue(), ^{
        // Still queued = never emitted: no JS listener showed up in time.
        if ([gPendingWakeIds containsObject:wakeId]) {
          NSLog(@"[SinchPush] background wake %@: no JS listener within grace", wakeId);
          SinchPushFinishWake(wakeId, UIBackgroundFetchResultNoData);
        }
      });
    }
  });
}

/**
 * `application:handleEventsForBackgroundURLSession:completionHandler:`. See the
 * header.
 */
+ (BOOL)handleEventsForBackgroundURLSession:(NSString *)identifier
                          completionHandler:(void (^)(void))completionHandler {
#ifdef SINCH_PUSH_SWIFT_AVAILABLE
  // A relaunch for the extension's session may come before the module exists: the E2EE hooks (the failure drain when
  // that session finishes) are set up by `install`, which is idempotent.
  [SinchPushE2ee install];
  return [SinchPushReports handleEventsForBackgroundURLSession:identifier
                                             completionHandler:completionHandler];
#else
  return NO;
#endif
}

#pragma mark - Helpers

+ (NSDictionary *)messageDictFromUserInfo:(NSDictionary *)userInfo source:(NSString *)source {
  NSMutableDictionary *data = [NSMutableDictionary dictionary];
  for (id key in userInfo) {
    // S2: the OTP code never leaves through a generic event.
    if ([key isKindOfClass:[NSString class]] && ![key isEqualToString:@"aps"] &&
        ![key isEqualToString:@"sinch.push.otp.code"]) {
      id value = userInfo[key];
      data[key] = [NSString stringWithFormat:@"%@", value];
    }
  }

  NSDictionary *aps = userInfo[@"aps"];
  id alert = aps[@"alert"];

  NSMutableDictionary *message = [NSMutableDictionary dictionary];
  message[@"data"] = data;
  message[@"source"] = source;

  if ([alert isKindOfClass:[NSDictionary class]]) {
    NSString *title = alert[@"title"];
    NSString *body = alert[@"body"];
    if (title) message[@"title"] = title;
    if (body) message[@"body"] = body;
  } else if ([alert isKindOfClass:[NSString class]]) {
    message[@"body"] = alert;
  }

  NSString *identity = userInfo[@"identity"];
  if ([identity isKindOfClass:[NSString class]]) {
    message[@"identity"] = identity;
  }

  return message;
}

- (NSDictionary *)messageDictFromUserInfo:(NSDictionary *)userInfo source:(NSString *)source {
  return [[self class] messageDictFromUserInfo:userInfo source:source];
}

#ifdef RCT_NEW_ARCH_ENABLED
// The spec methods are the `RCT_EXPORT_METHOD`s above, and the ObjC TurboModule
// dispatches them by selector at runtime.
- (std::shared_ptr<facebook::react::TurboModule>)getTurboModule:
    (const facebook::react::ObjCTurboModule::InitParams &)params
{
  return std::make_shared<facebook::react::NativeSinchPushSpecJSI>(params);
}
#endif

@end
