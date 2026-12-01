import './textEncoding';
import { AppState, I18nManager, NativeModules, Platform, Settings } from 'react-native';
import type { Spec } from './NativeSinchPush';
import {
  KeychainTokenStorage,
  accountKeyFor,
  DefaultAuthDataSource,
  DefaultAuthRepository,
  DefaultPushRepository,
  ReportOutboxFlusher,
  buildSharedReportRecord,
  buildTransport,
  resolveRegion,
  setAuthToken,
  defaultDeviceTokenStorage,
  resolveFingerprintStore,
} from './api';
import type {
  AuthDataSource,
  DeviceTokenStorage,
  FingerprintStore,
  PushRepository,
} from './api';
import type { AppConfig, AuthModel, SinchIdentity } from './api/authRepository';
import { onInAppMessageHandler } from './api/inAppMessage';
import { PendingUnsubscribes } from './api/pendingUnsubscribe';
import {
  discardTaps,
  pauseHeldTaps,
  subscribeToDeviceInfoChanged,
  subscribeToOtpHint,
  subscribeToPush,
  subscribeToBackgroundWake,
  subscribeToReportQueued,
  subscribeToToken,
} from './api/eventBus';
import {
  isDeviceInfo,
  subscribeFingerprint,
  toSubscribeDeviceInfo,
  type SubscribeDeviceInfo,
} from './api/deviceInfo';
import { parseE2eeKeyOffer, withdrawEncryptionKey, type E2eeKeyOffer } from './api/e2eeKey';
import { decodeJwtClaims } from './api/jwtClaims';
import {
  clearPendingPushMessages,
  displayNotification,
  getPendingPushMessages,
  getPushSocketState,
  onSocketMessageHandler,
  onSocketStateHandler,
  refreshPushSocketAuth,
  reportPushMessageStatus,
  sendPushSocketPoll,
  setPushSocketInitConfig,
  startPushSocket,
  stopPushSocket,
} from './pushSocket';
import { snapshotOtpAppearance } from './otp/appearance';
import { OtpManager } from './otp/manager';
import { clearScopedOtpTemplateCache } from './otp/template';
import { setOtpPresenter } from './otp/presenter';
import { OtpErrorCode } from './otp/types';
import type { OtpAppearance, OtpEvent, OtpHandler, OtpRequest, OtpResult } from './otp/types';
import type {
  DeviceInfo,
  DeviceToken,
  DeviceTokenType,
  PushReceiveHandler,
  SinchPushConfig,
  SignedIdentity,
  Subscription,
  TokenReceiveHandler,
} from './types';

export type {
  BackgroundServiceName,
  DeviceInfo,
  DeviceToken,
  DeviceTokenType,
  InAppMessage,
  InAppMessageCard,
  InAppMessageChoice,
  InAppMessageHandler,
  PushReceiveHandler,
  SinchPushConfig,
  SinchPushMessage,
  SignedIdentity,
  Subscription,
  TokenReceiveHandler,
} from './types';

export type {
  OtpAction,
  OtpAppearance,
  OtpButtonStyle,
  OtpButtonTemplate,
  OtpEvent,
  OtpHandler,
  OtpMode,
  OtpPresentation,
  OtpAnswerStatus,
  OtpRequest,
  OtpResult,
  OtpTemplate,
  OtpTemplateOutcome,
} from './otp/types';
export { OtpErrorCode } from './otp/types';

/**
 * The requested identity is signed out locally. The push API still holds its
 * subscriber, so that user's pushes can reach this device. The SDK retries the
 * `Unsubscribe` on the next start, foreground, `setIdentity` and `removeIdentity`.
 */
export class SinchUnsubscribeError extends Error {
  readonly cause: unknown;

  constructor(cause: unknown) {
    super('the requested identity is signed out locally, but the push API could not be told; the SDK retries the unsubscribe');
    this.name = 'SinchUnsubscribeError';
    this.cause = cause;
  }
}

export type {
  PushSocketConfig,
  PushSocketMessage,
  PushSocketState,
  PushSocketStatus,
  SocketDisplayRule,
  SocketMessageHandler,
  SocketStateHandler,
} from './pushSocket';

const LINKING_ERROR =
  `The package 'react-native-sinch-push' doesn't seem to be linked. Make sure: \n\n` +
  Platform.select({ ios: "- You have run 'pod install'\n", default: '' }) +
  '- You rebuilt the app after installing the package\n' +
  '- You are not using Expo Go\n';

const isTurboModuleEnabled =
  (global as any).__turboModuleProxy != null;

const resolvedModule: Spec | undefined = isTurboModuleEnabled
  ? require('./NativeSinchPush').default
  : NativeModules.SinchPush;

if (resolvedModule == null) {
  throw new Error(LINKING_ERROR);
}

const SinchPushNativeModule: Spec = resolvedModule;

export const EVENT_PUSH_RECEIVED = 'SinchPush:onPushReceived';
export const EVENT_TOKEN_RECEIVED = 'SinchPush:onTokenReceived';
export const EVENT_DEVICE_INFO_CHANGED = 'SinchPush:onDeviceInfoChanged';

/** Trailing debounce for `onDeviceInfoChanged` (a service start fires several). */
const DEVICE_INFO_DEBOUNCE_MS = 1000;

/** How long a background wake waits for the report flush before answering native `sent: false`. */
const BACKGROUND_WAKE_FLUSH_TIMEOUT_MS = 20_000;

let _config: SinchPushConfig | null = null;
let _authDataSource: AuthDataSource | null = null;
let _pushRepository: PushRepository | null = null;
// Logouts the server has not heard of (see `removeIdentity`).
let _pendingUnsubscribes: PendingUnsubscribes | null = null;
let _deviceTokenStorage: DeviceTokenStorage = defaultDeviceTokenStorage;
let _fingerprintStore: FingerprintStore = resolveFingerprintStore(_deviceTokenStorage);
let _tokenResendSub: Subscription | null = null;
let _deviceInfoSub: Subscription | null = null;
let _deviceInfoTimer: ReturnType<typeof setTimeout> | null = null;
let _reportFlusher: ReportOutboxFlusher | null = null;
let _reportQueuedSub: Subscription | null = null;
let _appStateSub: { remove(): void } | null = null;
// Background wakes that arrived before `initialize` built the flusher.
let _flusherWaiters: Array<(flusher: ReportOutboxFlusher) => void> = [];
// iOS: the App Group is told to native before the first credential is mirrored.
let _sharedReportsConfigured: Promise<void> = Promise.resolve();
// Successor native configuration waits for any earlier logout to clear its own container.
let _logoutNativeRetired: Promise<void> = Promise.resolve();
// Tail of the serialized Subscribe queue (never rejects). See `runExclusive`.
let _subscribeLock: Promise<unknown> = Promise.resolve();
// OTP (src/otp): the manager exists after `initialize`; the handler and the
// event listeners outlive it, so a call made before `initialize` is not lost.
let _otpManager: OtpManager | null = null;
let _initializeGeneration = 0;
let _authGeneration = 0;
let _authScope: { key: string; account: string; transportToken: string | null } | null = null;
let _pendingMint: { account: string; generation: number; result: Promise<AuthModel> } | null = null;
let _tapScope: { key: string; mode: 'initial' | 'switching' | 'ready' } | null = null;
let _otpGateClosed = false;

type NativeAuthContext = { generation: number; configured: Promise<void> };
let _otpHandler: OtpHandler | null = null;
const _otpListeners = new Set<(e: OtpEvent) => void>();

export function initialize(
  config: SinchPushConfig,
  options: { deviceTokenStorage?: DeviceTokenStorage } = {},
): Promise<void> {
  if (!config.projectID) {
    return Promise.reject(new Error('initialize requires projectID'));
  }
  if (!config.clientID) {
    return Promise.reject(new Error('initialize requires clientID'));
  }
  if (!config.configID) {
    return Promise.reject(new Error('initialize requires configID'));
  }
  if (config.env === 'custom') {
    if (!config.customPushApiUrl) {
      return Promise.reject(new Error('customPushApiUrl is required when env is "custom"'));
    }
    if (!config.customChatApiUrl) {
      return Promise.reject(new Error('customChatApiUrl is required when env is "custom"'));
    }
  }

  const initializeGeneration = ++_initializeGeneration;
  const isLatestInitialize = () => initializeGeneration === _initializeGeneration;
  const previousOtpManager = _otpManager;
  _otpManager = null;

  config = { ...config, ios: config.ios && { ...config.ios }, socket: config.socket && { ...config.socket } };
  const { pushBaseUrl, chatBaseUrl } = resolveRegion(config);
  const account = accountKeyFor({
    clientID: config.clientID,
    projectID: config.projectID,
    configID: config.configID,
    region: config.env,
    customPushApiUrl: config.customPushApiUrl,
  });
  const { appGroup, e2eeExtension, e2eeWithoutExtension } = config.ios ?? {};
  const credentialKey = JSON.stringify([
    config.clientID, config.projectID, config.configID, config.env,
    pushBaseUrl, chatBaseUrl, config.socket?.customWsUrl || null,
  ]);
  const authKey = JSON.stringify([
    credentialKey, appGroup || null, e2eeExtension === true, e2eeWithoutExtension === true,
  ]);
  if (_authScope?.key !== authKey) {
    _authScope = { key: authKey, account, transportToken: null };
    _authGeneration++;
    _otpGateClosed = false;
    setAuthToken(null);
  }
  const authScope = _authScope;
  const generation = _authGeneration;
  const isCurrent = () => generation === _authGeneration;
  const authToken = () => isCurrent() ? authScope.transportToken : null;
  const publishToken = (token: string | null) => {
    if (!isCurrent()) return;
    authScope.transportToken = token;
    setAuthToken(token);
  };
  const socketKey = JSON.stringify([
    authKey, config.socket?.allowInsecureWs === true, config.socket?.enabled,
  ]);
  const tapScope: NonNullable<typeof _tapScope> = {
    key: socketKey,
    mode: !_tapScope ? 'initial' : _tapScope.key === socketKey ? _tapScope.mode : 'switching',
  };
  _tapScope = tapScope;
  const resumeTaps = tapScope.mode === 'switching'
    ? discardTaps()
    : tapScope.mode === 'initial' ? pauseHeldTaps() : undefined;
  const finishTapInitialization = () => {
    if (_tapScope === tapScope) tapScope.mode = 'ready';
    resumeTaps?.();
  };

  const otpAppearance = snapshotOtpAppearance(config.otpAppearance);
  _config = config;
  if (options.deviceTokenStorage) {
    _deviceTokenStorage = options.deviceTokenStorage;
  }
  _fingerprintStore = resolveFingerprintStore(_deviceTokenStorage);
  const authRepository = new DefaultAuthRepository(buildTransport({
    baseUrl: chatBaseUrl,
    useBinaryFormat: false,
    enableLogging: config.enableLogging,
    // Issuing a signed identity uses the signature, without a previous push JWT.
    authToken: () => null,
  }));
  _pushRepository = new DefaultPushRepository(buildTransport({
    baseUrl: pushBaseUrl,
    enableLogging: config.enableLogging,
    authToken,
  }));

  const storage = new KeychainTokenStorage(account);
  const authDataSource = new DefaultAuthDataSource(authRepository, storage, publishToken, isCurrent, {
    credentialKey,
    waitForPreviousMint: () => {
      // Another initialization can share this Keychain account while its prior write rolls back.
      const mint = _pendingMint;
      if (mint?.account === account && mint.generation !== generation) {
        return mint.result.then(() => {}, () => {});
      }
      return undefined;
    },
  });
  _authDataSource = authDataSource;
  _pendingUnsubscribes = new PendingUnsubscribes(account, _pushRepository);
  // OTP calls carry the access token and the answer: they never follow a redirect (S3).
  const otpRepository = new DefaultPushRepository(
    buildTransport({ baseUrl: pushBaseUrl, enableLogging: config.enableLogging, redirect: 'error', authToken }),
  );
  _reportFlusher = createReportFlusher(_pushRepository, authDataSource);
  const waiting = _flusherWaiters;
  _flusherWaiters = [];
  for (const resolve of waiting) resolve(_reportFlusher);
  setPushSocketInitConfig(config, socketKey, () => authDataSource.currentAccessToken());
  const sharedReportsConfigured = Promise.all([_sharedReportsConfigured, _logoutNativeRetired]).then(async () => {
    if (!isCurrent()) return;
    await configureSharedReports(appGroup);
    if (!isCurrent()) return;
    await configureE2ee(e2eeExtension === true, e2eeWithoutExtension === true, generation);
  });
  _sharedReportsConfigured = sharedReportsConfigured;

  // Disposal calls host listeners synchronously. Give those callbacks the new
  // account and let a nested initialize take over before installing watchers.
  previousOtpManager?.dispose();
  if (!isLatestInitialize()) {
    finishTapInitialization();
    return Promise.resolve();
  }

  // Install the persistent token-event watcher BEFORE we trigger native token
  // capture so the very first emission (which may be the FCM token fetched
  // synchronously-enough after init) routes through the resend-on-change path.
  installTokenResendWatcher();
  installDeviceInfoWatcher();
  installReportOutboxWatchers();
  installOtpManager(initializeGeneration, otpRepository, authDataSource, pushBaseUrl, config.projectID, otpAppearance);
  if (!isLatestInitialize()) {
    finishTapInitialization();
    return Promise.resolve();
  }

  // The relay off switch (SB-66): an explicit `socket.enabled` is applied and
  // persisted natively *before* the start-up check below, so that check (and
  // any Subscribe it makes) sees `RELAY_DISABLED`; omitted, the persisted value
  // stands. Same queue as the check, so the two cannot interleave.
  const explicitRelay = config.socket?.enabled;
  const relayApplied =
    typeof explicitRelay === 'boolean'
      ? runExclusive(async () => {
          if (!isLatestInitialize()) return;
          try {
            await applyRelaySwitch(explicitRelay, initializeGeneration);
          } catch (e) {
            // A switch native could not apply must not stop the SDK from
            // initializing: the host is warned here, and the start-up check
            // behind it still runs against whatever native holds.
            // eslint-disable-next-line no-console
            console.warn('[sinch] could not apply socket.enabled:', e);
          }
        })
      : null;

  void runExclusive(async (nativeAuth) => {
    try {
      if (!isLatestInitialize()) return;
      const auth = await authDataSource.currentAuthorization();
      if (!isLatestInitialize()) return;
      if (auth?.accessToken) {
        publishToken(auth.accessToken);
        // A launch straight into the foreground emits no AppState change.
        if (AppState.currentState === 'active') flushReportOutbox();
        await mirrorSharedReportSession(nativeAuth, auth);
      } else {
        // Native may still hold the session of the previous configuration.
        await nativeAuth.configured;
        if (isLatestInitialize()) await clearSharedReportSession();
      }
    } finally {
      finishTapInitialization();
    }
  }).catch(() => {});

  // A logout of an earlier run that the push API never heard of.
  void runExclusive(async () => {
    if (isLatestInitialize()) await flushPendingUnsubscribes();
  });

  // App start: the token is unchanged but the OS, the SDK or the background
  // service may not be what the last Subscribe carried. The check is
  // fire-and-forget: it is not part of the promise `initialize` returns.
  void runExclusive(async (nativeAuth) => {
    if (isLatestInitialize()) await resubscribeIfChanged(nativeAuth);
  }).catch((e) => {
    // eslint-disable-next-line no-console
    console.warn('[sinch] subscribe on start failed', e);
  });

  const autoRegister = config.autoRegisterForToken !== false;
  const registered: Promise<void> = autoRegister
    ? SinchPushNativeModule.registerForToken().then(() => undefined)
    : Promise.resolve();
  return Promise.all([relayApplied, registered, sharedReportsConfigured]).then(() => undefined);
}

/**
 * Persists the relay switch natively. Turning it off also drops the JS side of
 * a running socket (its config with the JWT, the state poll): native has
 * stopped, and a later `setIdentity` or `setRelayEnabled(true)` must not
 * restart it behind the host's back.
 */
async function applyRelaySwitch(enabled: boolean, generation = _initializeGeneration): Promise<void> {
  await SinchPushNativeModule.setRelayEnabled(enabled);
  if (!enabled && generation === _initializeGeneration) {
    await stopPushSocket(false);
  }
}

export async function setIdentity(signedIdentity: SignedIdentity): Promise<void> {
  if (!signedIdentity.userID) {
    throw new Error('setIdentity requires a non-empty userID');
  }
  if (!signedIdentity.signedUserID) {
    throw new Error('setIdentity requires a non-empty signedUserID');
  }
  if (!_config || !_authDataSource || !_pushRepository || !_authScope) {
    throw new Error('SinchPush not initialized. Call initialize() first.');
  }

  const identity: SinchIdentity = {
    kind: 'selfSigned',
    userId: signedIdentity.userID,
    signedUserId: signedIdentity.signedUserID,
  };
  const appConfig: AppConfig = {
    clientID: _config.clientID,
    projectID: _config.projectID,
    configID: _config.configID,
    region: _config.env,
  };
  const authDataSource = _authDataSource;
  const pushRepository = _pushRepository;
  const pendingUnsubscribes = _pendingUnsubscribes;
  const account = _authScope.account;
  const generation = _authGeneration;
  const isCurrent = () => generation === _authGeneration;
  const requireCurrent = () => {
    if (!isCurrent()) throw new Error('SDK configuration changed while setting identity');
  };
  const owner = identity.userId;
  const resumeTaps = pauseHeldTaps();

  // A queued logout must retire its own credential before a new one is stored.
  let ownerChanged = false;
  let reopened = false;
  let resumeTapAdmission: (() => void) | undefined;
  try {
    await runExclusive(async (nativeAuth) => {
      requireCurrent();
      const stored = await authDataSource.currentAuthorization();
      requireCurrent();
      ownerChanged = storedOwner(stored) !== owner;
      if (ownerChanged) {
        resumeTapAdmission = discardTaps();
        _otpGateClosed = true;
        _otpManager?.closeGate();
        requireCurrent();
        if (stored) await clearReportOutbox();
        requireCurrent();
      }

      const mint = authDataSource.generateToken(appConfig, identity);
      _pendingMint = { account, generation, result: mint };
      const token = await mint.finally(() => { _pendingMint = null; });
      requireCurrent();
      // A committed sign-in supersedes this owner's pending Unsubscribe. Retire it
      // before Subscribe while the retry queue is still held.
      await pendingUnsubscribes?.dropOwner(owner);
      requireCurrent();
      await mirrorSharedReportSession(nativeAuth, token);
      requireCurrent();
      await bindE2ee(nativeAuth, token);
      requireCurrent();
      const dt = await getDeviceToken();
      requireCurrent();
      if (dt?.token) await subscribeWith(nativeAuth, pushRepository, dt.token, token.accessToken);
      requireCurrent();
      _otpGateClosed = false;
      reopened = _otpManager?.openGate() ?? false;
    });
  } catch (e) {
    requireCurrent();
    throw e;
  } finally {
    resumeTapAdmission?.();
    resumeTaps();
  }
  requireCurrent();
  flushReportOutbox();
  void runExclusive(async () => {
    if (isCurrent()) await flushPendingUnsubscribes();
  });
  void refreshPushSocketAuth();
  if (ownerChanged || reopened) _otpManager?.refresh();
}

export async function removeIdentity(signedIdentity: SignedIdentity): Promise<void> {
  if (!signedIdentity.userID) {
    throw new Error('removeIdentity requires a non-empty userID');
  }
  if (!signedIdentity.signedUserID) {
    throw new Error('removeIdentity requires a non-empty signedUserID');
  }
  if (!_config || !_authDataSource) return;

  const owner = signedIdentity.userID;
  const configID = _config.configID;
  const deviceToken = _deviceToken;
  const authDataSource = _authDataSource;
  const pushRepository = _pushRepository;
  const pendingUnsubscribes = _pendingUnsubscribes;
  const generation = _authGeneration;
  const isCurrent = () => generation === _authGeneration;
  const deviceTokenStorage = _deviceTokenStorage;
  const fingerprintStore = _fingerprintStore;
  const resumeTaps = pauseHeldTaps();
  let retireNative!: () => void;
  // This operation is queued behind earlier native cleanup. initialize may
  // proceed once we retire the old container, even if Unsubscribe is still in flight.
  _logoutNativeRetired = new Promise<void>((resolve) => { retireNative = resolve; });

  await runExclusive(async ({ configured }) => {
    let stored: AuthModel | null;
    let activeOwner: string | null;
    let nativeRetirementFailure: { cause: unknown } | undefined;
    let resumeTapAdmission: (() => void) | undefined;
    try {
      stored = await authDataSource.currentAuthorization();
      activeOwner = storedOwner(stored);
      if (stored && activeOwner === owner) {
        if (isCurrent()) {
          cancelPendingDeviceInfoCheck();
          _otpGateClosed = true;
          resumeTapAdmission = discardTaps();
          _otpManager?.closeGate();
        }
        // Earlier sessions use the configuration captured when logout was called.
        // Successor configuration and identity writes cannot overtake these clears.
        await configured;
        await clearReportOutbox();
        try {
          await SinchPushNativeModule.clearE2eeKeys();
        } catch (e) {
          nativeRetirementFailure = { cause: e };
          // eslint-disable-next-line no-console
          console.warn('[sinch] clearing the E2EE keys failed', e);
        }
        try {
          await clearSharedReportSession();
        } catch (e) {
          nativeRetirementFailure ??= { cause: e };
        }
      }
    } finally {
      retireNative();
      resumeTapAdmission?.();
      resumeTaps();
    }

    if (!stored || activeOwner !== owner) {
      // An unreadable owner cannot safely be excluded from a retry.
      if (stored && activeOwner === null) return;
      const result = await pendingUnsubscribes?.flush(async () => activeOwner, owner);
      if (result?.left) throw new SinchUnsubscribeError(result.error);
      return;
    }

    await authDataSource.deleteToken();
    if (isCurrent()) void refreshPushSocketAuth();
    try {
      const dt = deviceToken ?? (await getDeviceToken())?.token ?? null;
      if (dt && stored.accessToken && pushRepository) {
        try {
          await pushRepository.unsubscribe(dt, stored.accessToken, configID);
        } catch (e) {
          await pendingUnsubscribes?.add({ token: dt, accessToken: stored.accessToken, configID, owner, at: Date.now() });
          throw new SinchUnsubscribeError(e);
        }
      }
    } finally {
      await deviceTokenStorage.clearLastSent();
      try {
        await fingerprintStore.clearLastSubscribedFingerprint();
      } catch (e) {
        // eslint-disable-next-line no-console
        console.warn('[sinch] clearing the subscribe fingerprint failed', e);
      }
      if (isCurrent()) {
        _otpGateClosed = false;
        _otpManager?.openGate();
      }
    }
    if (nativeRetirementFailure) throw nativeRetirementFailure.cause;
  });
}

let _deviceToken: string | null = null;

export function setDeviceToken(token: string): void {
  if (!token) {
    throw new Error('setDeviceToken requires a non-empty token');
  }
  _deviceToken = token;
}

export async function getDeviceToken(): Promise<DeviceToken | null> {
  if (_deviceToken) {
    return { token: _deviceToken, type: defaultTokenType() };
  }

  const result = (await SinchPushNativeModule.getDeviceToken()) as
    | Partial<DeviceToken>
    | null
    | undefined;
  if (result == null || !result.token) {
    return null;
  }
  return { token: result.token, type: result.type ?? defaultTokenType() };
}

function defaultTokenType(): DeviceTokenType {
  return Platform.OS === 'ios' ? 'apns' : 'fcm';
}

export function registerForToken(): Promise<void> {
  return SinchPushNativeModule.registerForToken();
}

/**
 * The id that identifies this **install**: a lowercase canonical UUID
 * (`8-4-4-4-12`), generated on first use and then only read. It is stable for
 * the life of the install — not rotated by a token refresh, an identity change
 * or a socket restart — and is the value the relay receives in
 * `Hello.installation_id` and the push API in `Subscribe.installation_id`.
 *
 * @throws Rejects with `E_INSTALLATION_ID_UNAVAILABLE` when the id cannot be
 * produced right now, and with `E_UNAVAILABLE` on an iOS build without the
 * Swift socket target. If a stored ID cannot be read, reject without replacing
 * it. If creating or persisting a new ID fails, reject without returning or
 * caching the candidate. Retry when storage is available.
 *
 * ```ts
 * const installationId = await SinchPush.getInstallationId();
 * ```
 */
export async function getInstallationId(): Promise<string> {
  return SinchPushNativeModule.getInstallationId();
}

/**
 * The facts `Subscribe` and the socket's `Hello` both carry about this install:
 * installation id, platform, OS version, SDK version, bundle id and the Android
 * background-service state (`'UNSUPPORTED'` on iOS). The service state follows
 * the socket configuration and whether the foreground service is up, so it can
 * change while the app runs; the SDK re-subscribes when it does, and it is
 * `'RELAY_DISABLED'` while the relay is off.
 *
 * @throws Rejects like `getInstallationId` when the installation id cannot be
 * produced.
 */
export async function getDeviceInfo(): Promise<DeviceInfo> {
  return (await SinchPushNativeModule.getDeviceInfo()) as DeviceInfo;
}

/**
 * The relay switch (SB-66). The relay is **off by default**: nothing opens a
 * socket, posts a relay notification or starts the Android foreground service
 * until it is turned on here or with `initialize`'s `socket.enabled: true`
 * (on Android also the `SinchPush_relay=true` gradle property).
 *
 * `false` turns the relay channel off for this install: the socket is closed,
 * on Android the foreground service is stopped and its component disabled,
 * `startPushSocket` rejects with `E_RELAY_DISABLED`, and
 * `getDeviceInfo().backgroundService` becomes `'RELAY_DISABLED'`. FCM / APNs
 * delivery and cross-channel dedupe are unaffected.
 *
 * `true` turns it back on and starts no socket — call `startPushSocket` as
 * after any other stop. The value is persisted natively, so it survives
 * restarts and is the one `initialize`'s `socket.enabled` writes. An app that
 * enabled the relay before upgrading to 1.1.0 therefore stays on after the
 * upgrade, until it calls `setRelayEnabled(false)` (or passes
 * `socket.enabled: false`).
 *
 * On Android without the `SinchPush_relay=true` gradle property the relay is
 * not built in: `isRelayEnabled()` reads `false` even after
 * `setRelayEnabled(true)`.
 *
 * After the switch is applied the SDK re-subscribes **immediately** (not
 * debounced) when the device info changed: exactly one Subscribe if the value
 * changed, none if it did not. A failed Subscribe is logged, not thrown: the
 * switch itself is applied and the next start or device-info change retries.
 *
 * ```ts
 * await SinchPush.setRelayEnabled(false);
 * ```
 */
export async function setRelayEnabled(enabled: boolean): Promise<void> {
  if (typeof enabled !== 'boolean') {
    throw new Error('setRelayEnabled requires a boolean');
  }
  await runExclusive(async (nativeAuth) => {
    await applyRelaySwitch(enabled);
    try {
      await resubscribeIfChanged(nativeAuth);
    } catch (e) {
      // eslint-disable-next-line no-console
      console.warn('[sinch] re-subscribe after setRelayEnabled failed', e);
    }
  });
}

/**
 * Whether the relay is on for this install: the value `setRelayEnabled` or
 * `initialize`'s `socket.enabled` last persisted, `false` when nothing has ever
 * turned it on. On Android without `SinchPush_relay=true` it is always `false`.
 */
export async function isRelayEnabled(): Promise<boolean> {
  return SinchPushNativeModule.isRelayEnabled();
}

export function onPushReceiveHandler(
  handler: PushReceiveHandler
): Subscription {
  return subscribeToPush(handler);
}

export function onTokenReceiveHandler(
  handler: TokenReceiveHandler
): Subscription {
  return subscribeToToken(handler);
}

export { onInAppMessageHandler };

export {
  startPushSocket,
  stopPushSocket,
  getPushSocketState,
  sendPushSocketPoll,
  getPendingPushMessages,
  clearPendingPushMessages,
  displayNotification,
  reportPushMessageStatus,
  onSocketMessageHandler,
  onSocketStateHandler,
};

/**
 * Custom OTP handler (CONTRACT D17, D23). While set, an OTP request goes to
 * `handler` instead of the SDK screen: no template fetch, no modal; it gets the
 * request fetched from the server (with `code`) once, and answers with
 * `respondToOtp`. Returns the unsubscribe; `null` goes back to `<SinchOtpModal />`.
 * Remembered when called before `initialize`. Nothing is delivered until a
 * handler is set or a modal is mounted. The custom screen is the app's own to
 * protect against screen capture.
 */
export function setOtpHandler(handler: OtpHandler | null): () => void {
  _otpHandler = handler;
  _otpManager?.setHandler(handler);
  return () => {
    if (_otpHandler !== handler || handler === null) return;
    setOtpHandler(null);
  };
}

/**
 * Answers an OTP request (CONTRACT D23). Accepted results: `CANCELLED`, and the
 * request's one primary value: `APPROVED` in approve mode, `CONFIRMED` in code
 * mode (never the code text, D11). Rejects with `E_OTP_UNKNOWN_REQUEST`,
 * `E_OTP_ALREADY_ANSWERED` (also when another device answered first),
 * `E_OTP_INVALID_RESULT` (any other value, or the server refused it), `E_OTP_EXPIRED`
 * or `E_OTP_REPORT_FAILED` (a permanent server error, or the retries ran out at
 * the request's expiry). Transient failures are retried in memory, so the promise
 * can stay pending until then. Nothing is stored on the device.
 */
export function respondToOtp(requestId: string, result: OtpResult): Promise<void> {
  if (!_otpManager) {
    return Promise.reject(
      Object.assign(new Error('OTP request is unknown: SinchPush not initialized'), {
        code: OtpErrorCode.unknownRequest,
      }),
    );
  }
  return _otpManager.respond(requestId, result);
}

/** The pending OTP requests the server returns now, minus ones answered here; without delivering them. */
export async function getPendingOtpRequests(): Promise<OtpRequest[]> {
  return _otpManager ? _otpManager.getPending() : [];
}

/** Diagnostics for the example app and QA. Never carries the code or the result. */
export function onOtpEvent(listener: (e: OtpEvent) => void): Subscription {
  _otpListeners.add(listener);
  return { remove: () => void _otpListeners.delete(listener) };
}

/** Empties the persisted OTP template cache (test aid). */
export async function clearOtpTemplateCache(): Promise<void> {
  if (_otpManager) await _otpManager.clearTemplateCache();
  else await clearScopedOtpTemplateCache(SinchPushNativeModule);
}

/** Dev-only lookup of a legacy server template. It does not style or present a request. */
export function __fetchOtpTemplate(templateId?: string) {
  if (typeof __DEV__ === 'undefined' || !__DEV__) return Promise.resolve(null);
  return _otpManager?.fetchLabTemplate(templateId) ?? Promise.resolve(null);
}

/**
 * Dev-only aid: a local OTP preview (shown like a real request, never sent;
 * answering it reports `local_only`). Does nothing (returns `null`) unless
 * `__DEV__` is true or the arguments are invalid.
 */
export function __simulateOtp(options: {
  mode: 'code' | 'approve';
  code?: string;
  templateId?: string;
  templateVersion?: number;
  expiresInSeconds?: number;
}): OtpRequest | null {
  if (typeof __DEV__ === 'undefined' || !__DEV__) return null;
  return _otpManager ? _otpManager.simulateOtp(options) : null;
}

/** The SDK's full-screen OTP screen (D18, D20). Mount it once at the app root. */
export { SinchOtpModal } from './otp/OtpModal';
import { SinchOtpModal } from './otp/OtpModal';

const SinchPush = {
  initialize,
  setIdentity,
  removeIdentity,
  setDeviceToken,
  getDeviceToken,
  registerForToken,
  getInstallationId,
  getDeviceInfo,
  setRelayEnabled,
  isRelayEnabled,
  onPushReceiveHandler,
  onTokenReceiveHandler,
  onInAppMessageHandler,
  startPushSocket,
  stopPushSocket,
  getPushSocketState,
  sendPushSocketPoll,
  getPendingPushMessages,
  clearPendingPushMessages,
  displayNotification,
  reportPushMessageStatus,
  onSocketMessageHandler,
  onSocketStateHandler,
  setOtpHandler,
  respondToOtp,
  getPendingOtpRequests,
  onOtpEvent,
  clearOtpTemplateCache,
  __fetchOtpTemplate,
  __simulateOtp,
  SinchOtpModal,
};

export default SinchPush;

// --- internal --------------------------------------------------------------

declare const __DEV__: boolean | undefined;

const httpsRequired = {
  getOtpTemplate: () => Promise.reject(new Error('OTP requires https')),
  listPendingOtpRequests: () => Promise.reject(new Error('OTP requires https')),
  respondOtp: () => Promise.reject(new Error('OTP requires https')),
};

function warn(message: string): void {
  // eslint-disable-next-line no-console
  console.warn(message);
}

function installOtpManager(
  generation: number,
  pushRepository: PushRepository,
  authDataSource: AuthDataSource,
  pushBaseUrl: string,
  projectID: string,
  appearance: OtpAppearance,
): void {
  const dev = typeof __DEV__ !== 'undefined' && __DEV__ === true;
  const secure = pushBaseUrl.startsWith('https://') || (dev && pushBaseUrl.startsWith('http://'));
  if (!secure) warn('[sinch] OTP requires an https push URL; OTP is disabled');
  if (generation !== _initializeGeneration) return;
  const manager = new OtpManager({
    appearance,
    locale: otpLocale,
    templateCacheScope: JSON.stringify([pushBaseUrl.replace(/\/+$/, ''), projectID]),
    native: SinchPushNativeModule,
    repository: secure ? pushRepository : httpsRequired,
    currentAccessToken: () => authDataSource.currentAccessToken(),
    isAppActive: () => AppState.currentState === 'active',
    allowHttpImages:
      typeof __DEV__ !== 'undefined' && __DEV__ === true && pushBaseUrl.startsWith('http://'),
    now: () => Date.now(),
    setTimer: (fn, ms) => setTimeout(fn, ms),
    clearTimer: (handle) => clearTimeout(handle as ReturnType<typeof setTimeout>),
    subscribeToHints: subscribeToOtpHint,
  });
  manager.onOtpEvent((e) => {
    for (const l of [..._otpListeners]) {
      try {
        l(e);
      } catch {
        // a diagnostics listener must not break the flow
      }
    }
  });
  _otpManager = manager;
  if (_otpGateClosed) manager.closeGate();
  manager.start();
  if (_otpHandler) manager.setHandler(_otpHandler);
  if (generation === _initializeGeneration) setOtpPresenter(manager.presenter);
}

function otpLocale(): string | undefined {
  if (Platform.OS === 'ios') {
    const languages: unknown = Settings?.get('AppleLanguages');
    if (Array.isArray(languages) && typeof languages[0] === 'string') return languages[0];
    const locale: unknown = Settings?.get('AppleLocale');
    if (typeof locale === 'string') return locale;
  }
  return I18nManager?.getConstants().localeIdentifier ??
    (typeof Intl === 'undefined' ? undefined : Intl.DateTimeFormat().resolvedOptions().locale);
}

function installTokenResendWatcher(): void {
  // Idempotent: replace any previous subscription so repeated initialize()
  // calls don't stack watchers.
  if (_tokenResendSub) {
    _tokenResendSub.remove();
    _tokenResendSub = null;
  }
  _tokenResendSub = subscribeToToken((deviceToken) => {
    void maybeResendDeviceToken(deviceToken.token, deviceToken.type);
  });
}

function installDeviceInfoWatcher(): void {
  if (_deviceInfoSub) {
    _deviceInfoSub.remove();
    _deviceInfoSub = null;
  }
  cancelPendingDeviceInfoCheck();
  // Only Android emits it (the foreground service changes the state).
  _deviceInfoSub =
    Platform.OS === 'android'
      ? subscribeToDeviceInfoChanged(scheduleDeviceInfoCheck)
      : null;
}

function installReportOutboxWatchers(): void {
  _reportQueuedSub?.remove();
  _appStateSub?.remove();
  _reportQueuedSub = subscribeToReportQueued(() => {
    // A push that queues while backgrounded is reported when the app is next active.
    if (AppState.currentState !== 'active') return;
    void _authDataSource?.currentAccessToken().then(
      (token) => {
        if (token) flushReportOutbox();
      },
      () => {},
    );
  });
  _appStateSub = AppState.addEventListener('change', (state) => {
    if (state === 'active') {
      flushReportOutbox();
      _otpManager?.onAppActive();
      void runExclusive(() => flushPendingUnsubscribes());
      void runExclusive(resubscribeIfE2eeFlagged).catch((e) => {
        // eslint-disable-next-line no-console
        console.warn('[sinch] re-subscribe after an unopened sealed push failed', e);
      });
    }
  });
}

// Subscribed at module load, not in `initialize`: iOS can launch the app in the
// background for a push, and the event may arrive before the host's JS has
// reached `initialize` (or before it can, e.g. behind a login gate).
subscribeToBackgroundWake((wakeId) => {
  void handleBackgroundWake(wakeId);
});

/** The flusher, once `initialize` has built it. */
function whenFlusherReady(): Promise<ReportOutboxFlusher> {
  if (_reportFlusher) return Promise.resolve(_reportFlusher);
  return new Promise((resolve) => {
    _flusherWaiters.push(resolve);
  });
}

/**
 * iOS woke the app for a push whose DELIVERED report it queued, and holds the
 * system completion handler until it hears back: flush the outbox once, then
 * say whether it got out. The whole of it - waiting for `initialize` when the
 * wake beat it, and the flush - is bounded by one deadline, which is shorter
 * than native's own 25 s. Never rejects.
 */
async function handleBackgroundWake(wakeId: string): Promise<void> {
  let sent = false;
  let timer: ReturnType<typeof setTimeout> | undefined;
  const deadline = new Promise<'timeout'>((resolve) => {
    timer = setTimeout(() => resolve('timeout'), BACKGROUND_WAKE_FLUSH_TIMEOUT_MS);
  });
  try {
    const flusher = await Promise.race([whenFlusherReady(), deadline]);
    if (flusher !== 'timeout') {
      // Native re-subscribes on any wake (AO-07b): a push it could not open (`unknown_kid` / `no_key`) has flagged a
      // key re-send, and waiting for the foreground would keep the user on the fallback text until they open the app.
      // It runs beside the flush under the same deadline; neither waits for the other, and it never rejects.
      await Promise.race([Promise.all([flusher.flush(), resubscribeOnWake()]), deadline]);
      // The flush never rejects and reports nothing itself: what it sent is gone
      // from the outbox, what it could not send is still in it. After a timeout
      // the flush is still running, so this reads the outbox as it is now.
      sent = (await SinchPushNativeModule.getReportOutbox()).length === 0;
    }
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] background wake flush failed', e);
  } finally {
    if (timer !== undefined) clearTimeout(timer);
  }
  try {
    await SinchPushNativeModule.completeBackgroundWake(wakeId, sent);
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] completing the background wake failed', e);
  }
}

/** The flagged re-subscribe of a background wake, behind the Subscribe queue. Never rejects. */
async function resubscribeOnWake(): Promise<void> {
  try {
    await runExclusive(resubscribeIfE2eeFlagged);
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] re-subscribe on a background wake failed', e);
  }
}

function createReportFlusher(
  pushRepository: PushRepository,
  authDataSource: AuthDataSource,
): ReportOutboxFlusher {
  return new ReportOutboxFlusher({
    getOutbox: () => SinchPushNativeModule.getReportOutbox(),
    removeEntries: (entries) => SinchPushNativeModule.removeReportOutboxEntries(entries),
    reportEvents: (events, accessToken) => pushRepository.reportEvents(events, accessToken),
    currentToken: () => authDataSource.currentAccessToken(),
    now: () => Date.now(),
    sleep: (ms) => new Promise((resolve) => setTimeout(resolve, ms)),
    random: () => Math.random(),
  });
}

function storedOwner(auth: AuthModel | null): string | null {
  if (!auth) return null;
  const identity = auth.sinchIdentity;
  const userId = identity?.kind !== 'anonymous' ? identity?.userId : undefined;
  return userId || decodeJwtClaims(auth.accessToken)?.uuid || null;
}

/** Retry failed logouts only after checking who is currently stored for this account. */
async function flushPendingUnsubscribes(): Promise<void> {
  const pending = _pendingUnsubscribes;
  const authDataSource = _authDataSource;
  const generation = _authGeneration;
  try {
    await pending?.flush(async () => {
      const auth = await authDataSource?.currentAuthorization();
      if (generation !== _authGeneration) return undefined;
      return auth ? storedOwner(auth) ?? undefined : null;
    });
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] retrying pending unsubscribes failed', e);
  }
}

/** Fire-and-forget: the flusher logs what it cannot do and never rejects. */
function flushReportOutbox(): void {
  void _reportFlusher?.flush();
}

/**
 * iOS only. Tells native which App Group the Notification Service Extension
 * shares with the app. Never rejects.
 */
async function configureSharedReports(appGroup: string | undefined): Promise<void> {
  if (Platform.OS !== 'ios') return;
  try {
    await SinchPushNativeModule.configureSharedReports(appGroup || null);
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] configuring the shared report storage failed', e);
  }
}

/**
 * Mirrors the minimal report credential to native so the iOS extension, background
 * uploads and the Android messaging service can report with it while the app's JS is
 * not running. Called when a JWT is restored or stored. Never rejects.
 *
 * The JWT is not renewed behind the host's back: once its `exp` has passed, native
 * uploads stop until the next `setIdentity` mints a new one (reports stay queued).
 */
async function mirrorSharedReportSession(
  { generation, configured }: NativeAuthContext,
  auth: Parameters<typeof buildSharedReportRecord>[0],
): Promise<void> {
  if (!_config || generation !== _authGeneration) return;
  const { pushBaseUrl } = resolveRegion(_config);
  try {
    await configured;
    if (generation !== _authGeneration) return;
    await SinchPushNativeModule.setSharedReportSession(
      buildSharedReportRecord(auth, pushBaseUrl),
    );
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] mirroring the report credential failed', e);
  }
}

/**
 * iOS only. Tells native whether the host's Notification Service Extension can open a sealed push
 * (`ios.e2eeExtension`) or the host opted in to E2EE without one (`ios.e2eeWithoutExtension`, H19): with neither this
 * install registers no encryption key (K8). The extension mode wins when both are set. The second call applies the
 * mode, so it comes last. Never rejects.
 */
async function configureE2ee(
  extensionConfigured: boolean,
  withoutExtension: boolean,
  generation: number,
): Promise<void> {
  if (Platform.OS !== 'ios') return;
  try {
    await SinchPushNativeModule.configureE2ee(extensionConfigured);
    if (generation !== _authGeneration) return;
    await SinchPushNativeModule.configureE2eeWithoutExtension(withoutExtension);
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] configuring E2EE failed', e);
  }
}

/**
 * Binds the identity the stored keys belong to (the JWT `appId` claim byte-exact, and the user):
 * a different user wipes every key (M7). Native keeps the binding in memory, so this runs at every
 * `setIdentity` and before the Subscribe of every app start. Never rejects; a failure leaves this
 * install without a key until the next attempt.
 */
async function bindE2ee(
  { generation, configured }: NativeAuthContext,
  auth: Parameters<typeof buildSharedReportRecord>[0],
): Promise<void> {
  const { appId, userId } = buildSharedReportRecord(auth, '');
  if (!appId || !userId) return;
  try {
    await configured;
    if (generation !== _authGeneration) return;
    await SinchPushNativeModule.bindE2eeIdentity(appId, userId);
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] binding the E2EE identity failed', e);
  }
}

/**
 * What native offers for the `encryption_key` of this Subscribe. It never blocks one: a failure
 * logs and the Subscribe goes without a key, like `fetchDeviceInfo`.
 */
async function fetchE2eeKey({ generation, configured }: NativeAuthContext, accessToken: string): Promise<E2eeKeyOffer> {
  const appId = decodeJwtClaims(accessToken)?.appId;
  if (!appId) return { kind: 'none' };
  try {
    await configured;
    if (generation !== _authGeneration) return { kind: 'none' };
    return parseE2eeKeyOffer(await SinchPushNativeModule.getE2eeKey(appId));
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] getE2eeKey failed; subscribing without a key', e);
    return { kind: 'none' };
  }
}

/**
 * Native saw an envelope it could not open (`unknown_kid` / `no_key`): re-send the key. A read, not a take: native ends
 * the request when the Subscribe that carried the key (or the withdraw) is confirmed, so a Subscribe that fails leaves it
 * armed for the next foreground or wake, and the hour guard cannot lose it.
 */
async function consumeE2eeResubscribe(): Promise<boolean> {
  try {
    return (await SinchPushNativeModule.consumeE2eeResubscribe()) === true;
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] consumeE2eeResubscribe failed', e);
    return false;
  }
}

/** Removes the mirrored credential. */
async function clearSharedReportSession(): Promise<void> {
  try {
    await SinchPushNativeModule.setSharedReportSession(null);
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] clearing the report credential failed', e);
    throw e;
  }
}

/** Drops every queued report; a failure is logged, never thrown. */
async function clearReportOutbox(): Promise<void> {
  try {
    await SinchPushNativeModule.clearReportOutbox();
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] clearing the report outbox failed', e);
  }
}

function cancelPendingDeviceInfoCheck(): void {
  if (_deviceInfoTimer) {
    clearTimeout(_deviceInfoTimer);
    _deviceInfoTimer = null;
  }
}

/**
 * Trailing debounce: a burst of `onDeviceInfoChanged` collapses into one
 * check. The check goes through `runExclusive`, so it waits for a Subscribe in
 * flight and then compares against what that Subscribe recorded - a change
 * that landed mid-flight therefore costs exactly one more Subscribe, and none
 * otherwise.
 */
function scheduleDeviceInfoCheck(): void {
  cancelPendingDeviceInfoCheck();
  _deviceInfoTimer = setTimeout(() => {
    _deviceInfoTimer = null;
    runExclusive(resubscribeIfChanged).catch((e) => {
      // eslint-disable-next-line no-console
      console.warn('[sinch] re-subscribe after device info change failed', e);
    });
  }, DEVICE_INFO_DEBOUNCE_MS);
}

/**
 * Runs `fn` after every earlier call has settled, so there is never more than
 * one Subscribe (or fingerprint write) in flight. A failure is returned to the
 * caller and does not poison the queue.
 */
function runExclusive<T>(fn: (nativeAuth: NativeAuthContext) => Promise<T>): Promise<T> {
  // A callback must never await a newer configure that is waiting for a queued logout.
  const nativeAuth = { generation: _authGeneration, configured: _sharedReportsConfigured };
  const result = _subscribeLock.then(() => fn(nativeAuth));
  _subscribeLock = result.catch(() => {});
  return result;
}

/** Native device info, or `null` (logged) - it must never block a Subscribe. */
async function fetchDeviceInfo(): Promise<DeviceInfo | null> {
  try {
    const info = await SinchPushNativeModule.getDeviceInfo();
    if (isDeviceInfo(info)) return info;
    // eslint-disable-next-line no-console
    console.warn('[sinch] getDeviceInfo returned an unusable value; subscribing without device info');
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] getDeviceInfo failed; subscribing without device info', e);
  }
  return null;
}

/**
 * One Subscribe with whatever device info native can give right now, then the
 * fingerprint of what was sent. With `onlyIfChanged` it is skipped when the
 * fingerprint equals the one the last successful Subscribe recorded. Callers
 * hold the queue (`runExclusive`).
 */
async function subscribeWith(
  nativeAuth: NativeAuthContext,
  pushRepository: PushRepository,
  token: string,
  accessToken: string,
  onlyIfChanged = false,
  e2eeResend = false,
): Promise<void> {
  const isCurrent = () => nativeAuth.generation === _authGeneration;
  if (!_config || !isCurrent()) return;
  const config = _config;
  const deviceTokenStorage = _deviceTokenStorage;
  const fingerprintStore = _fingerprintStore;
  const info = await fetchDeviceInfo();
  if (!isCurrent()) return;
  const offer = await fetchE2eeKey(nativeAuth, accessToken);
  if (!isCurrent()) return;
  // E17: a flagged re-send forces the Subscribe only when native has a key (or a withdraw) to send. With no offer
  // (keys unreadable before first unlock, a key store that is unavailable) it would carry nothing and nothing would
  // confirm it, so the flag stays armed and a later start, foreground or wake tries again.
  if (e2eeResend && offer.kind !== 'none') onlyIfChanged = false;
  const fingerprint = subscribeFingerprint(
    token,
    config.configID,
    info,
    offer.kind === 'key' ? offer.keyId : offer.kind === 'withdraw' ? 'withdraw' : undefined,
  );
  if (onlyIfChanged && (await readFingerprint(fingerprintStore)) === fingerprint) {
    return;
  }
  if (!isCurrent()) return;
  const deviceInfo: SubscribeDeviceInfo | undefined =
    offer.kind === 'none'
      ? info
        ? toSubscribeDeviceInfo(info)
        : undefined
      : {
          ...(info ? toSubscribeDeviceInfo(info) : {}),
          encryptionKey: offer.kind === 'key' ? offer.key : withdrawEncryptionKey(),
        };
  await pushRepository.sendDeviceToken(token, accessToken, config.configID, deviceInfo);
  if (!isCurrent()) return;
  await deviceTokenStorage.writeLastSent(token);
  if (!isCurrent()) return;
  // Only now - the Subscribe resolved - does native learn that the key is registered (pending ->
  // current) or that the withdraw went through (keys wiped). A failed Subscribe never gets here, so
  // the key stays pending and the next attempt resends the same one (K10). If native cannot record
  // it, the fingerprint is not written either: the next start sends the key again.
  let recordFingerprint = fingerprint;
  if (offer.kind === 'key') {
    if (!(await confirmE2ee(() => SinchPushNativeModule.confirmE2eeKey(offer.keyId)))) {
      return;
    }
  } else if (offer.kind === 'withdraw') {
    if (!(await confirmE2ee(() => SinchPushNativeModule.confirmE2eeWithdraw()))) {
      return;
    }
    // After a withdraw native offers no key: record the fingerprint of that state, so the install
    // does not Subscribe once more just because the withdraw marker is gone.
    recordFingerprint = subscribeFingerprint(token, config.configID, info);
  }
  if (!isCurrent()) return;
  try {
    await fingerprintStore.writeLastSubscribedFingerprint(recordFingerprint);
  } catch (e) {
    // The Subscribe succeeded; the worst a lost record costs is one more.
    // eslint-disable-next-line no-console
    console.warn('[sinch] recording the subscribe fingerprint failed', e);
  }
}

/** Runs a native confirm; `false` (logged) when it failed. */
async function confirmE2ee(confirm: () => Promise<void>): Promise<boolean> {
  try {
    await confirm();
    return true;
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] recording the E2EE key registration failed; it is sent again next time', e);
    return false;
  }
}

/** The recorded fingerprint, or `null` (logged) - an unreadable one reads as "changed". */
async function readFingerprint(fingerprintStore: FingerprintStore): Promise<string | null> {
  try {
    return await fingerprintStore.readLastSubscribedFingerprint();
  } catch (e) {
    // eslint-disable-next-line no-console
    console.warn('[sinch] reading the subscribe fingerprint failed; subscribing', e);
    return null;
  }
}

/**
 * Subscribes again if the token or any device fact differs from what the last
 * successful Subscribe carried. Needs an authenticated identity and a token;
 * with either missing there is nothing to subscribe on behalf of, and
 * `setIdentity` will. Callers hold the queue (`runExclusive`).
 */
async function resubscribeIfChanged(nativeAuth: NativeAuthContext, tokenOverride?: string): Promise<void> {
  const { generation } = nativeAuth;
  if (!_config || !_pushRepository || generation !== _authGeneration) return;
  const pushRepository = _pushRepository;
  const auth = _authDataSource ? await _authDataSource.currentAuthorization() : null;
  if (!auth || generation !== _authGeneration) return;
  const token = tokenOverride ?? (await getDeviceToken())?.token;
  if (!token || generation !== _authGeneration) return;
  // Native keeps the identity binding in memory: bind again on every start before asking for a key.
  await bindE2ee(nativeAuth, auth);
  if (generation !== _authGeneration) return;
  // `unknown_kid` / `no_key` on a push: re-send the Subscribe with the current key (E17), even
  // when nothing else changed.
  const resend = await consumeE2eeResubscribe();
  await subscribeWith(nativeAuth, pushRepository, token, auth.accessToken, true, resend);
}

/**
 * App came to the foreground: if native flagged an envelope it could not open, re-send the
 * Subscribe with the current key. Cheap when nothing is flagged (one native call). Callers hold
 * the queue (`runExclusive`).
 */
async function resubscribeIfE2eeFlagged(nativeAuth: NativeAuthContext): Promise<void> {
  const { generation } = nativeAuth;
  if (!_config || !_pushRepository || generation !== _authGeneration) return;
  const pushRepository = _pushRepository;
  // K10: the flag is consumed only once there is something to subscribe with; with no identity or token
  // it stays armed for the next foreground. A bind that changes the user wipes it on its own.
  const auth = _authDataSource ? await _authDataSource.currentAuthorization() : null;
  if (!auth || generation !== _authGeneration) return;
  const token = (await getDeviceToken())?.token;
  if (!token || generation !== _authGeneration) return;
  await bindE2ee(nativeAuth, auth);
  if (generation !== _authGeneration || !(await consumeE2eeResubscribe())) return;
  await subscribeWith(nativeAuth, pushRepository, token, auth.accessToken, true, true);
}

async function maybeResendDeviceToken(
  token: string,
  type: DeviceTokenType,
): Promise<void> {
  if (type !== defaultTokenType()) return;
  try {
    await runExclusive((nativeAuth) => resubscribeIfChanged(nativeAuth, token));
  } catch (e) {
    // Nothing is recorded on failure - we want to retry on the next token
    // event or next app start.
    // eslint-disable-next-line no-console
    console.warn('[sinch] auto resend device token failed', e);
  }
}
