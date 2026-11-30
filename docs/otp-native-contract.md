# OTP V1: native contract of the RN package

Interface between the JS OTP manager (`src/otp/`) and the native iOS and Android code. The SDK uses a pull model. See `src/otp/types.ts` for the JavaScript types.

An OTP push or relay message is only a **hint**. Native keeps no OTP state: JS fetches the
requests from the server (`SdkService.ListPendingOtpRequests`) and answers with
`SdkService.RespondOtp`. Native only wakes JS, hides the foreground banner, and removes delivered
notifications.

## 1. Hint

An OTP push or relay message carries `sinch.push.kind=otp` and `sinch.push.message_id` (plus
`sinch.push.subscriber_id`, `owner=sinch`, a generic title and body). It carries no code, mode,
template or expiry. Native does not parse anything else.

Native treats a message as OTP only after the full envelope checks out: `owner=sinch`, a non-empty
`sinch.push.subscriber_id`, `sinch.push.kind=otp` and a non-empty `sinch.push.message_id`. An
unverified `kind=otp` message at most emits a hint (a scoped list) and gets no OTP presentation,
dedupe, banner suppression or delivery report.

Event `SinchPush:onOtpHint`, body `{ "messageId": "<id>" }`, emitted when

- an OTP push or relay message arrives (any app state where JS runs), and
- the user taps an OTP notification.

It is not buffered: with no JS listener it is dropped, and JS lists the pending requests on the next
`AppState` `active` anyway. Duplicates are possible (socket and provider copy, tap after arrival);
JS tolerates them.

## 2. Native methods (spec `src/NativeSinchPush.ts`)

| Method | Meaning |
|---|---|
| `dismissOtpNotification(requestId)` | Removes the delivered notification(s) of that message id. An unknown id resolves. |
| `consumeLaunchOtpHint()` | Once: the OTP message id of the notification tap that cold-started the app (before JS listened), else `null`. JS lists that id first. |
| `getOtpTemplateCache()` / `setOtpTemplateCache(json \| null)` | An opaque blob JS owns. Lab templates are scoped by push endpoint and project, then keyed by template id and version. Native never parses it. |
| `loadOtpMedia(url, requestId)` | Loads a public HTTPS logo or illustration through a dedicated native client. Returns a bounded raster data URI or `null`. Checks each redirect before following it. |
| `cancelOtpMedia(requestId)` | Cancels the matching media load when a slot unmounts or a presentation is replaced. |
| `setOtpScreenSecure(secure, viewTag)` | Screen-capture blocking while the OTP screen is shown (CONTRACT D31): Android `FLAG_SECURE` on the activity and the Modal's window; iOS covers the app-switcher snapshot. Resolves with "the screen is captured now" (iOS `UIScreen.isCaptured`; always false on Android). |

Android `dismissOtpNotification` also calls `NotificationManager.cancel(messageId, 0)`, which removes
the notification FCM rendered itself; that needs sinch-push to set FCM `android.notification.tag =
message_id`. On start native deletes the legacy OTP request, ledger and outbox files of the previous
OTP build and keeps the template cache.

Event `SinchPush:onOtpScreenCaptured` `{ "captured": boolean }` (iOS): `isCaptured` changed while the
screen is secured.

## 3. Display and confinement

- Foreground OTP push: no banner (iOS presents `None` for OTP even when another library owns the
  delegate; Android posts nothing). The modal or the handler is the UI.
- Android posts a generic notification only while the app is not visible. On the relay socket the
  same rule applies per message; every other relay message keeps `whenUnhandled`. iOS never posts a
  local notification for an OTP socket message.
- An OTP payload never reaches the generic push or socket events (`SinchPush:onPushReceived`, the
  socket handler).
- The OTP manager never calls `setSocketHandlerRegistered` (a global flag that would silence every
  relay notification).
- A tap opens the host app (there is no SDK activity or view controller in RN) and emits the hint.

## 4. Removed, and why

The first V1 design kept OTP requests, a handled ledger, a result outbox and (iOS) a Notification
Service Extension store on the device, and most security-review findings came from that state: the
code sat in clear on disk and every identity switch had to purge it. In the pull model the server
holds the only copy (CONTRACT P1, P2, P6), so these are gone: `getPendingOtpRequests`,
`markOtpRequestHandled`, the four `*OtpResultOutbox` methods, the event `SinchPush:onOtpRequest`,
the push parser and its goldens, the iOS App Group OTP store, and the `ReportEvents` `OTP_RESULT`
path (`ReportedEvent.result` no longer exists). Results go to `RespondOtp`, not through the relay.
