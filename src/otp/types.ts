// Public OTP types (OTP V1 pull model, CONTRACT §0, D5, D17, D23).
//
// The SDK fetches each OTP request from the server (`ListPendingOtpRequests`).
// The modal never sees result values: it answers with an action and the manager
// applies `OtpResultPolicy` (src/otp/resultPolicy.ts).

export type OtpMode = 'code' | 'approve';
export type OtpButtonStyle = 'filled' | 'outlined' | 'text';

/** `color` is `#RRGGBB` or `#RRGGBBAA`; an unknown `style` falls back to `filled` (D5). */
export interface OtpButtonTemplate {
  color: string;
  text: string;
  style: OtpButtonStyle;
}

/** Host-provided appearance for the built-in OTP screen. */
export interface OtpAppearance {
  readonly logoUrl?: string;
  readonly title?: string;
  /** An empty string hides the subtitle. */
  readonly description?: string;
  readonly imageUrl?: string;
  readonly backgroundColor?: string;
  readonly primaryButton?: Readonly<Partial<OtpButtonTemplate>>;
  readonly cancelButton?: Readonly<Partial<OtpButtonTemplate>>;
}

/** JSON form of `GetOtpTemplateResponse` (D5, golden `testdata/otp/template.v1.json`). */
export interface OtpTemplate {
  templateId: string;
  version: number;
  backgroundColor: string;
  title: string;
  subtitle?: string;
  imageUrl?: string;
  primaryButton: OtpButtonTemplate;
  cancelButton: OtpButtonTemplate;
}

export interface OtpRequest {
  /** Equals `messageId` (D2). */
  requestId: string;
  /** The server's message id. */
  messageId: string;
  mode: OtpMode;
  /** Code mode only. Memory only; never logged, never put in an event (D16). */
  code?: string;
  /** Legacy template id from a versioned server request or local simulation. */
  templateId?: string;
  /** Legacy server template version. */
  templateVersion?: number;
  /** Server appearance fingerprint. It does not affect presentation or responses. */
  templateHash?: string;
  /** Unix seconds, non-optional (D23). */
  expiresAt: number;
}

/** Approve: `APPROVED` / `CANCELLED`; code: `CONFIRMED` / `CANCELLED`, never the code text (D11). Never `EXPIRED` (D12). */
export type OtpResult = 'APPROVED' | 'CONFIRMED' | 'CANCELLED';

export type OtpHandler = (request: OtpRequest) => void | Promise<void>;

export type OtpTemplateOutcome = 'fetched' | 'cached' | 'stale' | 'default_used';

/** How an answer ended: the server's outcome, `rejected` (it refused the value or id), `failed`, or a local simulation. */
export type OtpAnswerStatus =
  | 'accepted'
  | 'already_answered'
  | 'expired'
  | 'rejected'
  | 'failed'
  | 'local_only';

/** Diagnostics for the example app and QA. Never carries `code` or the result value (D16). */
export type OtpEvent =
  | { type: 'request'; request: Omit<OtpRequest, 'code'> }
  | {
      type: 'template';
      requestId: string;
      outcome: OtpTemplateOutcome;
      templateId?: string;
      version?: number;
      error?: string;
    }
  | { type: 'expired'; requestId: string }
  /** An open request was withdrawn (the server no longer lists it) or the identity changed: close your UI. */
  | { type: 'closed'; requestId: string }
  | {
      type: 'result';
      requestId: string;
      mode: OtpMode;
      /** Which answer the user gave; not the value (D16). */
      action: OtpAction;
      status: OtpAnswerStatus;
      error?: string;
    };

/** What the user did on the SDK screen; the manager maps it to an `OtpResult`. */
export type OtpAction = 'primary' | 'cancel';

/** What the modal shows: one request at a time, oldest first. */
export interface OtpPresentation {
  request: OtpRequest;
  template: OtpTemplate;
  logoUrl?: string;
  templateOutcome?: OtpTemplateOutcome;
}

/**
 * The seam between the manager and `<SinchOtpModal />`. Subscribing opens the
 * delivery gate: requests reach the screen only once a modal is mounted
 * or a handler is set. The listener is called at once with the current value.
 */
export interface OtpPresenter {
  subscribe(listener: (presentation: OtpPresentation | null) => void): () => void;
  /** Applies OtpResultPolicy and answers the server; rejects with an `E_OTP_*` code. */
  answer(requestId: string, action: OtpAction): Promise<void>;
}

/** Error codes of `respondToOtp` (D23). */
export const OtpErrorCode = {
  unknownRequest: 'E_OTP_UNKNOWN_REQUEST',
  alreadyAnswered: 'E_OTP_ALREADY_ANSWERED',
  invalidResult: 'E_OTP_INVALID_RESULT',
  expired: 'E_OTP_EXPIRED',
  reportFailed: 'E_OTP_REPORT_FAILED',
} as const;
export type OtpErrorCode = (typeof OtpErrorCode)[keyof typeof OtpErrorCode];
