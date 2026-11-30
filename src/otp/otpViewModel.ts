// Pure view model of `<SinchOtpModal />` (N3; CONTRACT D5, D6, D7, D11, D18;
// part 3 §3.3 layout, §3.4 expiry). Template + request + clock in, everything
// the screen draws out. No React, no react-native: unit-tested on its own.
//
// Text colours are derived, never configured (D7): the template only carries a
// background and two button colours, so every ink is picked from WCAG relative
// luminance and contrast ratios against the surface it sits on.

import { normalizeOtpMediaUrl } from './appearance';
import type { OtpButtonStyle, OtpButtonTemplate, OtpMode, OtpPresentation } from './types';

/** Dark ink for light surfaces (the mockups' `#111418`). */
export const INK_DARK = '#111418';
/** Light ink for dark surfaces. */
export const INK_LIGHT = '#FFFFFF';
/** WCAG AA for body text. */
const AA_TEXT = 4.5;
/** WCAG AA for non-text UI and large text; below it a button colour is unusable as a label. */
const AA_UI = 3;
/** Secondary text starts at this share of the primary ink over the background (mockup `.66`). */
const SECONDARY_MIN_ALPHA = 0.68;

/** U+202F, a thin space that never breaks the code across lines. */
export const CODE_GROUP_SEPARATOR = ' ';

export interface Rgba {
  r: number;
  g: number;
  b: number;
  /** 0..1 */
  a: number;
}

export interface OtpButtonView {
  text: string;
  style: OtpButtonStyle;
  /** Fill; `transparent` for `outlined` and `text`. */
  backgroundColor: string;
  /** Border colour for `outlined`, otherwise `null`. */
  borderColor: string | null;
  labelColor: string;
  /** Android ripple / iOS pressed overlay: the label colour, faint. */
  pressedColor: string;
}

export interface OtpCodeView {
  /** Digits as received; what a copy gives. */
  raw: string;
  /** Visual groups, e.g. `['482', '913']`. */
  groups: string[];
  /** Groups joined with a thin no-break space. */
  display: string;
  /** Digits spoken one by one: `Code 4 8 2 9 1 3`. */
  accessibilityLabel: string;
}

export interface OtpCountdownView {
  /** `Expires in m:ss`, clamped at `0:00`. */
  text: string;
  /** `Expires in 4 minutes 52 seconds`. */
  accessibilityLabel: string;
  remainingSeconds: number;
  /** Milliseconds until the displayed value changes; for the 1 s ticker. */
  msToNextTick: number;
}

export interface OtpViewModel {
  requestId: string;
  mode: OtpMode;
  backgroundColor: string;
  /** Background is dark: light ink, light status-bar content. */
  isDark: boolean;
  statusBarStyle: 'light-content' | 'dark-content';
  textColor: string;
  secondaryTextColor: string;
  /** Tonal container behind the code on Android: primary button colour washed into the background. */
  tonalContainerColor: string;
  /** Secondary text on the tonal container (the Android countdown), 4.5:1 on that surface. */
  tonalSecondaryTextColor: string;
  title: string;
  /** `null` when the template has none. */
  subtitle: string | null;
  logoUrl: string | null;
  imageUrl: string | null;
  /** Code mode only. */
  code: OtpCodeView | null;
  countdown: OtpCountdownView;
  primary: OtpButtonView;
  cancel: OtpButtonView;
}

// ---------------------------------------------------------------- colour math

const HEX_RE = /^#([0-9A-Fa-f]{6})([0-9A-Fa-f]{2})?$/;

/** Parses `#RRGGBB` / `#RRGGBBAA`; `null` for anything else. */
export function parseColor(value: string | undefined | null): Rgba | null {
  const m = typeof value === 'string' ? HEX_RE.exec(value.trim()) : null;
  if (!m || !m[1]) return null;
  const n = parseInt(m[1], 16);
  return {
    r: (n >> 16) & 0xff,
    g: (n >> 8) & 0xff,
    b: n & 0xff,
    a: m[2] ? parseInt(m[2], 16) / 255 : 1,
  };
}

function hex2(v: number): string {
  return Math.round(Math.min(255, Math.max(0, v)))
    .toString(16)
    .padStart(2, '0')
    .toUpperCase();
}

/** `#RRGGBB` when opaque, `#RRGGBBAA` otherwise (React Native reads both). */
export function formatColor(c: Rgba): string {
  const base = `#${hex2(c.r)}${hex2(c.g)}${hex2(c.b)}`;
  return c.a >= 1 ? base : `${base}${hex2(c.a * 255)}`;
}

/** `top` painted over an opaque `bottom` (alpha compositing, source-over). */
export function composite(top: Rgba, bottom: Rgba): Rgba {
  const a = top.a;
  return {
    r: top.r * a + bottom.r * (1 - a),
    g: top.g * a + bottom.g * (1 - a),
    b: top.b * a + bottom.b * (1 - a),
    a: 1,
  };
}

function channel(v: number): number {
  const s = v / 255;
  return s <= 0.04045 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
}

/** WCAG 2.x relative luminance of an opaque colour, 0 (black) .. 1 (white). */
export function relativeLuminance(c: Rgba): number {
  return 0.2126 * channel(c.r) + 0.7152 * channel(c.g) + 0.0722 * channel(c.b);
}

/** WCAG contrast ratio, 1..21. */
export function contrastRatio(a: Rgba, b: Rgba): number {
  const la = relativeLuminance(a);
  const lb = relativeLuminance(b);
  return (Math.max(la, lb) + 0.05) / (Math.min(la, lb) + 0.05);
}

const DARK = parseColor(INK_DARK) as Rgba;
const LIGHT = parseColor(INK_LIGHT) as Rgba;
const BLACK: Rgba = { r: 0, g: 0, b: 0, a: 1 };
const WHITE_BG: Rgba = { r: 255, g: 255, b: 255, a: 1 };

/**
 * The ink with the higher contrast on `surface` (opaque). Dark ink is
 * `#111418`; on mid-grey surfaces where neither it nor white reach 4.5:1 it
 * becomes pure black, which always does.
 */
export function inkOn(surface: Rgba): Rgba {
  const dark = contrastRatio(DARK, surface);
  const light = contrastRatio(LIGHT, surface);
  const best = light > dark ? LIGHT : DARK;
  if (Math.max(dark, light) >= AA_TEXT) return best;
  return contrastRatio(BLACK, surface) > Math.max(dark, light) ? BLACK : best;
}

/**
 * Secondary ink: the primary ink faded into the background (so it carries the
 * background's hue, never a neutral grey), at the faintest share from 68 % up
 * that still reaches 4.5:1.
 */
export function secondaryInkOn(surface: Rgba, primary: Rgba): Rgba {
  for (let step = 0; SECONDARY_MIN_ALPHA + step * 0.02 < 0.995; step++) {
    // Checked on the rounded colour, the one that is drawn.
    const mixed = composite({ ...primary, a: SECONDARY_MIN_ALPHA + step * 0.02 }, surface);
    const c: Rgba = { r: Math.round(mixed.r), g: Math.round(mixed.g), b: Math.round(mixed.b), a: 1 };
    if (contrastRatio(c, surface) >= AA_TEXT) return c;
  }
  return primary;
}

// ------------------------------------------------------------------- buttons

function buttonView(
  button: OtpButtonTemplate,
  fallbackText: string,
  background: Rgba,
  textColor: Rgba,
): OtpButtonView {
  const style: OtpButtonStyle =
    button.style === 'outlined' || button.style === 'text' ? button.style : 'filled';
  const text = button.text?.trim() || fallbackText;
  const parsed = parseColor(button.color) ?? textColor;
  const effective = composite(parsed, background);

  if (style === 'filled') {
    const label = inkOn(effective);
    return {
      text,
      style,
      backgroundColor: formatColor(parsed),
      borderColor: null,
      labelColor: formatColor(label),
      pressedColor: formatColor({ ...label, a: 0.2 }),
    };
  }
  // Outlined and text: the button colour is the label. A colour that vanishes
  // into the background (under 3:1) would leave an invisible control, so it
  // falls back to the derived text ink.
  const usable = contrastRatio(effective, background) >= AA_UI;
  const label = usable ? parsed : textColor;
  return {
    text,
    style,
    backgroundColor: 'transparent',
    borderColor: style === 'outlined' ? formatColor(label) : null,
    labelColor: formatColor(label),
    pressedColor: formatColor({ ...label, a: 0.12 }),
  };
}

// ---------------------------------------------------------------------- code

/**
 * Visual groups of an OTP code: 4-5 digits stay whole, 6 → 3+3, 8 → 4+4, other
 * lengths in threes with a trailing four (7 → 3+4, 10 → 3+3+4). Anything that
 * is not 4-10 digits is shown as one group, untouched.
 */
export function groupCode(code: string): string[] {
  const n = code.length;
  if (!/^\d+$/.test(code) || n <= 5 || n > 12) return [code];
  if (n === 8) return [code.slice(0, 4), code.slice(4)];
  const groups: string[] = [];
  let i = 0;
  const lastSize = n % 3 === 0 ? 3 : 4;
  while (n - i > lastSize) {
    groups.push(code.slice(i, i + 3));
    i += 3;
  }
  groups.push(code.slice(i));
  return groups;
}

export function codeView(code: string): OtpCodeView {
  const raw = code.trim();
  const groups = groupCode(raw);
  return {
    raw,
    groups,
    display: groups.join(CODE_GROUP_SEPARATOR),
    accessibilityLabel: `Code ${raw.split('').join(' ')}`,
  };
}

// ----------------------------------------------------------------- countdown

/**
 * "Expires in m:ss" for `expiresAt` (unix seconds) at `nowMs`. Rounds up, so
 * `0:00` only shows once the request has expired.
 */
export function countdownView(expiresAt: number, nowMs: number): OtpCountdownView {
  const remainingMs = Math.max(0, expiresAt * 1000 - nowMs);
  const remainingSeconds = Math.ceil(remainingMs / 1000);
  const m = Math.floor(remainingSeconds / 60);
  const s = remainingSeconds % 60;
  const spoken: string[] = [];
  if (m > 0) spoken.push(`${m} ${m === 1 ? 'minute' : 'minutes'}`);
  if (s > 0 || m === 0) spoken.push(`${s} ${s === 1 ? 'second' : 'seconds'}`);
  const intoSecond = remainingMs % 1000;
  return {
    text: `Expires in ${m}:${String(s).padStart(2, '0')}`,
    accessibilityLabel: `Expires in ${spoken.join(' ')}`,
    remainingSeconds,
    msToNextTick: remainingMs === 0 ? 1000 : intoSecond === 0 ? 1000 : intoSecond,
  };
}

// --------------------------------------------------------------- view model

export function buildOtpViewModel(
  presentation: OtpPresentation,
  nowMs: number,
): OtpViewModel {
  const { request, template } = presentation;
  // The screen is opaque (D18): an alpha in the background colour is dropped.
  const bgParsed = parseColor(template.backgroundColor) ?? WHITE_BG;
  const background: Rgba = { ...bgParsed, a: 1 };
  const text = inkOn(background);
  const isDark = text === LIGHT;
  const secondary = secondaryInkOn(background, text);
  const primaryParsed = parseColor(template.primaryButton?.color) ?? text;
  const tonalMix = composite({ ...primaryParsed, a: isDark ? 0.16 : 0.06 }, background);
  const tonal: Rgba = { r: Math.round(tonalMix.r), g: Math.round(tonalMix.g), b: Math.round(tonalMix.b), a: 1 };
  const code = request.mode === 'code' && request.code ? codeView(request.code) : null;

  return {
    requestId: request.requestId,
    mode: request.mode,
    backgroundColor: formatColor(background),
    isDark,
    statusBarStyle: isDark ? 'light-content' : 'dark-content',
    textColor: formatColor(text),
    secondaryTextColor: formatColor(secondary),
    tonalContainerColor: formatColor(tonal),
    tonalSecondaryTextColor: formatColor(secondaryInkOn(tonal, text)),
    title: template.title?.trim() || 'Verification',
    subtitle: template.subtitle?.trim() || null,
    logoUrl: normalizeOtpMediaUrl(presentation.logoUrl) ?? null,
    imageUrl: normalizeOtpMediaUrl(template.imageUrl) ?? null,
    code,
    countdown: countdownView(request.expiresAt, nowMs),
    primary: buttonView(
      template.primaryButton,
      request.mode === 'code' ? 'Done' : 'Approve',
      background,
      text,
    ),
    cancel: buttonView(template.cancelButton, 'Cancel', background, text),
  };
}

// --------------------------------------------------------- Android insets

/**
 * Bottom inset (dp) that keeps the buttons above Android's navigation bar.
 * React Native 0.74's Modal window stops above the navigation bar, so usually
 * this is 0; when the modal does reach the bottom of the screen (edge-to-edge
 * window), the bar's height is screen − window − status bar, or a gesture-bar
 * 24 dp when that cannot be told.
 */
export function androidNavigationInset(
  rootHeight: number,
  screenHeight: number,
  windowHeight: number,
  statusBarHeight: number,
): number {
  if (rootHeight <= 0 || rootHeight < screenHeight - 1) return 0;
  const derived = Math.round(screenHeight - windowHeight - statusBarHeight);
  return derived > 0 ? derived : 24;
}
