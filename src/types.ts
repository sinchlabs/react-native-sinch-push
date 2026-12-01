import type { OtpAppearance } from './otp/types';

export type DeviceTokenType = 'apns' | 'fcm';

export interface DeviceToken {
  token: string;
  type: DeviceTokenType;
}

export type SinchEnv = 'eu1' | 'us1' | 'custom';

export interface SinchPushConfig {
  projectID: string;
  clientID: string;
  configID: string;
  env: SinchEnv;
  customPushApiUrl?: string;
  customChatApiUrl?: string;
  enableLogging?: boolean;
  autoRegisterForToken?: boolean;
  /** Appearance of the built-in OTP screen, copied at initialization. */
  readonly otpAppearance?: OtpAppearance;
  /**
   * iOS only. Setting `appGroup` turns on the Notification Service Extension
   * support: native mirrors the minimal report credential
   * (`{ accessToken, reportBaseURL, userId, appId }`, never the HMAC secret) into
   * the App Group container so the extension can report a push as delivered
   * before the app runs. The group must be the one on both the app and the
   * extension target. Without it the SDK still uploads reports from a
   * background wake with a background URLSession, using app-private storage.
   * Ignored on Android.
   */
  ios?: {
    /** e.g. `group.com.example.app`. */
    appGroup?: string;
    /**
     * E2EE (default false). Declare `true` only when the host's Notification Service Extension
     * calls `SinchPushNotificationExtension.didReceive(_:appGroup:contentHandler:)` and keeps the
     * returned `Session`: the extension is what can open a sealed push in the background. Without
     * it (and below iOS 17, which has no stock HPKE) this install registers no encryption key, so
     * the server never seals a push to it. Needs `appGroup`.
     */
    e2eeExtension?: boolean;
    /**
     * E2EE without a Notification Service Extension (default false, iOS 17+). Declare `true` when the host cannot ship an
     * extension. The SDK registers an encryption key that lives in the app's own container (no `appGroup` needed), so
     * sinch-push seals the content. Nothing opens the envelope before the notification shows, so the lock screen and the
     * banner carry the generic fallback text until the app next opens. The app opens it when the user taps the
     * notification (the content then reaches JS as a push message with `tapped: true`, also when the tap started the app: it waits for the
     * first push listener), in the background wakes it gets, and every time it comes to
     * the foreground, when it also replaces the fallback notifications still in the notification centre with the real text.
     * From then on the notification centre, the lock screen included, shows the real text, unless the user chose "Show
     * Previews: When Unlocked" (or "Never") in the system notification settings. Trade-off: readable notifications before
     * the app opens need the extension (`e2eeExtension`).
     *
     * With `e2eeExtension` (and an `appGroup`) set too, the extension mode wins. Switching between the two keeps the same
     * key (it moves between the containers); dropping both withdraws it, as dropping `e2eeExtension` does.
     */
    e2eeWithoutExtension?: boolean;
  };
  socket?: {
    /**
     * Persisted relay switch; the relay is off by default, so pass `true` to
     * opt in (on Android also set the gradle property `SinchPush_relay=true`).
     * Omitted preserves the stored value (default false), so an app that
     * enabled the relay before upgrading to 1.1.0 stays on until it passes
     * `false`. While off, socket starts reject with E_RELAY_DISABLED.
     *
     * On Android without `SinchPush_relay=true` the relay is not built in:
     * `isRelayEnabled()` reads `false` even after `true` is passed here.
     */
    enabled?: boolean;
    /**
     * Relay URL; overrides the region. Without it, env 'custom' derives the relay from
     * `customPushApiUrl` when that is a known Sinch push host, and has the relay disabled otherwise.
     */
    customWsUrl?: string;
    allowInsecureWs?: boolean;
  };
}

export interface SignedIdentity {
  userID: string;
  signedUserID: string;
}

export interface SinchPushMessage {
  identity?: string;
  data: Record<string, string>;
  title?: string;
  body?: string;
  source: DeviceTokenType;
  /**
   * E2EE (n6): the same message id again, now decrypted after a fetch hint showed the fallback
   * text. Replace by id; never a new message.
   */
  update?: boolean;
  /**
   * iOS, E2EE without a notification service extension (`ios.e2eeWithoutExtension`): `true` on the message delivered
   * because the user tapped the notification, the only moment the app opens that content (the sweep and the wakes route
   * nothing to JS). It is not a receipt: a sealed push received in the foreground arrives as its own message (the same
   * `data['sinch.push.message_id']`) and, once tapped, again with `tapped: true`. A tap on a hint first delivers the
   * fallback with `tapped: true`, and the fetched content follows as an `update` that also carries `tapped: true`. A tap on
   * a sealed push that opens inline carries the opened content at once. A host that already holds the message for that id
   * replaces or ignores it, and routes to the screen the tap meant. A tap that starts the app is kept natively until the
   * first push handler is added. A tap that arrives while no push handler is subscribed (the host unmounted it) is held
   * (20, oldest dropped first) and delivered once, in order, to the next `onPushReceiveHandler`; it is not replayed to later
   * ones, and `onInAppMessageHandler` neither takes it nor stops it being held. Absent on every other message.
   */
  tapped?: boolean;
}

export interface Subscription {
  remove(): void;
}

/**
 * A single choice/action attached to a choice, card or carousel message.
 *
 * The proto `Choice` is itself a `oneof` over text/url/call/location. We
 * flatten it the same way the Swift SDK's `createChoicesArray` does
 * (`MessageDataSource.swift:663`): `title` is the human-readable label and
 * `value` is the actionable payload (postback data, URL, or phone number).
 */
export interface InAppMessageChoice {
  title: string;
  value?: string;
}

export interface InAppMessageCard {
  title: string;
  description?: string;
  choices: InAppMessageChoice[];
  url: string;
}

/**
 * A decoded in-app message. Mirrors the six cases the Swift
 * `InAppMessageController.parseMessage` switch handles.
 */
export type InAppMessage =
  | { kind: 'text'; text: string }
  | { kind: 'media'; url: string }
  | {
      kind: 'location';
      title?: string;
      label?: string;
      latitude: number;
      longitude: number;
    }
  | { kind: 'choice'; text: string; choices: InAppMessageChoice[] }
  | {
      kind: 'card';
      title: string;
      description?: string;
      choices: InAppMessageChoice[];
      url: string;
    }
  | {
      kind: 'carousel';
      cards: InAppMessageCard[];
      choices: InAppMessageChoice[];
    };

export type PushReceiveHandler = (message: SinchPushMessage) => void;

export type InAppMessageHandler = (message: InAppMessage) => void;

export type TokenReceiveHandler = (token: DeviceToken) => void;

/** `Subscribe.background_service` / `Hello.background_service` (SB-60), by name. */
export type BackgroundServiceName =
  | 'UNSUPPORTED'
  | 'DISABLED'
  | 'ENABLED_RUNNING'
  | 'ENABLED_NOT_RUNNING'
  | 'RELAY_DISABLED'; // the relay is off in the SDK (SB-66)

/**
 * What native reports about this install: the same facts the relay is told in
 * `Hello` (SB-59) and the push API in `Subscribe`.
 */
export interface DeviceInfo {
  /** The per-install id. */
  installationId: string;
  platform: 'ios' | 'android';
  osVersion: string;
  /** `"<sdk-name>/<version>"`. */
  sdkVersion: string;
  /** iOS bundle identifier / Android applicationId. */
  bundleId: string;
  backgroundService: BackgroundServiceName;
}
