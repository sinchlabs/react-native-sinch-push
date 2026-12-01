// Event bus for the native `SinchPush` bridge. Extracted from `src/index.tsx`
// so that `src/api/inAppMessage.ts` can subscribe without forming a circular
// import through `src/index.tsx` (which imports `onInAppMessageHandler`).
//
// The native side emits:
//   'SinchPush:onTokenReceived'  -> { token: string, type: 'apns' | 'fcm' }
//   'SinchPush:onPushReceived'   -> { data: Record<string, string>, source, title?, body?, identity? }
//   'SinchPush:onDeviceInfoChanged' -> { backgroundService?: string } (Android only, RN-043; the
//                                      payload is informational, the listener re-reads getDeviceInfo())
//   'SinchPush:onReportQueued'   -> {} (a provider push was queued in the report outbox)
//   'SinchPush:onOtpHint'        -> { messageId: string } (an OTP push or tap; a hint only, docs/otp-native-contract.md)
//   'SinchPushBackgroundWake'    -> { wakeId: string } (iOS: didReceiveRemoteNotification queued a
//                                   DELIVERED report and is holding its completion handler; answer
//                                   with `completeBackgroundWake(wakeId, sent)`)

import { NativeEventEmitter, NativeModules, Platform } from 'react-native';
import type { Spec } from '../NativeSinchPush';
import type { DeviceToken, SinchPushMessage, Subscription } from '../types';
import { stripSealedKeys } from './e2eeGuard';

const LINKING_ERROR =
  `The package 'react-native-sinch-push' doesn't seem to be linked. Make sure: \n\n` +
  Platform.select({ ios: "- You have run 'pod install'\n", default: '' }) +
  '- You rebuilt the app after installing the package\n' +
  '- You are not using Expo Go\n';

const isTurboModuleEnabled = (global as any).__turboModuleProxy != null;

const resolvedModule: Spec | undefined = isTurboModuleEnabled
  ? require('../NativeSinchPush').default
  : NativeModules.SinchPush;

if (resolvedModule == null) {
  throw new Error(LINKING_ERROR);
}

const SinchPushNativeModule: Spec = resolvedModule;

export const nativeSetOtpScreenSecure = (secure: boolean, viewTag: number): Promise<boolean> =>
  SinchPushNativeModule.setOtpScreenSecure(secure, viewTag);

let otpMediaRequestId = 0;

export function requestOtpMedia(url: string): { result: Promise<string | null>; cancel(): void } {
  const requestId = String(++otpMediaRequestId);
  let pending = true;
  let started = false;
  const result = Promise.resolve().then(() => {
    if (!pending) return null;
    started = true;
    return SinchPushNativeModule.loadOtpMedia(url, requestId);
  }).finally(() => {
    pending = false;
  });
  return {
    result,
    cancel: () => {
      if (!pending) return;
      pending = false;
      if (started) SinchPushNativeModule.cancelOtpMedia(requestId);
    },
  };
}

export const EVENT_PUSH_RECEIVED = 'SinchPush:onPushReceived';
export const EVENT_TOKEN_RECEIVED = 'SinchPush:onTokenReceived';
export const EVENT_DEVICE_INFO_CHANGED = 'SinchPush:onDeviceInfoChanged';
export const EVENT_REPORT_QUEUED = 'SinchPush:onReportQueued';
export const EVENT_OTP_HINT = 'SinchPush:onOtpHint';
export const EVENT_OTP_SCREEN_CAPTURED = 'SinchPush:onOtpScreenCaptured';
export const EVENT_BACKGROUND_WAKE = 'SinchPushBackgroundWake';

const emitter = new NativeEventEmitter(
  SinchPushNativeModule as unknown as ConstructorParameters<typeof NativeEventEmitter>[0],
);

const defaultTokenType = (): DeviceToken['type'] =>
  Platform.OS === 'ios' ? 'apns' : 'fcm';

function normalizeMessage(message: any): SinchPushMessage {
  return {
    ...message,
    // S8: native strips the sealed-push keys; this drops any that slipped through.
    data: stripSealedKeys(message.data ?? {}),
    source: message.source ?? defaultTokenType(),
  };
}

// H19 (tapped messages): one standing native listener for `SinchPush:onPushReceived`, installed with the first
// subscriber and kept for the JS lifetime. Native tells JS to stop only when the module has no listener of any event at
// all (`stopObserving`), which the SDK's own listeners never allow, so a host that unmounts its push handler would
// otherwise lose a tap that arrives later. Here a message with `tapped: true` that arrives while no push handler is
// subscribed is held and handed, oldest first, to the next push handler; once handed it is gone.
// Native keeps its own buffer for "before JS exists" (a cold-start tap, until the first listener below is added).

/** Held taps, oldest dropped first. A user taps a handful of notifications while no handler is mounted. */
export const HELD_TAPS_CAPACITY = 20;

type PushSubscriber = {
  handler: (m: SinchPushMessage) => void;
  /** `false` for a handler that filters taps out (the in-app message handler): it neither counts nor takes held taps. */
  takesTaps: boolean;
};

const pushSubscribers = new Set<PushSubscriber>();
const heldTaps: SinchPushMessage[] = [];
let heldTapScope = 0;
let heldTapPauses = 0;
let tapDiscards = 0;
let drainingHeldTaps = false;
let pushHub: { remove: () => void } | null = null;

function onNativePush(raw: any): void {
  const message = normalizeMessage(raw);
  if (message.tapped === true) {
    if (tapDiscards > 0) return;
    const canDeliver = heldTapPauses === 0 && [...pushSubscribers].some((s) => s.takesTaps);
    if (!canDeliver || drainingHeldTaps) {
      heldTaps.push(message);
      if (heldTaps.length > HELD_TAPS_CAPACITY) heldTaps.shift();
      if (heldTapPauses > 0 || drainingHeldTaps) return;
    }
  }
  for (const s of [...pushSubscribers]) s.handler(message);
}

/**
 * `takesTaps: false` is for a handler that does not act on a tap (`onInAppMessageHandler`): taps held for "the next push
 * handler" are not given to it, and it does not stop them being held.
 */
export function subscribeToPush(
  handler: (m: SinchPushMessage) => void,
  options?: { takesTaps?: boolean },
): Subscription {
  pushHub ??= emitter.addListener(EVENT_PUSH_RECEIVED, onNativePush);
  const entry: PushSubscriber = { handler, takesTaps: options?.takesTaps !== false };
  pushSubscribers.add(entry);
  drainHeldTaps(entry);
  return { remove: () => void pushSubscribers.delete(entry) };
}

function drainHeldTaps(entry: PushSubscriber): void {
  if (!entry.takesTaps || heldTapPauses > 0 || tapDiscards > 0 || drainingHeldTaps) return;
  const scope = heldTapScope;
  drainingHeldTaps = true;
  try {
    // Remove only the tap being delivered. A reentrant identity check can pause
    // here and resume with the rest of the queue if the owner stays the same.
    let subscriber: PushSubscriber | undefined = entry;
    while (scope === heldTapScope && heldTapPauses === 0 && heldTaps.length > 0) {
      if (!pushSubscribers.has(subscriber)) {
        subscriber = [...pushSubscribers].find((s) => s.takesTaps);
        if (!subscriber) break;
      }
      const message = heldTaps.shift()!;
      try {
        subscriber.handler(message);
      } catch (e) {
        // eslint-disable-next-line no-console
        console.warn('[sinch] push handler threw for a held tap', e);
      }
    }
  } finally {
    drainingHeldTaps = false;
  }
}

/** Delay replay until the identity operation has checked which owner is active. */
export function pauseHeldTaps(): () => void {
  heldTapPauses++;
  return () => {
    if (--heldTapPauses !== 0 || heldTaps.length === 0) return;
    const subscriber = [...pushSubscribers].find((s) => s.takesTaps);
    if (subscriber) drainHeldTaps(subscriber);
  };
}

/** Credential scope or owner changed. The previous user's decrypted content is no longer deliverable. */
function dropHeldTaps(): void {
  heldTapScope++;
  heldTaps.splice(0);
}

/** Discard taps received while different owners or configurations can still be active natively. */
export function discardTaps(): () => void {
  dropHeldTaps();
  tapDiscards++;
  return () => { tapDiscards--; };
}

export function subscribeToToken(handler: (t: DeviceToken) => void): Subscription {
  const sub = emitter.addListener(EVENT_TOKEN_RECEIVED, (t: DeviceToken) => handler(t));
  return { remove: () => sub.remove() };
}

export function subscribeToDeviceInfoChanged(handler: () => void): Subscription {
  const sub = emitter.addListener(EVENT_DEVICE_INFO_CHANGED, () => handler());
  return { remove: () => sub.remove() };
}

export function subscribeToReportQueued(handler: () => void): Subscription {
  const sub = emitter.addListener(EVENT_REPORT_QUEUED, () => handler());
  return { remove: () => sub.remove() };
}

export function subscribeToBackgroundWake(handler: (wakeId: string) => void): Subscription {
  const sub = emitter.addListener(EVENT_BACKGROUND_WAKE, (e: { wakeId?: unknown } | null) => {
    if (typeof e?.wakeId === 'string' && e.wakeId) handler(e.wakeId);
  });
  return { remove: () => sub.remove() };
}

export function subscribeToOtpHint(handler: (messageId: string) => void): Subscription {
  const sub = emitter.addListener(EVENT_OTP_HINT, (e: { messageId?: unknown } | null) => {
    if (typeof e?.messageId === 'string' && e.messageId) handler(e.messageId);
  });
  return { remove: () => sub.remove() };
}

/** iOS: `UIScreen.isCaptured` changed while the OTP screen is secured (recording, mirroring). */
export function subscribeToOtpScreenCaptured(handler: (captured: boolean) => void): Subscription {
  const sub = emitter.addListener(EVENT_OTP_SCREEN_CAPTURED, (e: { captured?: unknown } | null) => {
    handler(e?.captured === true);
  });
  return { remove: () => sub.remove() };
}
