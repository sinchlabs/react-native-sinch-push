import { OtpResultPolicy } from '../src/otp/resultPolicy';

describe('OtpResultPolicy.resultFor', () => {
  it('cancel is CANCELLED in both modes', () => {
    expect(OtpResultPolicy.resultFor('cancel', { mode: 'approve' })).toBe('CANCELLED');
    expect(OtpResultPolicy.resultFor('cancel', { mode: 'code', code: '123456' })).toBe('CANCELLED');
  });
  it('primary approve is APPROVED', () => {
    expect(OtpResultPolicy.resultFor('primary', { mode: 'approve' })).toBe('APPROVED');
  });
  it('primary code is CONFIRMED, never the code text (D11)', () => {
    expect(OtpResultPolicy.resultFor('primary', { mode: 'code', code: '482913' })).toBe('CONFIRMED');
  });
});

describe('OtpResultPolicy.validateResult (D10)', () => {
  const code = (fn: () => void) => {
    try {
      fn();
    } catch (e: any) {
      return e.code;
    }
    return undefined;
  };
  it('accepts 1..1024 UTF-8 bytes', () => {
    expect(() => OtpResultPolicy.validateResult('a')).not.toThrow();
    expect(() => OtpResultPolicy.validateResult('a'.repeat(1024))).not.toThrow();
    expect(() => OtpResultPolicy.validateResult('é'.repeat(512))).not.toThrow(); // 1024 bytes
  });
  it('rejects empty, too long (bytes, not chars), NUL and non-strings', () => {
    expect(code(() => OtpResultPolicy.validateResult(''))).toBe('E_OTP_INVALID_RESULT');
    expect(code(() => OtpResultPolicy.validateResult('a'.repeat(1025)))).toBe('E_OTP_INVALID_RESULT');
    expect(code(() => OtpResultPolicy.validateResult('é'.repeat(513)))).toBe('E_OTP_INVALID_RESULT');
    expect(code(() => OtpResultPolicy.validateResult('a\u0000b'))).toBe('E_OTP_INVALID_RESULT');
    expect(code(() => OtpResultPolicy.validateResult(5 as any))).toBe('E_OTP_INVALID_RESULT');
  });
});

describe('OtpResultPolicy.acceptsResult (S9)', () => {
  const approve = { mode: 'approve' as const };
  const codeReq = { mode: 'code' as const, code: '482913' };
  it('approve accepts APPROVED and CANCELLED only', () => {
    expect(OtpResultPolicy.acceptsResult(approve, 'APPROVED')).toBe(true);
    expect(OtpResultPolicy.acceptsResult(approve, 'CANCELLED')).toBe(true);
    expect(OtpResultPolicy.acceptsResult(approve, '482913')).toBe(false);
    expect(OtpResultPolicy.acceptsResult(approve, 'EXPIRED')).toBe(false);
    expect(OtpResultPolicy.acceptsResult(approve, 'CONFIRMED')).toBe(false);
  });
  it('code accepts CONFIRMED and CANCELLED only; the code text is rejected (D11)', () => {
    expect(OtpResultPolicy.acceptsResult(codeReq, 'CONFIRMED')).toBe(true);
    expect(OtpResultPolicy.acceptsResult(codeReq, '482913')).toBe(false);
    expect(OtpResultPolicy.acceptsResult(codeReq, 'CANCELLED')).toBe(true);
    expect(OtpResultPolicy.acceptsResult(codeReq, 'APPROVED')).toBe(false);
    expect(OtpResultPolicy.acceptsResult(codeReq, '000000')).toBe(false);
    expect(OtpResultPolicy.acceptsResult(codeReq, 'EXPIRED')).toBe(false);
  });
  it('non-strings are not accepted', () => {
    expect(OtpResultPolicy.acceptsResult(approve, 5)).toBe(false);
    expect(OtpResultPolicy.acceptsResult(codeReq, null)).toBe(false);
  });
});
