jest.mock('react-native', () => require('./__mocks__/react-native-ui'));

import React from 'react';
import TestRenderer, { act, type ReactTestInstance, type ReactTestRenderer } from 'react-test-renderer';
import { NativeModules, Platform } from 'react-native';
import sdk from '../src';
import { DefaultPushRepository } from '../src/api/pushRepository';
import { KeychainTokenStorage } from '../src/api/tokenStorage';
import { baseConfig } from './sdkTestKit';

import { OtpModalView, SinchOtpModal } from '../src/otp/OtpModal';
import { appearanceTemplate, snapshotOtpAppearance } from '../src/otp/appearance';
import { presenterSubscriberCount, setOtpPresenter } from '../src/otp/presenter';
import { DEFAULT_OTP_TEMPLATE } from '../src/otp/defaultTemplate';
import type {
  OtpAction,
  OtpPresentation,
  OtpPresenter,
  OtpRequest,
  OtpTemplate,
} from '../src/otp/types';

(globalThis as { IS_REACT_ACT_ENVIRONMENT?: boolean }).IS_REACT_ACT_ENVIRONMENT = true;

const NOW = 1_763_460_000_000;
const LOGO = 'https://cdn.example.com/logo.png';
const IMAGE = 'https://cdn.example.com/shield.png';
const LOCAL_DATA = 'data:image/png;base64,AA==';

const DARK_TEMPLATE: OtpTemplate = {
  templateId: 'dark',
  version: 1,
  backgroundColor: '#1A2126',
  title: 'Sign-in request',
  subtitle: 'Is this you signing in on a new device?',
  imageUrl: IMAGE,
  primaryButton: { color: '#F58B4E', text: 'Approve', style: 'filled' },
  cancelButton: { color: '#FFBE3C', text: 'Cancel', style: 'text' },
};

function presentation(
  mode: 'code' | 'approve',
  over: Partial<OtpRequest> = {},
  template: OtpTemplate = mode === 'code' ? DEFAULT_OTP_TEMPLATE : DARK_TEMPLATE,
): OtpPresentation {
  const id = over.requestId ?? `01JD00000000000000000${mode === 'code' ? 'CODE1' : 'APPR1'}`;
  return {
    request: {
      requestId: id,
      messageId: id,
      mode,
      code: mode === 'code' ? '482913' : undefined,
      expiresAt: NOW / 1000 + 292,
      ...over,
    },
    template,
    templateOutcome: 'cached',
  };
}

/** A presenter the test drives: `publish` pushes a value to subscribers. */
class FakePresenter implements OtpPresenter {
  listeners = new Set<(p: OtpPresentation | null) => void>();
  current: OtpPresentation | null = null;
  answers: Array<{ requestId: string; action: OtpAction }> = [];
  unsubscribes = 0;
  pending: Array<{ resolve: () => void; reject: (e: Error) => void }> = [];

  subscribe(listener: (p: OtpPresentation | null) => void): () => void {
    this.listeners.add(listener);
    listener(this.current);
    return () => {
      this.unsubscribes++;
      this.listeners.delete(listener);
    };
  }

  answer(requestId: string, action: OtpAction): Promise<void> {
    this.answers.push({ requestId, action });
    return new Promise((resolve, reject) => this.pending.push({ resolve, reject }));
  }

  publish(p: OtpPresentation | null) {
    this.current = p;
    act(() => {
      for (const l of this.listeners) l(p);
    });
  }
}

let renderer: ReactTestRenderer | null = null;

function render(element: React.ReactElement): ReactTestRenderer {
  act(() => {
    renderer = TestRenderer.create(element);
  });
  return renderer!;
}

function byId(r: ReactTestRenderer, id: string): ReactTestInstance {
  return r.root.find((n) => typeof n.type === 'string' && n.props.testID === id);
}

function queryById(r: ReactTestRenderer, id: string): ReactTestInstance | null {
  const found = r.root.findAll((n) => typeof n.type === 'string' && n.props.testID === id);
  return found[0] ?? null;
}

function textOf(node: ReactTestInstance): string {
  return node.children
    .map((c) => (typeof c === 'string' ? c : textOf(c)))
    .join('');
}

function visibleModal(r: ReactTestRenderer): ReactTestInstance | null {
  const modals = r.root.findAll((n) => n.type === 'Modal' && n.props.visible === true);
  return modals[0] ?? null;
}

function press(r: ReactTestRenderer, id: string) {
  act(() => {
    byId(r, id).props.onPress();
  });
}

function flat(style: unknown): Record<string, unknown> {
  if (!style) return {};
  if (Array.isArray(style)) return Object.assign({}, ...style.map(flat));
  return style as Record<string, unknown>;
}

/** Fires the Modal's `onShow` (the Android dialog now exists) and lets the secure call settle. */
async function shown(r: ReactTestRenderer) {
  await act(async () => {
    visibleModal(r)?.props.onShow?.();
  });
}

let secure: jest.SpyInstance;
let media: jest.SpyInstance;
let cancelMedia: jest.SpyInstance;
const fire = (event: string, payload: unknown) => (global as any).__fireSinchPushEvent(event, payload);

beforeEach(() => {
  jest.useFakeTimers();
  jest.setSystemTime(NOW);
  secure = jest.spyOn(NativeModules.SinchPush, 'setOtpScreenSecure').mockResolvedValue(false);
  media = jest.spyOn(NativeModules.SinchPush, 'loadOtpMedia').mockResolvedValue(null);
  cancelMedia = jest.spyOn(NativeModules.SinchPush, 'cancelOtpMedia');
});

afterEach(() => {
  if (renderer) {
    act(() => renderer!.unmount());
    renderer = null;
  }
  secure.mockRestore();
  media.mockRestore();
  cancelMedia.mockRestore();
  jest.useRealTimers();
  Platform.OS = 'ios';
});

describe.each(['ios', 'android'] as const)('on %s', (os) => {
  beforeEach(() => {
    Platform.OS = os;
  });

  it('code mode: full-screen modal with title, subtitle, grouped code, countdown and two buttons', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);

    const modal = visibleModal(r)!;
    expect(modal).not.toBeNull();
    expect(modal.props).toMatchObject({
      presentationStyle: 'fullScreen',
      animationType: 'slide',
      statusBarTranslucent: os === 'android',
    });
    expect(textOf(byId(r, 'otp-title'))).toBe('Verification');
    expect(byId(r, 'otp-title').props.accessibilityRole).toBe('header');
    expect(textOf(byId(r, 'otp-subtitle'))).toBe('Confirm it is you');

    const code = byId(r, 'otp-code');
    // Copy gives bare digits: the grouping is tracking, not a space.
    expect(textOf(code)).toBe('482913');
    expect(code.props.selectable).toBe(true);
    expect(code.props.accessibilityLabel).toBe('Code 4 8 2 9 1 3');

    expect(textOf(byId(r, 'otp-countdown'))).toBe('Expires in 4:52');
    expect(textOf(byId(r, 'otp-primary'))).toBe('Confirm');
    expect(textOf(byId(r, 'otp-cancel'))).toBe('Cancel');
    expect(byId(r, 'otp-primary').props.accessibilityRole).toBe('button');
    expect(byId(r, 'otp-primary').props.accessibilityLabel).toBe('Confirm');
    expect(queryById(r, 'otp-image')).toBeNull();
  });

  it('approve mode: no code, countdown under the subtitle, appearance colours applied', async () => {
    media.mockResolvedValue(LOCAL_DATA);
    const presenter = new FakePresenter();
    presenter.current = presentation('approve', { expiresAt: NOW / 1000 + 118 });
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);

    expect(queryById(r, 'otp-code')).toBeNull();
    expect(textOf(byId(r, 'otp-title'))).toBe('Sign-in request');
    expect(textOf(byId(r, 'otp-countdown'))).toBe('Expires in 1:58');
    expect(flat(byId(r, 'otp-title').props.style).color).toBe('#FFFFFF');

    const primary = flat(byId(r, 'otp-primary').props.style);
    expect(primary.backgroundColor).toBe('#F58B4E');
    const cancel = flat(byId(r, 'otp-cancel').props.style);
    expect(cancel.backgroundColor).toBe('transparent');
    expect(cancel.borderWidth).toBe(0);
    expect(media).toHaveBeenCalledWith(IMAGE, expect.any(String));
    expect(byId(r, 'otp-image').props.source).toEqual({ uri: LOCAL_DATA });
  });

  it.each(['code', 'approve'] as const)('uses programmatic defaults for %s', async (mode) => {
    const presenter = new FakePresenter();
    presenter.current = presentation(mode, {}, appearanceTemplate(snapshotOtpAppearance({}), mode));
    const onShown = jest.fn();
    const r = render(<OtpModalView presenter={presenter} onShown={onShown} />);
    await shown(r);
    expect(onShown).toHaveBeenCalledWith(presenter.current.request.requestId);
    expect(textOf(byId(r, 'otp-primary'))).toBe(mode === 'code' ? 'Done' : 'Approve');
    expect(textOf(byId(r, 'otp-cancel'))).toBe('Cancel');
    expect(media).not.toHaveBeenCalled();
  });

  it('primary answers primary, and both buttons are disabled while it is in flight', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);

    press(r, 'otp-primary');
    expect(presenter.answers).toEqual([{ requestId: presenter.current.request.requestId, action: 'primary' }]);
    expect(byId(r, 'otp-primary').props.disabled).toBe(true);
    expect(byId(r, 'otp-cancel').props.disabled).toBe(true);
    expect(byId(r, 'otp-primary').props.accessibilityState).toEqual({ disabled: true, busy: true });

    // A second tap while in flight sends nothing.
    press(r, 'otp-cancel');
    expect(presenter.answers).toHaveLength(1);
  });

  it('cancel answers cancel', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('approve');
    const r = render(<OtpModalView presenter={presenter} />);
    press(r, 'otp-cancel');
    expect(presenter.answers).toEqual([{ requestId: presenter.current.request.requestId, action: 'cancel' }]);
  });

  it('Back (onRequestClose) answers cancel', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    act(() => visibleModal(r)!.props.onRequestClose());
    expect(presenter.answers).toEqual([{ requestId: presenter.current.request.requestId, action: 'cancel' }]);
  });

  it('a failed answer re-enables the buttons', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    press(r, 'otp-primary');
    await act(async () => {
      presenter.pending[0]!.reject(new Error('E_OTP_REPORT_FAILED'));
    });
    expect(byId(r, 'otp-primary').props.disabled).toBe(false);
  });

  it('closes on null and calls onClose; shows the next request fresh', async () => {
    const presenter = new FakePresenter();
    const onClose = jest.fn();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} onClose={onClose} />);
    press(r, 'otp-primary');
    await act(async () => presenter.pending[0]!.resolve());

    presenter.publish(null);
    expect(visibleModal(r)).toBeNull();
    expect(onClose).toHaveBeenCalledTimes(1);

    presenter.publish(presentation('approve'));
    expect(visibleModal(r)).not.toBeNull();
    expect(textOf(byId(r, 'otp-title'))).toBe('Sign-in request');
    expect(byId(r, 'otp-primary').props.disabled).toBe(false);
  });

  it('a late failure of an earlier answer does not unlock the next request', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    press(r, 'otp-primary');
    presenter.publish(presentation('approve'));
    press(r, 'otp-primary');
    await act(async () => presenter.pending[0]!.reject(new Error('late')));
    expect(byId(r, 'otp-primary').props.disabled).toBe(true);
  });

  it('the next request replaces the current one in place', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);
    press(r, 'otp-primary');
    presenter.publish(presentation('code', { requestId: '01JD000000000000000000NEXT', code: '1234' }));
    expect(textOf(byId(r, 'otp-code'))).toBe('1234');
    expect(byId(r, 'otp-primary').props.disabled).toBe(false);
  });

  it('null presentation renders no visible modal', () => {
    const presenter = new FakePresenter();
    const r = render(<OtpModalView presenter={presenter} />);
    expect(visibleModal(r)).toBeNull();
    expect(r.toJSON()).toBeNull();
  });

  it('a decode failure collapses only the illustration and resets on the next presentation', async () => {
    const presenter = new FakePresenter();
    presenter.current = { ...presentation('approve'), logoUrl: LOGO };
    media.mockResolvedValue(LOCAL_DATA);
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);
    expect(media.mock.calls).toEqual([[LOGO, expect.any(String)], [IMAGE, expect.any(String)]]);
    expect(byId(r, 'otp-logo').props).toMatchObject({
      resizeMode: 'contain', accessible: false, source: { uri: LOCAL_DATA },
    });
    act(() => byId(r, 'otp-image').props.onError({ nativeEvent: { error: '404' } }));
    expect(queryById(r, 'otp-image')).toBeNull();
    expect(queryById(r, 'otp-logo')).not.toBeNull();
    expect(textOf(byId(r, 'otp-title'))).toBe('Sign-in request');
    presenter.publish({ ...presentation('approve'), logoUrl: LOGO });
    await shown(r);
    expect(queryById(r, 'otp-image')).not.toBeNull();
  });

  it('actions and the illustration stay available while the logo loads, and a stale logo is ignored', async () => {
    const presenter = new FakePresenter();
    presenter.current = { ...presentation('approve'), logoUrl: LOGO };
    let finishLogo: (value: string | null) => void = () => {};
    media
      .mockReturnValueOnce(new Promise(r => { finishLogo = r; }))
      .mockResolvedValueOnce(LOCAL_DATA)
      .mockRejectedValueOnce(new Error('native load failed'))
      .mockResolvedValueOnce(LOCAL_DATA);
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);
    expect(queryById(r, 'otp-logo')).toBeNull();
    expect(queryById(r, 'otp-image')).not.toBeNull();
    press(r, 'otp-primary');
    expect(presenter.answers).toHaveLength(1);
    const [, oldLogoId] = media.mock.calls[0]!;
    presenter.publish({ ...presentation('approve'), logoUrl: LOGO });
    await shown(r);
    expect(cancelMedia.mock.calls).toEqual([[oldLogoId]]);
    expect(media.mock.calls[2]?.[1]).not.toBe(oldLogoId);
    await act(async () => finishLogo(LOCAL_DATA));
    expect(queryById(r, 'otp-logo')).toBeNull();
    expect(queryById(r, 'otp-image')).not.toBeNull();
  });

  it.each(['closing', 'unmounting'])('cancels both pending slots when %s', async (reason) => {
    const presenter = new FakePresenter();
    presenter.current = { ...presentation('approve'), logoUrl: LOGO };
    const complete: Array<(value: string) => void> = [];
    media.mockImplementation(() => new Promise<string>((resolve) => { complete.push(resolve); }));
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);
    expect(media).toHaveBeenCalledTimes(2);

    if (reason === 'closing') {
      presenter.publish(null);
      expect(visibleModal(r)).toBeNull();
    } else {
      act(() => r.unmount());
      renderer = null;
    }

    const ids = media.mock.calls.map(([, id]) => id);
    expect(new Set(ids).size).toBe(2);
    expect(cancelMedia.mock.calls).toEqual(ids.map(id => [id]));
    await act(async () => complete.forEach(resolve => resolve(LOCAL_DATA)));
  });

  it('the countdown ticks every second and stops at 0:00', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code', { expiresAt: NOW / 1000 + 3 });
    const r = render(<OtpModalView presenter={presenter} />);
    expect(textOf(byId(r, 'otp-countdown'))).toBe('Expires in 0:03');
    act(() => {
      jest.advanceTimersByTime(1010);
    });
    expect(textOf(byId(r, 'otp-countdown'))).toBe('Expires in 0:02');
    act(() => {
      jest.advanceTimersByTime(5000);
    });
    expect(textOf(byId(r, 'otp-countdown'))).toBe('Expires in 0:00');
    expect(jest.getTimerCount()).toBe(0);
  });
});

describe('platform layout', () => {
  it('iOS wraps the screen in SafeAreaView and sets the status bar from the background', () => {
    Platform.OS = 'ios';
    const presenter = new FakePresenter();
    presenter.current = presentation('approve');
    const r = render(<OtpModalView presenter={presenter} />);
    expect(r.root.findAll((n) => n.type === 'SafeAreaView')).toHaveLength(1);
    const bar = r.root.find((n) => n.type === 'StatusBar');
    expect(bar.props.barStyle).toBe('light-content');
  });

  it('Android pads for the translucent status bar, uses the tonal code container, no StatusBar override', () => {
    Platform.OS = 'android';
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    expect(r.root.findAll((n) => n.type === 'SafeAreaView')).toHaveLength(0);
    expect(r.root.findAll((n) => n.type === 'StatusBar')).toHaveLength(0);
    const root = r.root.find((n) => n.type === 'View' && flat(n.props.style).paddingTop === 24);
    expect(flat(root.props.style).backgroundColor).toBe('#FFFFFF');
    let codeBox = byId(r, 'otp-code').parent!;
    while (codeBox.type !== 'View') codeBox = codeBox.parent!;
    expect(flat(codeBox.props.style).backgroundColor).toBe('#F0F5FF');
    expect(flat(byId(r, 'otp-code').props.style).fontFamily).toBe('monospace');
  });

  it('Android: start-aligned 28 sp headline; iOS: centred bold 28 pt title', () => {
    Platform.OS = 'android';
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    let r = render(<OtpModalView presenter={presenter} />);
    expect(flat(byId(r, 'otp-title').props.style)).toMatchObject({ fontSize: 28, fontWeight: '400' });
    expect(flat(byId(r, 'otp-title').props.style).textAlign).toBeUndefined();
    act(() => r.unmount());

    Platform.OS = 'ios';
    r = render(<OtpModalView presenter={presenter} />);
    expect(flat(byId(r, 'otp-title').props.style)).toMatchObject({
      fontSize: 28,
      fontWeight: '700',
      textAlign: 'center',
    });
    expect(flat(byId(r, 'otp-code').props.style)).toMatchObject({ fontSize: 44, fontWeight: '600' });
  });
});

describe('delivery gate', () => {
  it('mount subscribes, unmount unsubscribes', () => {
    const presenter = new FakePresenter();
    const r = render(<OtpModalView presenter={presenter} />);
    expect(presenter.listeners.size).toBe(1);
    act(() => r.unmount());
    renderer = null;
    expect(presenter.listeners.size).toBe(0);
    expect(presenter.unsubscribes).toBe(1);
  });

  it('SinchOtpModal subscribes to the process-wide presenter (opens the gate) and leaves on unmount', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    setOtpPresenter(presenter);
    try {
      expect(presenterSubscriberCount()).toBe(0);
      const r = render(<SinchOtpModal />);
      expect(presenterSubscriberCount()).toBe(1);
      expect(presenter.listeners.size).toBe(1);
      expect(visibleModal(r)).not.toBeNull();
      press(r, 'otp-primary');
      expect(presenter.answers[0]?.action).toBe('primary');
      act(() => r.unmount());
      renderer = null;
      expect(presenterSubscriberCount()).toBe(0);
      expect(presenter.listeners.size).toBe(0);
    } finally {
      setOtpPresenter(null);
    }
  });
});

// D31: the OTP screen blocks screenshots and recording while shown.
describe.each(['ios', 'android'] as const)('screen security on %s', (os) => {
  beforeEach(() => {
    Platform.OS = os;
  });

  const calls = () => secure.mock.calls.map((c) => c[0]);

  it('showing a request secures the screen, the Modal onShow passes the view tag', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    expect(secure).toHaveBeenCalledWith(true, -1);
    await shown(r);
    expect(secure).toHaveBeenLastCalledWith(true, 7);
  });

  it('answering and closing (null) restores', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    render(<OtpModalView presenter={presenter} />);
    expect(calls()).toEqual([true]);
    presenter.publish(null);
    expect(calls()).toEqual([true, false]);
    presenter.publish(presentation('approve'));
    expect(calls()).toEqual([true, false, true]);
  });

  it('unmounting while shown restores', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    act(() => r.unmount());
    renderer = null;
    expect(calls()).toEqual([true, false]);
  });

  it('an identity reset (presenter publishes null) restores; the next request secures again', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    render(<OtpModalView presenter={presenter} />);
    presenter.publish(null);
    expect(secure).toHaveBeenLastCalledWith(false, -1);
    presenter.publish(presentation('code', { requestId: '01JD000000000000000000NEXT' }));
    expect(secure).toHaveBeenLastCalledWith(true, -1);
  });

  it('a replacement request while shown does not toggle security', () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    render(<OtpModalView presenter={presenter} />);
    presenter.publish(presentation('approve'));
    expect(calls()).toEqual([true]);
  });

  it('the code is masked until the secure call has settled, then shown', async () => {
    let settle!: (captured: boolean) => void;
    secure.mockImplementation((on: boolean) =>
      on ? new Promise<boolean>((resolve) => (settle = resolve)) : Promise.resolve(false),
    );
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    expect(textOf(byId(r, 'otp-code'))).toBe('\u2022\u2022\u2022\u2022\u2022\u2022');
    expect(byId(r, 'otp-code').props.accessibilityLabel).toBe('Code hidden');
    expect(byId(r, 'otp-code').props.selectable).toBe(false);
    if (os === 'android') {
      // The first call (no tag yet) does not settle Android: the dialog window is secured in onShow.
      await act(async () => settle(false));
      expect(textOf(byId(r, 'otp-code'))).toBe('\u2022\u2022\u2022\u2022\u2022\u2022');
      act(() => visibleModal(r)!.props.onShow());
    }
    await act(async () => settle(false));
    expect(textOf(byId(r, 'otp-code'))).toBe('482913');
    expect(byId(r, 'otp-code').props.accessibilityLabel).toBe('Code 4 8 2 9 1 3');
  });

  it('approve mode has no code to mask', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('approve');
    const r = render(<OtpModalView presenter={presenter} />);
    expect(queryById(r, 'otp-code')).toBeNull();
  });

  it('captured=true from the promise masks the code, the event unmasks and masks again', async () => {
    secure.mockImplementation((on: boolean) => Promise.resolve(on));
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);
    const hidden = '\u2022\u2022\u2022\u2022\u2022\u2022';
    expect(textOf(byId(r, 'otp-code'))).toBe(hidden);

    act(() => fire('SinchPush:onOtpScreenCaptured', { captured: false }));
    expect(textOf(byId(r, 'otp-code'))).toBe('482913');
    act(() => fire('SinchPush:onOtpScreenCaptured', { captured: true }));
    expect(textOf(byId(r, 'otp-code'))).toBe(hidden);
  });

  it('stops listening for captured changes when hidden', async () => {
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    render(<OtpModalView presenter={presenter} />);
    expect((global as any).__sinchPushListenerCount()['SinchPush:onOtpScreenCaptured']).toBe(1);
    presenter.publish(null);
    expect((global as any).__sinchPushListenerCount()['SinchPush:onOtpScreenCaptured']).toBe(0);
  });

  it('a rejecting native call does not throw, unmasks nothing it should not, and still restores on close', async () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    secure.mockRejectedValue(new Error('boom'));
    const presenter = new FakePresenter();
    presenter.current = presentation('code');
    const r = render(<OtpModalView presenter={presenter} />);
    await shown(r);
    expect(textOf(byId(r, 'otp-code'))).toBe('482913');
    presenter.publish(null);
    await act(async () => {});
    expect(secure).toHaveBeenLastCalledWith(false, -1);
    expect(warn).toHaveBeenCalled();
    warn.mockRestore();
  });
});

it('keeps only the latest manager when the SDK modal onClose reenters initialize', async () => {
  const list = jest.spyOn(DefaultPushRepository.prototype, 'listPendingOtpRequests')
    .mockResolvedValue([presentation('approve').request]);
  const read = jest.spyOn(KeychainTokenStorage.prototype, 'read').mockImplementation(async function (this: unknown) {
    return { accessToken: (this as { service: string }).service } as any;
  });
  try {
    const latest = { ...baseConfig, clientID: 'latest' };
    let reentered: Promise<void> | undefined;
    const onClose = jest.fn(() => { reentered = sdk.initialize(latest); });
    const r = render(<SinchOtpModal onClose={onClose} />);
    await act(async () => {
      await sdk.initialize({ ...baseConfig, clientID: 'initial' });
      await jest.advanceTimersByTimeAsync(0);
    });
    expect(visibleModal(r)).not.toBeNull();

    list.mockClear().mockResolvedValue([]);
    await act(async () => {
      await sdk.initialize({ ...baseConfig, clientID: 'superseded' });
      await reentered;
      await jest.advanceTimersByTimeAsync(0);
      fire('SinchPush:onOtpHint', { messageId: 'new-hint' });
      await jest.advanceTimersByTimeAsync(0);
    });

    expect(onClose).toHaveBeenCalledTimes(1);
    expect(reentered).toBeDefined();
    expect(visibleModal(r)).toBeNull();
    expect((global as any).__sinchPushListenerCount()['SinchPush:onOtpHint']).toBe(1);
    expect(list.mock.calls).toEqual([
      [undefined, expect.stringContaining('.latest.')],
      ['new-hint', expect.stringContaining('.latest.')],
    ]);
  } finally {
    list.mockRestore();
    read.mockRestore();
  }
});
