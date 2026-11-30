// The ONE place that decides what string a user action becomes (CONTRACT D11)
// and which strings may be sent (D10). Never logs the result (D16).

import { encodeUtf8 } from '../textEncoding';
import { OtpErrorCode, type OtpAction, type OtpRequest } from './types';

export const OTP_RESULT_MAX_BYTES = 1024;

export function otpError(code: OtpErrorCode, message: string): Error & { code: OtpErrorCode } {
  return Object.assign(new Error(message), { code });
}

export const OtpResultPolicy = {
  /** Primary is `APPROVED` (approve) or `CONFIRMED` (code, never the code text: D11). */
  resultFor(action: OtpAction, request: Pick<OtpRequest, 'mode'>): string {
    if (action === 'cancel') return 'CANCELLED';
    if (request.mode === 'approve') return 'APPROVED';
    return 'CONFIRMED';
  },

  /**
   * What `respondToOtp` accepts (S9): `CANCELLED`, or the one primary value of the
   * request (`APPROVED` in approve mode, `CONFIRMED` in code mode). Never `EXPIRED`;
   * the code text is rejected (D11).
   */
  acceptsResult(request: Pick<OtpRequest, 'mode'>, result: unknown): boolean {
    if (typeof result !== 'string') return false;
    if (result === 'CANCELLED') return true;
    return result === OtpResultPolicy.resultFor('primary', request);
  },

  /** 1..1024 UTF-8 bytes, no NUL (D10); throws `E_OTP_INVALID_RESULT`. Never truncates. */
  validateResult(result: unknown): void {
    if (typeof result !== 'string' || result.length === 0) {
      throw otpError(OtpErrorCode.invalidResult, 'OTP result must be a non-empty string');
    }
    if (result.indexOf('\u0000') !== -1) {
      throw otpError(OtpErrorCode.invalidResult, 'OTP result must not contain NUL');
    }
    if (encodeUtf8(result).length > OTP_RESULT_MAX_BYTES) {
      throw otpError(
        OtpErrorCode.invalidResult,
        `OTP result must be at most ${OTP_RESULT_MAX_BYTES} UTF-8 bytes`,
      );
    }
  },
};
