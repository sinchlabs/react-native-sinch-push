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
    data: message.data ?? {},
    source: message.source ?? defaultTokenType(),
  };
}

export function subscribeToPush(handler: (m: SinchPushMessage) => void): Subscription {
  const sub = emitter.addListener(EVENT_PUSH_RECEIVED, (m: any) => handler(normalizeMessage(m)));
  return { remove: () => sub.remove() };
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
