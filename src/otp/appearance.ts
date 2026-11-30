import { DEFAULT_OTP_TEMPLATE } from './defaultTemplate';
import type { OtpAppearance, OtpMode, OtpTemplate } from './types';

function record(value: unknown): Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value)
    ? (value as Record<string, unknown>)
    : {};
}

function text(value: unknown, limit: number, allowEmpty = false): string | undefined {
  if (typeof value !== 'string' || value.length > limit || (!allowEmpty && !value.trim())) {
    return undefined;
  }
  return value;
}

function color(value: unknown): string | undefined {
  return typeof value === 'string' && /^#[\da-f]{6}(?:[\da-f]{2})?$/i.test(value)
    ? value
    : undefined;
}

function button(value: unknown): OtpAppearance['primaryButton'] {
  const { text: label, color: tint, style } = record(value);
  return Object.freeze({
    text: text(label, 40),
    color: color(tint),
    style: style === 'filled' || style === 'outlined' || style === 'text' ? style : undefined,
  });
}

export function normalizeOtpMediaUrl(value: unknown): string | undefined {
  // RN 0.74's URL polyfill has no host or protocol accessors. Check the authority
  // here and let each native loader parse and validate the complete URL again.
  if (typeof value !== 'string' || value.length > 2048 || /[\s\\\u0000-\u001f\u007f]/u.test(value)) {
    return undefined;
  }
  const authority = /^https:\/\/([^/?#]+)/i.exec(value)?.[1];
  if (!authority || /^\.+(?::|$)/.test(authority)) return undefined;
  const host = /^(?:\[[\da-f:.]+\]|[a-z\d._\u0080-\uffff-]+)(?::(\d{1,5}))?$/i.exec(authority);
  if (!host || (host[1] && Number(host[1]) > 65535)) return undefined;
  return value;
}

/** Validate and copy only presentation fields, including both nested buttons. */
export function snapshotOtpAppearance(value: unknown): OtpAppearance {
  const raw = record(value);
  return Object.freeze({
    logoUrl: normalizeOtpMediaUrl(raw.logoUrl),
    imageUrl: normalizeOtpMediaUrl(raw.imageUrl),
    title: text(raw.title, 120),
    description: text(raw.description, 300, true),
    backgroundColor: color(raw.backgroundColor)?.slice(0, 7),
    primaryButton: button(raw.primaryButton),
    cancelButton: button(raw.cancelButton),
  });
}

export function appearanceTemplate(
  appearance: OtpAppearance,
  mode: OtpMode,
  locale?: string,
): OtpTemplate {
  const defaults = DEFAULT_OTP_TEMPLATE;
  const { primaryButton, cancelButton } = appearance;
  const arabic = locale?.split(/[-_]/, 1)[0]?.toLowerCase() === 'ar';
  const labels = arabic
    ? { code: 'تم', approve: 'موافقة', cancel: 'إلغاء' }
    : { code: 'Done', approve: 'Approve', cancel: defaults.cancelButton.text };
  return {
    ...defaults,
    title: appearance.title ?? defaults.title,
    subtitle: appearance.description ?? defaults.subtitle,
    backgroundColor: appearance.backgroundColor ?? defaults.backgroundColor,
    imageUrl: appearance.imageUrl,
    primaryButton: {
      text: primaryButton?.text ?? labels[mode],
      color: primaryButton?.color ?? defaults.primaryButton.color,
      style: primaryButton?.style ?? defaults.primaryButton.style,
    },
    cancelButton: {
      text: cancelButton?.text ?? labels.cancel,
      color: cancelButton?.color ?? defaults.cancelButton.color,
      style: cancelButton?.style ?? defaults.cancelButton.style,
    },
  };
}
