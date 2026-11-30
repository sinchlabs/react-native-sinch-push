// Public OTP API surface (re-exported by src/index.tsx).

export { OtpManager } from './manager';
export type { OtpManagerDeps } from './manager';
export { OtpResultPolicy } from './resultPolicy';
export { normalizeTemplate, OtpTemplateStore } from './template';
export { DEFAULT_OTP_TEMPLATE } from './defaultTemplate';
export { getOtpPresenter, setOtpPresenter } from './presenter';
export { OtpErrorCode } from './types';
export type {
  OtpAction,
  OtpButtonStyle,
  OtpButtonTemplate,
  OtpEvent,
  OtpHandler,
  OtpMode,
  OtpPresentation,
  OtpPresenter,
  OtpAnswerStatus,
  OtpRequest,
  OtpResult,
  OtpTemplate,
  OtpTemplateOutcome,
} from './types';
