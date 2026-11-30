# OTP (one-time password and approve requests)

Sinch Push can deliver a one-time password (code mode) or a "Confirm it is you" request (approve
mode) to the device. The SDK shows a full-screen screen, the user taps a button, and the answer
goes back to Sinch. This page is the RN integration guide. The native contract is in
[otp-native-contract.md](otp-native-contract.md).

## How it works (pull model)

An OTP push (or relay message) is only a **hint**: it carries the message id and nothing secret.
The server holds the request (mode, code and expiry). The SDK fetches it with
`ListPendingOtpRequests` and answers with `RespondOtp`. The device stores no OTP state: requests
live in memory only, and if the app dies before an answer is accepted, the request is still pending
on the server and is shown again.

| Trigger | What the SDK does |
|---|---|
| OTP push or relay message, app active | Lists that message id at once. |
| OTP push while the app is not active | Remembers its id; the next time the app becomes active it lists that id (filtered), whatever the throttle. The usual unfiltered list on app-active still follows the 30 s throttle. |
| Tap on an OTP notification | Same hint: lists that id. |
| App becomes active | Lists all pending requests, at most once per 30 s. |
| `initialize`, mounting `<SinchOtpModal />`, setting a handler | Lists all pending requests if nothing was listed yet. |
| `setIdentity` for another user | Lists all pending requests for the new user after the switch. |

A full list replaces what is open: a request the server no longer returns (answered on another
device) is removed (one `closed` event) and its screen closes; one past its `expiresAt` expires instead (one
`expired` event). A failed list logs one fixed warning and does not
retry in a loop; the next trigger lists again. Without a token nothing is listed.

## Integration

Pick one of two ways. Both need `initialize` and `setIdentity` first.

**1. SDK screen (default).** Mount `<SinchOtpModal />` once, at the app root, next to your
navigator:

```tsx
import { SinchOtpModal } from '@sinch/react-native-sinch-push';

export default function App() {
  return (
    <>
      <Root />
      <SinchOtpModal />
    </>
  );
}
```

It is a React Native `Modal` with `presentationStyle="fullScreen"`, drawn for iOS and Android. It
shows one request at a time, oldest first, with the appearance from `initialize`, the code (code
mode) and a countdown. Android Back cancels the request. The iOS screen closes through its buttons
or when the request is no longer pending.

**2. Your own UI.** Set a handler to receive and answer requests in your own screen:

```ts
import { setOtpHandler, respondToOtp } from '@sinch/react-native-sinch-push';

const unsubscribe = setOtpHandler(async (request) => {
  // request.mode is 'code' or 'approve'; request.code only in code mode
  const ok = await askUser(request);
  const primary = request.mode === 'code' ? 'CONFIRMED' : 'APPROVED';
  await respondToOtp(request.requestId, ok ? primary : 'CANCELLED');
});
```

`setOtpHandler(null)` (or calling the returned function) goes back to `<SinchOtpModal />`.

Custom handler: close your UI on `expired` (the time ran out on the device) and on `closed` (the request was
withdrawn: the server no longer lists it, or the user changed), both delivered through `onOtpEvent`.
Neither is sent for a request you answered.

> **Nothing is shown until a modal is mounted or a handler is set, and only while the app is
> active.** Fetched requests wait in memory meanwhile. If you do neither, OTP requests are never shown.

## Public API

| Export | What it does |
|---|---|
| `<SinchOtpModal onClose? onShown? />` | The SDK screen. Mount once. `onShown(requestId)` receives the id when the built-in screen shows a request. |
| `OtpAppearance` | Read-only settings for the built-in screen. Pass them as `initialize(config)`'s `config.otpAppearance`. |
| `setOtpHandler(handler \| null): () => void` | Custom handler. Remembered when called before `initialize`. It gets each fetched request (with `code`) once. |
| `respondToOtp(requestId, result): Promise<void>` | Answer a request. Rejects with an error code (below). |
| `getPendingOtpRequests(): Promise<OtpRequest[]>` | The pending requests the server returns now, minus ones answered here. Does not deliver them. `[]` before `initialize` or without a token. |
| `onOtpEvent(listener): Subscription` | Reports `request`, `expired`, `closed` and `result` during normal delivery. The retained `template` event is reserved for explicit lab lookups. Events omit the code and result value. |
| `clearOtpTemplateCache(): Promise<void>` | Empties the legacy template cache used by the lab. |

`OtpRequest` has `requestId` (equal to `messageId`), `messageId`, `mode`, optional `code`, and
`expiresAt` in Unix seconds. Current servers can include `templateHash`, a fingerprint. Legacy
versioned responses expose `templateId` and `templateVersion`. All template metadata is ignored
when showing and answering a request.

### `respondToOtp` error codes

Every rejection has a `code` (also exported as `OtpErrorCode`).

| Code | When |
|---|---|
| `E_OTP_UNKNOWN_REQUEST` | No such pending request, the SDK is not initialized, or the server answered `NOT_FOUND`. |
| `E_OTP_ALREADY_ANSWERED` | This request was answered already, here or (server outcome `ALREADY_ANSWERED`) on another device. |
| `E_OTP_INVALID_RESULT` | The value is not accepted: approve mode takes `APPROVED` or `CANCELLED`; code mode takes `CONFIRMED` or `CANCELLED` (the code text is rejected). Anything else (including `EXPIRED`) is rejected locally and the request stays open; the server answering `INVALID_ARGUMENT` gives the same code. |
| `E_OTP_EXPIRED` | The request expired locally (nothing is sent) or the server answered `EXPIRED`. |
| `E_OTP_REPORT_FAILED` | The answer could not be delivered: a permanent server error, the retries ran out at the request's expiry, or the identity changed meanwhile. |

The screen closes as soon as the user answers. The promise settles with the server's outcome:
`ACCEPTED` resolves; transient failures (unavailable, deadline, network, no token, ...) are retried in
memory with a 2 s backoff doubling to 30 s, and at once when the app becomes active, so the promise
can stay pending until the request's expiry. Do not answer again.

## Modes and result values

| Mode | Request has | User action | Result sent |
|---|---|---|---|
| `approve` | no code | primary | `APPROVED` |
| `approve` | no code | cancel | `CANCELLED` |
| `code` | 4 to 10 digits | primary | `CONFIRMED` (D11; never the code text) |
| `code` | 4 to 10 digits | cancel | `CANCELLED` |

The SDK never sends `EXPIRED` (D12): Sinch derives expiry from its own clock. The code itself is
never sent back, stored or logged: the user confirms it on the screen (D11).

## Customize the OTP screen

Set `otpAppearance` in the first argument to `initialize` at app startup. The SDK validates and
copies it, including button settings, for the current initialization. Pass it again on each launch,
including launches from a notification. Omit it to use the defaults. A custom OTP handler owns
its appearance.

```ts
import { initialize, type OtpAppearance } from '@sinch/react-native-sinch-push';

const otpAppearance: OtpAppearance = {
  title: 'Check your sign-in',
  description: 'Use this code or approve the request to continue.',
  logoUrl: 'https://assets.example.com/logo.png',
  backgroundColor: '#FFFFFF',
  primaryButton: { color: '#0B5FFF', style: 'filled' },
  cancelButton: { style: 'text' },
};

await initialize({ ...pushConfig, otpAppearance });
```

Each missing or invalid field uses its default. Text limits count UTF-16 units.

| Field | Accepted values | Default |
|---|---|---|
| `title` | Nonblank text up to 120 units | Verification |
| `description` | Subtitle up to 300 units. An empty string hides it. | Confirm it is you |
| `backgroundColor` | `#RRGGBB` or `#RRGGBBAA`. The rendered background is opaque. | `#FFFFFF` |
| `primaryButton` | Nonblank `text` up to 40 units, a hex `color`, and `style` of `filled`, `outlined` or `text` | Done for code, Approve for approve, `#0B5FFF`, filled |
| `cancelButton` | Same fields and values as `primaryButton` | Cancel, `#6B7280`, outlined |
| `logoUrl` and `imageUrl` | Absolute HTTPS URLs with a host and up to 2,048 units | Both omitted |

Pass strings from your app's translations to localize the title, subtitle and button labels.
Labels and colors leave the answer values unchanged. The SDK derives foreground colors from the
rendered colors for contrast.

The aspect-fit logo and illustration load independently. Each failed or missing asset leaves its
own slot empty and the buttons stay usable while assets load. The native loader allows up to three
HTTPS redirects and limits each asset to five seconds and 1 MiB. It sends no cookies or SDK
credentials. Use public raster images supported by the platform decoder.

Normal delivery reads the request with `ListPendingOtpRequests` and sends the answer with
`RespondOtp`. Presentation does not call a template endpoint or use the legacy cache.

## Expiry

`expiresAt` (unix seconds) comes from the server. The screen shows a countdown; at zero it closes,
`onOtpEvent` gets an `expired` event, the delivered notification is removed and nothing is sent. The
server also refuses late answers (`EXPIRED`).

## States per platform

| App state | iOS | Android |
|---|---|---|
| Foreground | No banner (the delegate answers "present nothing" for OTP, even if another library owns it). The modal or handler is the UI. | No notification. The modal or handler is the UI. |
| Background / killed | The system notification shows a generic title and body. Opening the app or tapping the notification triggers a pending request check. | For data-only pushes that reach the SDK service, the SDK posts a generic notification. FCM displays notification-plus-data pushes itself in the background and bypasses the SDK OTP callback. Opening the app triggers a pending request check. |
| Relay socket (opt-in) | The message is a hint; **never** shown as a local notification (the socket is foreground-only). | Notification only while the app is not visible. Every other relay message keeps the normal rule. |

The Android column describes SDK-managed delivery. Tapping a data-only notification posted by the SDK
can pass its request ID to the app. For notification-plus-data pushes, rely on the pending request check
on app activation. Host-managed FCM forwarding through
`SinchPushEmitter.onMessage` emits a generic push and does not route OTP hints.

After an answer, an expiry, or a request the server no longer returns, the SDK removes the
delivered notification for it. No Notification Service Extension or App Group is needed for OTP.
On Android the notification opens your launcher activity; there is no SDK activity in RN.

## Secrecy (D16)

The code and the result are never logged, never put in an `onOtpEvent` event, never written to
disk, and the SDK's own notification text is generic and carries neither. The code lives in memory
only, and travels only in the TLS response of `ListPendingOtpRequests`: the push has no code. Do not
log it in your handler either.

## Screen security (D31)

`<SinchOtpModal />` blocks screenshots and recording on Android (`FLAG_SECURE` on the activity and the modal's dialog window, restored after) and, on iOS, hides the code digits while the screen is captured and covers the app-switcher snapshot (a screenshot cannot be blocked). A custom `setOtpHandler` screen must protect itself. Details and a snippet: [README](../README.md#otp-screen-security).

## Identity changes

`removeIdentity`, and `setIdentity` for a different user, drop every OTP request, answer in flight
and timer in memory and close the screen, before the next user's token is minted and again after the
switch ends (whatever its outcome). A list or an answer that started for the previous user is dropped
when it comes back (an in-flight answer stops sending and rejects with `E_OTP_REPORT_FAILED`).
After `setIdentity` for a new user the SDK lists that user's pending requests. Signing in again as
the same user keeps them.

Calling `initialize` again closes the current OTP screen, retires the previous manager's requests
and answers, and replaces its appearance with the new configuration or the defaults. The
registered custom handler and OTP event listeners carry over.

While the credential changes, an in-memory OTP gate is closed: hints, foreground lists, `refresh` and
`getPendingOtpRequests` list nothing (the last returns `[]`), and `respondToOtp` rejects with
`E_OTP_UNKNOWN_REQUEST`. It reopens only when the switch or
removal succeeded, as the last step of that serialized transition (a `setIdentity` queued ahead of a
`removeIdentity` cannot reopen it); a failed one leaves it closed until the next successful `setIdentity`.
Open requests dropped by the switch emit `closed`, and the screen closes, only after the gate is closed
and they are forgotten, so neither a listener nor the screen's `onClose` can answer them.

## Transport and cold start

OTP calls (list, respond, template) need an `https` push URL. `http://` is accepted only when
`__DEV__` is true; otherwise OTP is disabled with one warning and these calls reject
(`OTP requires https`). OTP calls never follow a redirect: a redirected response rejects with
`OTP call was redirected`.

A tap on an OTP notification that cold-starts the app is read once through the native
`consumeLaunchOtpHint()`; the first list is then filtered by that message id. If the app is not active yet, the id is kept and listed
(filtered) on the next app-active.

## Testing

`__simulateOtp({ mode, code?, expiresInSeconds? })` shows an offline preview with a generated id
(`sim-...`) and your configured text and colors. Answering it emits a `result` event with status
`local_only`. It is available in debug builds (`__DEV__`). In release it returns `null`.

The example lab's **Fetch Template** action calls `__fetchOtpTemplate(templateId?)`. This debug-only
lookup uses the retained legacy cache and calls `GetOtpTemplate` on a miss. It reports
`fetched`, `cached`, `stale` or `default_used` through `onOtpEvent` with `requestId: 'lab'`.
**Clear cache** removes saved templates. Use a legacy lab backend to exercise this endpoint.
To test delivery, send an OTP through the local stack or a backend that supports List and Respond.
