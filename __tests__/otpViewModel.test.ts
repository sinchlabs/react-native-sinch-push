import {
  CODE_GROUP_SEPARATOR,
  INK_DARK,
  INK_LIGHT,
  androidNavigationInset,
  buildOtpViewModel,
  codeView,
  composite,
  contrastRatio,
  countdownView,
  formatColor,
  groupCode,
  inkOn,
  parseColor,
  relativeLuminance,
} from '../src/otp/otpViewModel';
import { DEFAULT_OTP_TEMPLATE } from '../src/otp/defaultTemplate';
import type { OtpPresentation, OtpRequest, OtpTemplate } from '../src/otp/types';

const NOW = 1_763_460_000_000; // ms
const EXPIRES = NOW / 1000 + 292; // 4:52 left

function request(over: Partial<OtpRequest> = {}): OtpRequest {
  return {
    requestId: '01JD0000000000000000000X4P',
    messageId: '01JD0000000000000000000X4P',
    mode: 'code',
    code: '482913',
    templateId: 'default',
    expiresAt: EXPIRES,
    source: 'simulated',
    receivedAt: NOW,
    ...over,
  };
}

const DARK_TEMPLATE: OtpTemplate = {
  templateId: 'dark',
  version: 1,
  backgroundColor: '#1A2126',
  title: 'Sign-in request',
  subtitle: 'Is this you signing in on a new device?',
  imageUrl: 'https://cdn.example.com/shield.png',
  primaryButton: { color: '#F58B4E', text: 'Approve', style: 'filled' },
  cancelButton: { color: '#FFBE3C', text: 'Cancel', style: 'text' },
};

function present(template: OtpTemplate, req: Partial<OtpRequest> = {}): OtpPresentation {
  return { request: request(req), template, templateOutcome: 'cached' };
}

function vmOf(template: OtpTemplate, req: Partial<OtpRequest> = {}, now = NOW) {
  return buildOtpViewModel(present(template, req), now);
}

function rgb(hex: string) {
  const c = parseColor(hex);
  if (!c) throw new Error(`bad colour ${hex}`);
  return c;
}

describe('colour parsing', () => {
  it('reads #RRGGBB as opaque and #RRGGBBAA with alpha', () => {
    expect(parseColor('#0B5FFF')).toEqual({ r: 11, g: 95, b: 255, a: 1 });
    const c = parseColor('#0B5FFF80')!;
    expect([c.r, c.g, c.b]).toEqual([11, 95, 255]);
    expect(c.a).toBeCloseTo(128 / 255, 5);
  });

  it('rejects other forms', () => {
    for (const bad of ['#FFF', 'red', '0B5FFF', '#0B5FFG', '', undefined, null]) {
      expect(parseColor(bad as string)).toBeNull();
    }
  });

  it('formats back to #RRGGBB / #RRGGBBAA', () => {
    expect(formatColor(rgb('#0b5fff'))).toBe('#0B5FFF');
    expect(formatColor(rgb('#0B5FFF80'))).toBe('#0B5FFF80');
  });

  it('composites alpha over the background', () => {
    expect(formatColor(composite(rgb('#00000080'), rgb('#FFFFFF')))).toBe('#7F7F7F');
  });

  it('follows WCAG relative luminance and contrast', () => {
    expect(relativeLuminance(rgb('#FFFFFF'))).toBeCloseTo(1, 5);
    expect(relativeLuminance(rgb('#000000'))).toBe(0);
    expect(contrastRatio(rgb('#FFFFFF'), rgb('#000000'))).toBeCloseTo(21, 5);
    expect(contrastRatio(rgb('#6B7280'), rgb('#FFFFFF'))).toBeCloseTo(4.83, 2);
  });
});

describe('text colour from background luminance', () => {
  it('white background → dark ink, dark status-bar content', () => {
    const vm = vmOf(DEFAULT_OTP_TEMPLATE);
    expect(vm.textColor).toBe(INK_DARK);
    expect(vm.isDark).toBe(false);
    expect(vm.statusBarStyle).toBe('dark-content');
  });

  it('dark background → white ink, light status-bar content', () => {
    const vm = vmOf(DARK_TEMPLATE);
    expect(vm.textColor).toBe(INK_LIGHT);
    expect(vm.isDark).toBe(true);
    expect(vm.statusBarStyle).toBe('light-content');
  });

  it('orange background → dark ink', () => {
    const vm = vmOf({ ...DEFAULT_OTP_TEMPLATE, backgroundColor: '#F58B4E' });
    expect(vm.textColor).toBe(INK_DARK);
    expect(vm.isDark).toBe(false);
  });

  it('mid grey, where neither #111418 nor white reach 4.5:1, uses black', () => {
    const grey = rgb('#787878');
    expect(contrastRatio(rgb(INK_DARK), grey)).toBeLessThan(4.5);
    expect(contrastRatio(rgb(INK_LIGHT), grey)).toBeLessThan(4.5);
    expect(formatColor(inkOn(grey))).toBe('#000000');
    // A shade darker, white still reaches 4.5:1 and wins.
    expect(formatColor(inkOn(rgb('#757575')))).toBe(INK_LIGHT);
  });

  it.each(['#FFFFFF', '#1A2126', '#F58B4E', '#0B5FFF', '#757575', '#787878', '#FFBE3C', '#2E7D32', '#000000'])(
    'primary and secondary text reach 4.5:1 on %s',
    (bg) => {
      const vm = vmOf({ ...DEFAULT_OTP_TEMPLATE, backgroundColor: bg });
      const surface = rgb(vm.backgroundColor);
      expect(contrastRatio(rgb(vm.textColor), surface)).toBeGreaterThanOrEqual(4.5);
      expect(contrastRatio(rgb(vm.secondaryTextColor), surface)).toBeGreaterThanOrEqual(4.5);
      const tonal = rgb(vm.tonalContainerColor);
      expect(contrastRatio(rgb(vm.textColor), tonal)).toBeGreaterThanOrEqual(4.5);
      expect(contrastRatio(rgb(vm.tonalSecondaryTextColor), tonal)).toBeGreaterThanOrEqual(4.5);
    },
  );

  it('secondary text is softer than primary and carries the background hue', () => {
    const vm = vmOf(DARK_TEMPLATE);
    const surface = rgb(vm.backgroundColor);
    expect(contrastRatio(rgb(vm.secondaryTextColor), surface)).toBeLessThan(
      contrastRatio(rgb(vm.textColor), surface),
    );
    // #1A2126 has more blue than red; so does the faded white.
    const sec = rgb(vm.secondaryTextColor);
    expect(sec.b).toBeGreaterThan(sec.r);
  });

  it('drops alpha from the background (the screen is opaque) and defaults a bad colour to white', () => {
    expect(vmOf({ ...DEFAULT_OTP_TEMPLATE, backgroundColor: '#1A212680' }).backgroundColor).toBe('#1A2126');
    expect(vmOf({ ...DEFAULT_OTP_TEMPLATE, backgroundColor: 'nope' }).backgroundColor).toBe('#FFFFFF');
  });
});

describe('buttons', () => {
  it('filled: fill is the button colour, label derived (white on blue)', () => {
    const { primary } = vmOf(DEFAULT_OTP_TEMPLATE);
    expect(primary).toMatchObject({
      text: 'Confirm',
      style: 'filled',
      backgroundColor: '#0B5FFF',
      borderColor: null,
      labelColor: INK_LIGHT,
    });
  });

  it('filled: dark label on orange (mockup dark template)', () => {
    const { primary } = vmOf(DARK_TEMPLATE);
    expect(primary.backgroundColor).toBe('#F58B4E');
    expect(primary.labelColor).toBe(INK_DARK);
  });

  it('outlined: border and label in the button colour, no fill', () => {
    const { cancel } = vmOf(DEFAULT_OTP_TEMPLATE);
    expect(cancel).toMatchObject({
      text: 'Cancel',
      style: 'outlined',
      backgroundColor: 'transparent',
      borderColor: '#6B7280',
      labelColor: '#6B7280',
    });
  });

  it('text: label only, no fill, no border', () => {
    const { cancel } = vmOf(DARK_TEMPLATE);
    expect(cancel).toMatchObject({
      style: 'text',
      backgroundColor: 'transparent',
      borderColor: null,
      labelColor: '#FFBE3C',
    });
  });

  it('#RRGGBBAA filled: keeps the alpha in the fill, derives the label from the composite', () => {
    // 50 % blue over white is a light blue: the label turns dark.
    const t = { ...DEFAULT_OTP_TEMPLATE, primaryButton: { color: '#0B5FFF80', text: 'Go', style: 'filled' as const } };
    const { primary } = vmOf(t);
    expect(primary.backgroundColor).toBe('#0B5FFF80');
    expect(primary.labelColor).toBe(INK_DARK);
    // Fully opaque blue gets a white label.
    expect(vmOf(DEFAULT_OTP_TEMPLATE).primary.labelColor).toBe(INK_LIGHT);
  });

  it('#RRGGBBAA outlined/text: alpha kept on border and label', () => {
    const t: OtpTemplate = {
      ...DARK_TEMPLATE,
      primaryButton: { color: '#FFBE3CCC', text: 'OK', style: 'outlined' },
      cancelButton: { color: '#FFBE3CCC', text: 'No', style: 'text' },
    };
    const vm = vmOf(t);
    expect(vm.primary.borderColor).toBe('#FFBE3CCC');
    expect(vm.primary.labelColor).toBe('#FFBE3CCC');
    expect(vm.cancel.labelColor).toBe('#FFBE3CCC');
  });

  it('outlined/text colour that vanishes into the background falls back to the text ink', () => {
    const t: OtpTemplate = {
      ...DEFAULT_OTP_TEMPLATE,
      cancelButton: { color: '#F4F4F4', text: 'Cancel', style: 'outlined' },
    };
    const { cancel } = vmOf(t);
    expect(cancel.labelColor).toBe(INK_DARK);
    expect(cancel.borderColor).toBe(INK_DARK);
  });

  it('unknown style falls back to filled (D5); empty text gets a mode default', () => {
    const t = {
      ...DEFAULT_OTP_TEMPLATE,
      primaryButton: { color: '#0B5FFF', text: '  ', style: 'shiny' as never },
      cancelButton: { color: '#6B7280', text: '', style: 'text' as const },
    };
    expect(vmOf(t, { mode: 'code' }).primary).toMatchObject({ style: 'filled', text: 'Done' });
    expect(vmOf(t, { mode: 'approve', code: undefined }).primary.text).toBe('Approve');
    expect(vmOf(t).cancel.text).toBe('Cancel');
  });

  it('pressed colour is the label, faint', () => {
    expect(vmOf(DEFAULT_OTP_TEMPLATE).primary.pressedColor).toBe('#FFFFFF33');
  });
});

describe('code', () => {
  it('groups 6 digits 3+3 with a thin no-break space', () => {
    const c = codeView('482913');
    expect(c.groups).toEqual(['482', '913']);
    expect(c.display).toBe(`482${CODE_GROUP_SEPARATOR}913`);
    expect(CODE_GROUP_SEPARATOR).toBe(' ');
    expect(c.raw).toBe('482913');
  });

  it.each([
    ['4829', ['4829']],
    ['48291', ['48291']],
    ['4829135', ['482', '9135']],
    ['48291357', ['4829', '1357']],
    ['482913570', ['482', '913', '570']],
    ['4829135702', ['482', '913', '5702']],
  ])('groups %s sensibly', (code, groups) => {
    expect(groupCode(code)).toEqual(groups);
  });

  it('leaves a non-digit code whole', () => {
    expect(groupCode('AB12CD')).toEqual(['AB12CD']);
  });

  it('speaks the digits one by one', () => {
    expect(codeView('482913').accessibilityLabel).toBe('Code 4 8 2 9 1 3');
  });

  it('code mode has the code; approve mode has none', () => {
    expect(vmOf(DEFAULT_OTP_TEMPLATE).code?.raw).toBe('482913');
    expect(vmOf(DARK_TEMPLATE, { mode: 'approve', code: undefined }).code).toBeNull();
    // A stray code in approve mode is never shown.
    expect(vmOf(DARK_TEMPLATE, { mode: 'approve', code: '123456' }).code).toBeNull();
  });
});

describe('countdown', () => {
  it('formats m:ss', () => {
    expect(countdownView(EXPIRES, NOW).text).toBe('Expires in 4:52');
    expect(countdownView(NOW / 1000 + 118, NOW).text).toBe('Expires in 1:58');
    expect(countdownView(NOW / 1000 + 9, NOW).text).toBe('Expires in 0:09');
    expect(countdownView(NOW / 1000 + 900, NOW).text).toBe('Expires in 15:00');
  });

  it('rounds up, so 0:00 only once expired', () => {
    expect(countdownView(NOW / 1000 + 1, NOW + 400).text).toBe('Expires in 0:01');
    expect(countdownView(NOW / 1000 + 1, NOW + 1000).text).toBe('Expires in 0:00');
  });

  it('clamps at 0:00 after expiry', () => {
    const c = countdownView(NOW / 1000 - 30, NOW);
    expect(c.text).toBe('Expires in 0:00');
    expect(c.remainingSeconds).toBe(0);
  });

  it('spoken label', () => {
    expect(countdownView(EXPIRES, NOW).accessibilityLabel).toBe('Expires in 4 minutes 52 seconds');
    expect(countdownView(NOW / 1000 + 60, NOW).accessibilityLabel).toBe('Expires in 1 minute');
    expect(countdownView(NOW / 1000 + 1, NOW).accessibilityLabel).toBe('Expires in 1 second');
    expect(countdownView(NOW / 1000, NOW).accessibilityLabel).toBe('Expires in 0 seconds');
  });

  it('next tick lands on the change of the displayed second', () => {
    expect(countdownView(EXPIRES, NOW).msToNextTick).toBe(1000);
    expect(countdownView(EXPIRES, NOW + 250).msToNextTick).toBe(750);
  });

  it('is part of the view model', () => {
    expect(vmOf(DARK_TEMPLATE, { mode: 'approve', code: undefined, expiresAt: NOW / 1000 + 118 }).countdown.text).toBe(
      'Expires in 1:58',
    );
  });
});

describe('text and image', () => {
  it('keeps long title and subtitle whole (the screen scrolls, it never truncates)', () => {
    const title = 'T'.repeat(120);
    const subtitle = 'Long subtitle '.repeat(21).trim();
    const vm = vmOf({ ...DEFAULT_OTP_TEMPLATE, title, subtitle });
    expect(vm.title).toBe(title);
    expect(vm.subtitle).toBe(subtitle);
  });

  it('empty subtitle → null; empty title → a default', () => {
    const vm = vmOf({ ...DEFAULT_OTP_TEMPLATE, title: ' ', subtitle: '' });
    expect(vm.subtitle).toBeNull();
    expect(vm.title).toBe('Verification');
  });

  it('keeps each HTTPS slot independent', () => {
    expect(vmOf(DARK_TEMPLATE).imageUrl).toBe('https://cdn.example.com/shield.png');
    expect(vmOf(DEFAULT_OTP_TEMPLATE).imageUrl).toBeNull();
    expect(vmOf({ ...DARK_TEMPLATE, imageUrl: 'ftp://x/y.png' }).imageUrl).toBeNull();
    const presentation = present({ ...DARK_TEMPLATE, imageUrl: 'http://x/y.png' });
    const vm = buildOtpViewModel({ ...presentation, logoUrl: 'https://example.com/logo.png' }, NOW);
    expect(vm.imageUrl).toBeNull();
    expect(vm.logoUrl).toBe('https://example.com/logo.png');
  });

  it('tonal container is the primary colour washed into the background', () => {
    // 6 % #0B5FFF over white ≈ mockup #F0F4FF.
    expect(vmOf(DEFAULT_OTP_TEMPLATE).tonalContainerColor).toBe('#F0F5FF');
  });
});

describe('Android navigation inset', () => {
  it('is 0 while the modal window stops above the navigation bar', () => {
    expect(androidNavigationInset(843, 915, 867, 24)).toBe(0);
    expect(androidNavigationInset(0, 915, 867, 24)).toBe(0);
  });

  it('is the bar height when the modal reaches the screen bottom', () => {
    expect(androidNavigationInset(915, 915, 867, 24)).toBe(24);
    expect(androidNavigationInset(915, 915, 843, 24)).toBe(48);
  });

  it('falls back to a gesture bar when the window is the whole screen', () => {
    expect(androidNavigationInset(915, 915, 915, 24)).toBe(24);
  });
});
