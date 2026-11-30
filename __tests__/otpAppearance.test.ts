import fixture from './fixtures/otp/appearance.v1.json';
import { appearanceTemplate, normalizeOtpMediaUrl, snapshotOtpAppearance } from '../src/otp/appearance';
import { buildOtpViewModel, composite, contrastRatio, parseColor } from '../src/otp/otpViewModel';
import type { OtpMode } from '../src/otp/types';

function presentation(raw: unknown, mode: OtpMode, locale = 'en') {
  const snapshot = snapshotOtpAppearance(raw);
  return {
    request: { requestId: 'r', messageId: 'r', mode, expiresAt: 500 },
    template: appearanceTemplate(snapshot, mode, locale),
    logoUrl: snapshot.logoUrl,
  };
}

describe.each(['code', 'approve'] as const)('OTP appearance in %s mode', (mode) => {
  it.each(fixture.cases)('normalizes the shared $name fixture', ({ input, expected }) => {
    const vm = buildOtpViewModel(presentation(input, mode), 0);
    expect({
      title: vm.title,
      description: vm.subtitle,
      backgroundColor: vm.backgroundColor,
      logoUrl: vm.logoUrl,
      imageUrl: vm.imageUrl,
      primaryText: vm.primary.text,
      primaryStyle: vm.primary.style,
      primaryFill: vm.primary.backgroundColor,
      cancelText: vm.cancel.text,
      cancelStyle: vm.cancel.style,
      cancelNeedsContrastFallback: vm.cancel.labelColor === vm.textColor,
    }).toEqual({
      ...fixture.defaults,
      ...(mode === 'approve' ? { primaryText: 'Approve' } : {}),
      ...expected,
    });
  });
});

it('keeps the background opaque and derives contrast from composited colors', () => {
  const input = fixture.cases.find(({ name }) => name === 'translucent')!.input;
  const vm = buildOtpViewModel(presentation(input, 'code'), 0);
  const background = parseColor(vm.backgroundColor)!;
  const fill = composite(parseColor(vm.primary.backgroundColor)!, background);
  expect(background.a).toBe(1);
  expect(contrastRatio(parseColor(vm.primary.labelColor)!, fill)).toBeGreaterThanOrEqual(4.5);
  expect(vm.cancel.labelColor).toBe(vm.textColor);
  expect(contrastRatio(parseColor(vm.secondaryTextColor)!, background)).toBeGreaterThanOrEqual(4.5);
});

it.each([
  ['ar-SA', 'code', 'تم', 'إلغاء'],
  ['ar_EG', 'approve', 'موافقة', 'إلغاء'],
  ['ja-JP', 'code', 'Done', 'Cancel'],
  ['', 'approve', 'Approve', 'Cancel'],
] as const)('uses localized or English action defaults for %s in %s mode', (locale, mode, primary, cancel) => {
  for (const input of [{}, { primaryButton: { text: ' ' }, cancelButton: { text: 42 } }]) {
    const { template } = presentation(input, mode, locale);
    expect(template.primaryButton.text).toBe(primary);
    expect(template.cancelButton.text).toBe(cancel);
  }
  const custom = presentation({ primaryButton: { text: 'Custom' } }, mode, locale).template;
  expect(custom.primaryButton.text).toBe('Custom');
  expect(custom.cancelButton.text).toBe(cancel);
});

it('uses UTF-16 limits for title, description, labels and URLs', () => {
  const atLimit = { title: '😀'.repeat(60), description: '😀'.repeat(150), primaryButton: { text: '😀'.repeat(20) } };
  expect(snapshotOtpAppearance(atLimit)).toMatchObject(atLimit);
  const overLimit = { title: atLimit.title + 'a', description: atLimit.description + 'a', primaryButton: { text: atLimit.primaryButton.text + 'a' } };
  expect(presentation(overLimit, 'code').template).toMatchObject({
    title: 'Verification',
    subtitle: 'Confirm it is you',
    primaryButton: { text: 'Done' },
  });
  const root = 'https://assets.example.test/';
  const url = root + 'a'.repeat(2048 - root.length);
  expect(normalizeOtpMediaUrl(url)).toBe(url);
  expect(normalizeOtpMediaUrl(url + 'a')).toBeUndefined();
});

it.each([
  'http://assets.example.test/image.png',
  '/image.png',
  '//assets.example.test/image.png',
  'https:///image.png',
  'https://:443/image.png',
  'https://./image.png',
  'https://assets.example.test:99999/image.png',
  'https://user:password@assets.example.test/image.png',
  'https://assets.example.test/path with space',
  'https://assets.example.test\\image.png',
])('rejects invalid media URL %s', (url) => {
  expect(normalizeOtpMediaUrl(url)).toBeUndefined();
});
