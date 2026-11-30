// Every method of the TurboModule `Spec` must exist on all four native sides:
// iOS (RCT_EXPORT_METHOD), Android new architecture (override fun) and Android
// old architecture (@ReactMethod fun). A method missing on one platform shows up
// as a runtime "is not a function" on that platform only.

import * as fs from 'fs';
import * as path from 'path';

const root = path.join(__dirname, '..');
const read = (p: string) => fs.readFileSync(path.join(root, p), 'utf8');

function specMethods(): string[] {
  const src = read('src/NativeSinchPush.ts');
  const body = src.slice(src.indexOf('export interface Spec'));
  const end = body.indexOf('\n}\n');
  const names = new Set<string>();
  // A member starts a line at two-space indent: `name(` or `name<T>(`.
  for (const m of body.slice(0, end).matchAll(/^ {2}([A-Za-z_]\w*)\s*\(/gm)) names.add(m[1]!);
  return [...names];
}

const methods = specMethods();
const ios = read('ios/SinchPush.mm');
const newArch = read('android/src/newarch/java/com/sinchpush/SinchPushModule.kt');
const oldArch = read('android/src/oldarch/java/com/sinchpush/SinchPushModule.kt');

describe('native spec parity', () => {
  it('finds the spec methods', () => {
    expect(methods).toEqual(
      expect.arrayContaining([
        'getDeviceToken',
        'dismissOtpNotification',
        'getOtpTemplateCache',
        'setOtpTemplateCache',
        'loadOtpMedia',
        'cancelOtpMedia',
        'addListener',
        'removeListeners',
      ]),
    );
    expect(methods.length).toBeGreaterThanOrEqual(20);
  });

  // addListener / removeListeners are NativeEventEmitter plumbing, handled differently:
  //  - iOS inherits them from RCTEventEmitter (`- (void)addListener:` override, no
  //    RCT_EXPORT_METHOD);
  //  - Android new architecture must override them (the codegen Spec declares them);
  //  - Android old architecture has no @ReactMethod for them: RN 0.74's
  //    NativeEventEmitter only calls them on iOS. Pre-existing, not part of OTP.
  const emitter = new Set(['addListener', 'removeListeners']);

  it.each(methods.filter((m) => !emitter.has(m)))('%s is exported on iOS', (name) => {
    expect(ios).toMatch(new RegExp(`RCT_EXPORT_METHOD\\(${name}\\b`));
  });

  it.each(methods)('%s is overridden in the new-architecture Android module', (name) => {
    expect(newArch).toMatch(new RegExp(`override fun ${name}\\(`));
  });

  it.each(methods.filter((m) => !emitter.has(m)))('%s is a @ReactMethod in the old-architecture module', (name) => {
    expect(oldArch).toMatch(new RegExp(`@ReactMethod\\s+fun ${name}\\(`));
  });

  it('iOS handles the emitter methods through RCTEventEmitter', () => {
    expect(ios).toMatch(/- \(void\)addListener:/);
    expect(ios).toMatch(/- \(void\)removeListeners:|RCTEventEmitter/);
  });

  it('old-architecture Android declares no emitter methods (iOS-only plumbing in RN 0.74)', () => {
    // Guard: if someone adds one, the per-method check above should cover it too.
    for (const name of emitter) {
      expect(oldArch.includes(`fun ${name}(`)).toBe(false);
    }
  });
});
