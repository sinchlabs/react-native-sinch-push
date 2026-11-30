// Built-in template: the golden of part 1 §1.2 (also `__tests__/fixtures/otp/template.v1.json`).
// Used per field when a fetched template has an invalid field, and whole when
// there is neither a cache entry nor a network (outcome `default_used`).

import type { OtpTemplate } from './types';

export const DEFAULT_OTP_TEMPLATE_ID = 'default';

export const DEFAULT_OTP_TEMPLATE: OtpTemplate = Object.freeze({
  templateId: DEFAULT_OTP_TEMPLATE_ID,
  version: 1,
  backgroundColor: '#FFFFFF',
  title: 'Verification',
  subtitle: 'Confirm it is you',
  imageUrl: '',
  primaryButton: Object.freeze({ color: '#0B5FFF', text: 'Confirm', style: 'filled' as const }),
  cancelButton: Object.freeze({ color: '#6B7280', text: 'Cancel', style: 'outlined' as const }),
}) as OtpTemplate;
