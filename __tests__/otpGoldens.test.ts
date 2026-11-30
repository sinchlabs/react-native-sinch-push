// The official OTP template golden from sinch-push-relay (pinned in proto-sources.json,
// copied into proto-testdata/otp/ by `npm run proto:fetch`) against the built-in template.

import { DEFAULT_OTP_TEMPLATE } from '../src/otp/defaultTemplate';
import { normalizeTemplate } from '../src/otp/template';
import { templateGolden } from './otpGoldenFiles';

describe('OTP template golden', () => {
  const golden = templateGolden();
  it('equals DEFAULT_OTP_TEMPLATE', () => {
    expect(golden).toEqual(DEFAULT_OTP_TEMPLATE);
  });
  it('normalises to itself', () => {
    expect(normalizeTemplate(golden)).toEqual(golden);
  });
});
