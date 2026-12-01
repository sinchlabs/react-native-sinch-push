const Platform = { OS: 'ios', select: (obj: any) => obj.ios ?? obj.default };
const installationId = '3f2504e0-4f89-41d3-9a0c-0305e82c3301';
// The persisted relay switch, as a plain flag: off until something opts in.
let relayEnabled = false;
const NativeModules = {
  SinchPush: {
    setRelayEnabled: async (enabled: boolean) => {
      relayEnabled = enabled;
    },
    isRelayEnabled: async () => relayEnabled,
    getDeviceToken: async () => ({}),
    registerForToken: async () => undefined,
    getInstallationId: async () => installationId,
    getDeviceInfo: async () => ({
      installationId,
      platform: 'ios',
      osVersion: '17.5',
      sdkVersion: 'rn-sinch-push/1.1.0',
      bundleId: 'com.example.app',
      backgroundService: 'UNSUPPORTED',
    }),
    getReportOutbox: async () => [],
    removeReportOutboxEntries: async () => undefined,
    clearReportOutbox: async () => undefined,
    configureSharedReports: async () => undefined,
    setSharedReportSession: async () => undefined,
    dismissOtpNotification: async () => undefined,
    consumeLaunchOtpHint: async () => null,
    getOtpTemplateCache: async () => null,
    setOtpTemplateCache: async () => undefined,
    loadOtpMedia: async (_url: string, _requestId: string): Promise<string | null> => null,
    cancelOtpMedia: (_requestId: string) => {},
    setOtpScreenSecure: async () => false,
    configureE2ee: async () => undefined,
    configureE2eeWithoutExtension: async () => undefined,
    bindE2eeIdentity: async () => undefined,
    getE2eeKey: async () => null,
    confirmE2eeKey: async () => undefined,
    confirmE2eeWithdraw: async () => undefined,
    clearE2eeKeys: async () => undefined,
    consumeE2eeResubscribe: async () => false,
    addListener: () => {},
    removeListeners: () => {},
  },
};
type AppStateListener = (state: string) => void;
const appStateListeners: AppStateListener[] = [];
const AppState = {
  currentState: 'active',
  addEventListener(_type: 'change', listener: AppStateListener) {
    appStateListeners.push(listener);
    return {
      remove() {
        const i = appStateListeners.indexOf(listener);
        if (i >= 0) appStateListeners.splice(i, 1);
      },
    };
  },
};
type Listener = (event: string, payload: any) => void;
const globalListeners: Record<string, Listener[]> = {};
function NativeEventEmitter(_module?: unknown) {
  return {
    addListener(event: string, listener: Listener) {
      (globalListeners[event] ||= []).push(listener);
      return {
        remove() {
          const list = globalListeners[event] || [];
          const i = list.indexOf(listener);
          if (i >= 0) list.splice(i, 1);
        },
      };
    },
    removeAllListeners(event?: string) { if (event) delete globalListeners[event]; else for (const k of Object.keys(globalListeners)) delete globalListeners[k]; },
    emit(event: string, payload: any) { (globalListeners[event] || []).forEach((l) => l(event, payload)); },
  };
}
(global as any).__fireSinchPushEvent = (event: string, payload: any) => { (globalListeners[event] || []).forEach((l) => l(payload)); };
(global as any).__sinchPushListenerCount = () => Object.fromEntries(Object.entries(globalListeners).map(([k, v]) => [k, v.length]));
(global as any).__setAppState = (state: string) => {
  AppState.currentState = state;
  appStateListeners.slice().forEach((l) => l(state));
};
(global as any).__sinchPushAppStateListenerCount = () => appStateListeners.length;
// Minimal UI surface so modules that define styles at load time (src/otp/OtpModal.tsx, pulled
// in through src/index.tsx) import cleanly; rendering tests use ./react-native-ui.tsx instead.
const StyleSheet = { create: <T,>(s: T): T => s, flatten: (s: any) => s, hairlineWidth: 1 };
const uiStub = (name: string) => name;
const StatusBar = Object.assign(uiStub('StatusBar'), { currentHeight: 0 });
const Dimensions = { get: () => ({ width: 390, height: 844, scale: 3, fontScale: 1 }) };
const PixelRatio = { get: () => 3, getFontScale: () => 1, roundToNearestPixel: (n: number) => n };
module.exports = {
  Platform, NativeModules, NativeEventEmitter, AppState, StyleSheet, StatusBar, Dimensions, PixelRatio,
  I18nManager: { getConstants: () => ({ localeIdentifier: 'en_US' }) },
  Settings: { get: (_key: string): unknown => undefined },
  View: uiStub('View'), Text: uiStub('Text'), Image: uiStub('Image'), Modal: uiStub('Modal'),
  Pressable: uiStub('Pressable'), ScrollView: uiStub('ScrollView'), SafeAreaView: uiStub('SafeAreaView'),
  ActivityIndicator: uiStub('ActivityIndicator'),
  useWindowDimensions: () => Dimensions.get(),
};
