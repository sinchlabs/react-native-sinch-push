// `<SinchOtpModal />`: the SDK's full-screen OTP screen (N3; CONTRACT D18, D20;
// part 3 §3.3). Mounted once by the host. Subscribing to the presenter opens
// the manager's delivery gate; the screen shows one request at a time and
// closes when the presenter publishes `null` or the next request.
//
// Everything drawn comes from `buildOtpViewModel` (pure, tested on its own);
// this file only lays it out per platform: iOS like a SwiftUI full-screen cover
// (centred, SF, capsule buttons), Android like a Material 3 full-screen dialog
// (start-aligned headline, tonal code container, pill buttons).

import React, { useEffect, useMemo, useRef, useState } from 'react';
import {
  ActivityIndicator,
  Dimensions,
  findNodeHandle,
  Image,
  Modal,
  Platform,
  Pressable,
  SafeAreaView,
  ScrollView,
  StatusBar,
  StyleSheet,
  Text,
  View,
  type LayoutChangeEvent,
} from 'react-native';

import { requestOtpMedia, subscribeToOtpScreenCaptured } from '../api/eventBus';
import { getOtpPresenter } from './presenter';
import { setOtpScreenSecure } from './screenSecurity';
import {
  androidNavigationInset,
  buildOtpViewModel,
  countdownView,
  type OtpButtonView,
  type OtpCodeView,
  type OtpViewModel,
} from './otpViewModel';
import type { OtpAction, OtpPresentation, OtpPresenter } from './types';

export interface SinchOtpModalProps {
  /** Called after the screen closes (the request was answered, expired or replaced by nothing). */
  onClose?: () => void;
  /** Called when the built-in screen shows a request. Receives only its id. */
  onShown?: (requestId: string) => void;
}

export interface OtpModalViewProps extends SinchOtpModalProps {
  presenter: OtpPresenter;
}

/** Ticks on every change of the displayed countdown second. */
function useCountdownNow(expiresAt: number | null): number {
  const [now, setNow] = useState(() => Date.now());
  useEffect(() => {
    if (expiresAt == null) return undefined;
    let timer: ReturnType<typeof setTimeout> | undefined;
    const schedule = () => {
      const current = Date.now();
      setNow(current);
      const { remainingSeconds, msToNextTick } = countdownView(expiresAt, current);
      if (remainingSeconds > 0) timer = setTimeout(schedule, msToNextTick + 5);
    };
    schedule();
    return () => {
      if (timer) clearTimeout(timer);
    };
  }, [expiresAt]);
  return now;
}

export function OtpModalView({ presenter, onClose, onShown }: OtpModalViewProps): React.ReactElement | null {
  // The last request stays drawn while the modal slides out.
  const [{ presentation, shown, generation }, setScreen] = useState<{
    presentation: OtpPresentation | null;
    shown: OtpPresentation | null;
    generation: number;
  }>({ presentation: null, shown: null, generation: 0 });
  const [busy, setBusyState] = useState<OtpAction | null>(null);
  // The request being answered, set synchronously, so a double tap cannot
  // answer twice and a late failure of an old request cannot unlock the next.
  const answeringRef = useRef<OtpPresentation | null>(null);
  const latestPresentation = useRef<OtpPresentation | null>(null);
  const setBusy = (next: OtpAction | null, target: OtpPresentation | null = null) => {
    answeringRef.current = target;
    setBusyState(next);
  };
  const onCloseRef = useRef(onClose);
  onCloseRef.current = onClose;
  const onShownRef = useRef(onShown);
  onShownRef.current = onShown;
  const mounted = useRef(true);

  useEffect(() => {
    mounted.current = true;
    const unsubscribe = presenter.subscribe((next) => {
      if (!mounted.current) return;
      const was = latestPresentation.current;
      latestPresentation.current = next;
      setScreen((screen) => ({
        presentation: next,
        shown: next ?? screen.shown,
        generation: was === next ? screen.generation : screen.generation + 1,
      }));
      if (was !== next) setBusy(null);
      if (was && !next) onCloseRef.current?.();
    });
    return () => {
      mounted.current = false;
      latestPresentation.current = null;
      unsubscribe();
    };
  }, [presenter]);

  useEffect(() => {
    if (presentation) onShownRef.current?.(presentation.request.requestId);
  }, [presentation]);

  // Screen security (D31): on while the modal is visible, off when it hides and on unmount. The code
  // stays masked until the secure call has settled for this showing (Android: the call made in
  // `onShow`, once the dialog window exists), and while iOS reports the screen as captured.
  const visible = presentation !== null;
  const [secured, setSecured] = useState(false);
  const [captured, setCaptured] = useState(false);
  const rootRef = useRef<View>(null);
  const onShowRef = useRef<(() => void) | null>(null);
  useEffect(() => {
    if (!visible) return undefined;
    let live = true;
    setSecured(false);
    setCaptured(false);
    const apply = (viewTag: number, settles: boolean) => {
      void setOtpScreenSecure(true, viewTag).then((isCaptured) => {
        if (!live) return;
        setCaptured(isCaptured);
        if (settles) setSecured(true);
      });
    };
    onShowRef.current = () => apply((rootRef.current && findNodeHandle(rootRef.current)) || -1, true);
    apply(-1, Platform.OS !== 'android');
    const subscription = subscribeToOtpScreenCaptured((isCaptured) => {
      if (live) setCaptured(isCaptured);
    });
    return () => {
      live = false;
      onShowRef.current = null;
      subscription.remove();
      void setOtpScreenSecure(false, -1);
    };
  }, [visible]);
  const masked = !visible || !secured || captured;

  const now = useCountdownNow(presentation ? presentation.request.expiresAt : null);
  const vm = useMemo(
    () => (shown ? buildOtpViewModel(shown, now) : null),
    [shown, now],
  );

  if (!vm) return null;

  const answer = (action: OtpAction) => {
    if (answeringRef.current || !presentation || latestPresentation.current !== presentation) return;
    const requestId = presentation.request.requestId;
    setBusy(action, presentation);
    presenter.answer(requestId, action).catch(() => {
      // The manager publishes the next state (closed on expiry or a repeat
      // answer); if it keeps this request up, let the user try again.
      if (mounted.current && answeringRef.current === presentation) setBusy(null);
    });
  };

  const isAndroid = Platform.OS === 'android';
  const Screen = isAndroid ? AndroidScreen : IosScreen;

  return (
    <Modal
      visible={presentation !== null}
      presentationStyle="fullScreen"
      animationType="slide"
      transparent={false}
      statusBarTranslucent={isAndroid}
      hardwareAccelerated
      onShow={() => onShowRef.current?.()}
      onRequestClose={() => answer('cancel')}
    >
      {/* iOS only: on Android the modal is its own dialog window and a
          StatusBar here would restyle the host activity underneath. */}
      {isAndroid ? null : <StatusBar barStyle={vm.statusBarStyle} animated />}
      <Screen
        rootRef={rootRef}
        masked={masked}
        vm={vm}
        busy={busy}
        onAnswer={answer}
        media={visible ? <OtpMedia key={generation} logoUrl={vm.logoUrl} imageUrl={vm.imageUrl} /> : null}
      />
    </Modal>
  );
}

/** The SDK modal bound to the process-wide presenter. Mount once, near the app root. */
export const SinchOtpModal: React.ComponentType<SinchOtpModalProps> = (props) => (
  <OtpModalView presenter={getOtpPresenter()} {...props} />
);

// ------------------------------------------------------------------ screens

interface ScreenProps {
  vm: OtpViewModel;
  busy: OtpAction | null;
  onAnswer: (action: OtpAction) => void;
  media: React.ReactNode;
  masked: boolean;
  rootRef: React.RefObject<View>;
}

function IosScreen({ vm, busy, onAnswer, media, masked, rootRef }: ScreenProps) {
  const secondary = { color: vm.secondaryTextColor };
  return (
    <SafeAreaView style={[s.fill, { backgroundColor: vm.backgroundColor }]} accessibilityViewIsModal>
      <View ref={rootRef} style={s.column}>
        <ScrollView
          style={s.fill}
          contentContainerStyle={ios.body}
          bounces={false}
          showsVerticalScrollIndicator={false}
        >
          {media}
          <Text
            testID="otp-title"
            accessibilityRole="header"
            style={[ios.title, { color: vm.textColor }]}
          >
            {vm.title}
          </Text>
          {vm.subtitle ? (
            <Text testID="otp-subtitle" style={[ios.subtitle, secondary]}>
              {vm.subtitle}
            </Text>
          ) : null}
          {vm.code ? (
            <>
              <CodeText code={vm.code} masked={masked} style={[ios.code, { color: vm.textColor }]} groupGap={12} />
              <Countdown vm={vm} style={[ios.countdown, secondary]} withClock />
            </>
          ) : (
            <Countdown vm={vm} style={[ios.countdown, secondary]} gap={24} withClock />
          )}
        </ScrollView>
        <View style={ios.buttons}>
          <OtpButton id="otp-primary" view={vm.primary} action="primary" busy={busy} onAnswer={onAnswer} />
          <OtpButton id="otp-cancel" view={vm.cancel} action="cancel" busy={busy} onAnswer={onAnswer} />
        </View>
      </View>
    </SafeAreaView>
  );
}

function AndroidScreen({ vm, busy, onAnswer, media, masked, rootRef }: ScreenProps) {
  const [rootHeight, setRootHeight] = useState(0);
  const secondary = { color: vm.secondaryTextColor };
  const statusBar = StatusBar.currentHeight ?? 24;
  const screen = Dimensions.get('screen');
  const window = Dimensions.get('window');
  const bottomInset = androidNavigationInset(rootHeight, screen.height, window.height, statusBar);
  const onLayout = (e: LayoutChangeEvent) => setRootHeight(e.nativeEvent.layout.height);

  return (
    <View
      style={[s.fill, { backgroundColor: vm.backgroundColor, paddingTop: statusBar }]}
      onLayout={onLayout}
      ref={rootRef}
    >
      <View style={s.column}>
        <ScrollView
          style={s.fill}
          contentContainerStyle={android.body}
          overScrollMode="never"
          showsVerticalScrollIndicator={false}
        >
          {media}
          <Text
            testID="otp-title"
            accessibilityRole="header"
            style={[android.title, { color: vm.textColor }]}
          >
            {vm.title}
          </Text>
          {vm.subtitle ? (
            <Text testID="otp-subtitle" style={[android.subtitle, secondary]}>
              {vm.subtitle}
            </Text>
          ) : null}
          {vm.code ? (
            <View style={[android.codeBox, { backgroundColor: vm.tonalContainerColor }]}>
              <CodeText code={vm.code} masked={masked} style={[android.code, { color: vm.textColor }]} groupGap={14} />
              <Countdown vm={vm} style={[android.countdown, { color: vm.tonalSecondaryTextColor }]} />
            </View>
          ) : (
            <Countdown
              vm={vm}
              style={[android.countdown, secondary]}
              gap={24}
              align="flex-start"
            />
          )}
        </ScrollView>
        <View style={[android.buttons, { paddingBottom: 24 + bottomInset }]}>
          <OtpButton id="otp-primary" view={vm.primary} action="primary" busy={busy} onAnswer={onAnswer} />
          <OtpButton id="otp-cancel" view={vm.cancel} action="cancel" busy={busy} onAnswer={onAnswer} />
        </View>
      </View>
    </View>
  );
}

// ------------------------------------------------------------------- pieces

function OtpMedia({ logoUrl, imageUrl }: Pick<OtpViewModel, 'logoUrl' | 'imageUrl'>) {
  const layout = Platform.OS === 'android' ? android : ios;
  return (
    <>
      {logoUrl ? <MediaSlot id="otp-logo" url={logoUrl} style={layout.logo} /> : null}
      {imageUrl ? <MediaSlot id="otp-image" url={imageUrl} style={layout.image} /> : null}
    </>
  );
}

function MediaSlot({
  id,
  url,
  style,
}: {
  id: string;
  url: string;
  style: React.ComponentProps<typeof Image>['style'];
}) {
  const [uri, setUri] = useState<string | null>(null);
  useEffect(() => {
    let active = true;
    // The native bridge handles TLS and redirects. Image only receives a local data URI.
    const request = requestOtpMedia(url);
    void request.result
      .then((data) => {
        if (active && /^data:image\/(?:png|jpeg|gif|webp);base64,/.test(data ?? '')) setUri(data);
      })
      .catch(() => {});
    return () => {
      active = false;
      request.cancel();
    };
  }, [url]);
  if (!uri) return null;
  return (
    <Image
      testID={id}
      source={{ uri }}
      style={style}
      resizeMode="contain"
      accessible={false}
      accessibilityIgnoresInvertColors
      onError={() => setUri(null)}
    />
  );
}

/**
 * The code, one selectable Text. Groups are spaced with extra tracking on the
 * last digit of each group instead of a space character, so a long-press copy
 * gives the bare digits the website expects.
 */
function CodeText({
  code,
  masked,
  style,
  groupGap,
}: {
  code: OtpCodeView;
  /** Dots instead of digits (the screen is not secured yet, or is being captured). */
  masked: boolean;
  style: React.ComponentProps<typeof Text>['style'];
  groupGap: number;
}) {
  const last = code.groups.length - 1;
  // Android's adjustsFontSizeToFit mis-measures nested spans with letterSpacing and shrinks the
  // code to a few pixels (seen on an API 36 emulator), so Android gets a fixed size that fits
  // 10 digits instead: 40 sp, 32 sp above 8 digits, font scale capped at 1.1.
  const android = Platform.OS === 'android';
  const digits = code.groups.join('').length;
  return (
    <Text
      testID="otp-code"
      selectable={!masked}
      numberOfLines={1}
      adjustsFontSizeToFit={!android}
      minimumFontScale={0.6}
      maxFontSizeMultiplier={android ? 1.1 : 1.4}
      accessibilityLabel={masked ? 'Code hidden' : code.accessibilityLabel}
      style={android && digits > 8 ? [style, { fontSize: 32, lineHeight: 40 }] : style}
    >
      {(masked ? code.groups.map((g) => '\u2022'.repeat(g.length)) : code.groups).map((group, i) =>
        i === last ? (
          group
        ) : (
          <React.Fragment key={i}>
            {group.slice(0, -1)}
            <Text style={{ letterSpacing: groupGap }}>{group.slice(-1)}</Text>
          </React.Fragment>
        ),
      )}
    </Text>
  );
}

function Countdown({
  vm,
  style,
  withClock = false,
  gap = 0,
  align = 'center',
}: {
  vm: OtpViewModel;
  style: React.ComponentProps<typeof Text>['style'];
  withClock?: boolean;
  /** Space above the row. */
  gap?: number;
  align?: 'center' | 'flex-start';
}) {
  const color = vm.secondaryTextColor;
  return (
    <View
      style={[s.countdownRow, { marginTop: gap, justifyContent: align }]}
      accessible
      accessibilityLabel={vm.countdown.accessibilityLabel}
    >
      {withClock ? (
        <View style={[clock.face, { borderColor: color }]}>
          <View style={[clock.hourHand, { backgroundColor: color }]} />
          <View style={[clock.minuteHand, { backgroundColor: color }]} />
        </View>
      ) : null}
      <Text testID="otp-countdown" style={[style, s.tabular]} maxFontSizeMultiplier={2}>
        {vm.countdown.text}
      </Text>
    </View>
  );
}

function OtpButton({
  id,
  view,
  action,
  busy,
  onAnswer,
}: {
  id: string;
  view: OtpButtonView;
  action: OtpAction;
  busy: OtpAction | null;
  onAnswer: (action: OtpAction) => void;
}) {
  const isAndroid = Platform.OS === 'android';
  const disabled = busy !== null;
  const loading = busy === action;
  const shape = isAndroid ? android.button : ios.button;
  return (
    <Pressable
      testID={id}
      accessibilityRole="button"
      accessibilityLabel={view.text}
      accessibilityState={{ disabled, busy: loading }}
      disabled={disabled}
      onPress={() => onAnswer(action)}
      android_ripple={{ color: view.pressedColor }}
      style={({ pressed }) => [
        shape,
        {
          backgroundColor: view.backgroundColor,
          borderColor: view.borderColor ?? 'transparent',
          borderWidth: view.borderColor ? (isAndroid ? 1 : 1.5) : 0,
        },
        disabled && !loading ? s.dimmed : null,
        pressed && !isAndroid ? s.pressedIos : null,
      ]}
    >
      {loading ? (
        <ActivityIndicator color={view.labelColor} />
      ) : (
        <Text
          maxFontSizeMultiplier={1.8}
          style={[isAndroid ? android.buttonLabel : ios.buttonLabel, { color: view.labelColor }]}
        >
          {view.text}
        </Text>
      )}
    </Pressable>
  );
}

// ------------------------------------------------------------------- styles

const s = StyleSheet.create({
  fill: { flex: 1 },
  // 24 pt/dp side insets, at most 480 wide, centred (tablets).
  column: { flex: 1, width: '100%', maxWidth: 480, alignSelf: 'center', paddingHorizontal: 24 },
  countdownRow: { flexDirection: 'row', alignItems: 'center', justifyContent: 'center' },
  tabular: { fontVariant: ['tabular-nums'] },
  dimmed: { opacity: 0.45 },
  pressedIos: { opacity: 0.72 },
});

// iOS: a SwiftUI full-screen cover. Title `.title.bold` 28, subtitle `.body`
// 17 secondary, code 44 semibold monospaced digits, 50 pt capsule buttons.
const ios = StyleSheet.create({
  body: { flexGrow: 1, alignItems: 'center', paddingTop: 56, paddingBottom: 24 },
  logo: { width: '60%', maxWidth: 200, height: 56, marginBottom: 24 },
  image: { width: '100%', maxWidth: 320, height: 120, marginBottom: 24 },
  title: {
    fontSize: 28,
    lineHeight: 34,
    fontWeight: '700',
    letterSpacing: 0.36,
    textAlign: 'center',
    marginBottom: 8,
  },
  subtitle: { fontSize: 17, lineHeight: 22, letterSpacing: -0.41, textAlign: 'center', maxWidth: 320 },
  code: {
    fontSize: 44,
    lineHeight: 52,
    fontWeight: '600',
    fontVariant: ['tabular-nums'],
    letterSpacing: 1,
    textAlign: 'center',
    marginTop: 40,
    marginBottom: 12,
  },
  countdown: { fontSize: 15, lineHeight: 20, letterSpacing: -0.24, marginLeft: 6 },
  buttons: { gap: 12, paddingTop: 12, paddingBottom: 8 },
  button: {
    minHeight: 50,
    borderRadius: 25,
    paddingHorizontal: 20,
    alignItems: 'center',
    justifyContent: 'center',
  },
  buttonLabel: { fontSize: 17, fontWeight: '600', letterSpacing: -0.41, textAlign: 'center' },
});

// Android: Material 3 full-screen layout. Headline 28 sp start-aligned, body
// large 16 sp, code 40 sp monospace in a tonal container, 48 dp pill buttons.
const android = StyleSheet.create({
  body: { flexGrow: 1, paddingTop: 40, paddingBottom: 24 },
  logo: { width: '60%', maxWidth: 200, height: 56, marginBottom: 24 },
  image: { width: '100%', maxWidth: 320, height: 120, marginBottom: 24 },
  title: { fontSize: 28, lineHeight: 36, fontWeight: '400', marginBottom: 12 },
  subtitle: { fontSize: 16, lineHeight: 24, letterSpacing: 0.5 },
  codeBox: {
    marginTop: 32,
    borderRadius: 20,
    paddingTop: 24,
    paddingBottom: 18,
    paddingHorizontal: 16,
    alignItems: 'center',
  },
  code: {
    fontSize: 40,
    lineHeight: 48,
    fontFamily: 'monospace',
    fontWeight: '500',
    letterSpacing: 3,
    textAlign: 'center',
    marginBottom: 12,
  },
  countdown: { fontSize: 14, lineHeight: 20, letterSpacing: 0.25 },
  buttons: { gap: 12, paddingTop: 12 },
  button: {
    minHeight: 48,
    borderRadius: 24,
    paddingHorizontal: 24,
    alignItems: 'center',
    justifyContent: 'center',
    overflow: 'hidden',
  },
  buttonLabel: { fontSize: 14, lineHeight: 20, fontWeight: '500', letterSpacing: 0.1, textAlign: 'center' },
});

// A 13 pt clock drawn with views (the mockup's clock glyph), no icon font.
// Hands are positioned inside the 9.8 pt box within the 1.6 pt ring.
const clock = StyleSheet.create({
  face: { width: 13, height: 13, borderRadius: 6.5, borderWidth: 1.6 },
  minuteHand: { position: 'absolute', left: 4.1, top: 1.5, width: 1.6, height: 4.2, borderRadius: 0.8 },
  hourHand: { position: 'absolute', left: 4.1, top: 4.1, width: 3.4, height: 1.6, borderRadius: 0.8 },
});
