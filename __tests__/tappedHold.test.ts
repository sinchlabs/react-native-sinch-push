// H19 (tapped messages): a tap that arrives while no push handler is subscribed is held in JS and delivered once, in
// order, to the next push handler. The in-app message handler does not count and does not take it.

import { baseConfig, flush, identity, loadSdk, logIn, type SdkUnderTest } from './sdkTestKit';

const EVENT = 'SinchPush:onPushReceived';

function fire(payload: any): void {
  (global as any).__fireSinchPushEvent(EVENT, payload);
}

function tap(id: string): any {
  return { data: { 'sinch.push.message_id': id }, source: 'apns', title: `t-${id}`, tapped: true };
}

function ids(messages: any[]): string[] {
  return messages.map((m) => m.data['sinch.push.message_id']);
}

function load(): SdkUnderTest {
  return loadSdk();
}

describe('taps held while no push handler is subscribed', () => {
  it('a tap with no push subscriber is delivered once to the next one', () => {
    const t = load();
    // A first handler was mounted and is gone again: the host unmounted its push screen.
    const first = t.sdk.onPushReceiveHandler(() => {});
    first.remove();
    fire(tap('m1'));

    const seen: any[] = [];
    const sub = t.sdk.onPushReceiveHandler((m) => seen.push(m));
    expect(ids(seen)).toEqual(['m1']);
    expect(seen[0]).toMatchObject({ tapped: true, title: 't-m1', source: 'apns' });

    // Gone once delivered: not replayed to a later subscriber, nor again to this one.
    const later: any[] = [];
    t.sdk.onPushReceiveHandler((m) => later.push(m));
    expect(later).toEqual([]);
    expect(ids(seen)).toEqual(['m1']);
    sub.remove();
  });

  it('delivers several held taps oldest first, before anything newer', () => {
    const t = load();
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire(tap('m1'));
    fire(tap('m2'));
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    fire(tap('m3'));
    expect(ids(seen)).toEqual(['m1', 'm2', 'm3']);
  });

  it('holds only taps: a receipt with no subscriber is not kept', () => {
    const t = load();
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire({ data: { 'sinch.push.message_id': 'r1' }, source: 'apns' });
    fire(tap('m1'));
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    expect(ids(seen)).toEqual(['m1']);
  });

  it('a tap while a push handler is subscribed is delivered to it and not held', () => {
    const t = load();
    const a: any[] = [];
    const subA = t.sdk.onPushReceiveHandler((m) => a.push(m));
    fire(tap('m1'));
    expect(ids(a)).toEqual(['m1']);
    subA.remove();
    const b: any[] = [];
    t.sdk.onPushReceiveHandler((m) => b.push(m));
    expect(b).toEqual([]);
  });

  it('an in-app handler subscribed first does not swallow the tap', () => {
    const t = load();
    const inApp = jest.fn();
    t.sdk.onInAppMessageHandler(inApp);
    fire(tap('m1'));
    expect(inApp).not.toHaveBeenCalled(); // no protobufPayload: it filters the tap out, as before

    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    expect(ids(seen)).toEqual(['m1']);
    expect(seen[0].tapped).toBe(true);
  });

  it('an in-app handler subscribed later gets none of the held taps', () => {
    const t = load();
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire(tap('m1'));
    const inApp = jest.fn();
    t.sdk.onInAppMessageHandler(inApp);
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    expect(ids(seen)).toEqual(['m1']);
    expect(inApp).not.toHaveBeenCalled();
  });

  it('keeps at most 20, dropping the oldest', () => {
    const t = load();
    t.sdk.onPushReceiveHandler(() => {}).remove();
    for (let i = 0; i < 23; i++) fire(tap(`m${i}`));
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    expect(seen).toHaveLength(20);
    expect(ids(seen)[0]).toBe('m3');
    expect(ids(seen)[19]).toBe('m22');
  });

  it('removing a subscription twice is harmless and it receives nothing afterwards', () => {
    const t = load();
    const seen: any[] = [];
    const sub = t.sdk.onPushReceiveHandler((m) => seen.push(m));
    sub.remove();
    sub.remove();
    fire(tap('m1'));
    expect(seen).toEqual([]);
  });

  it('holds a cold-start tap until initialization has checked stored authorization', async () => {
    const t = load();
    const keychain = require('react-native-keychain');
    let finishRead!: () => void;
    const reading = new Promise<void>((resolve) => { finishRead = resolve; });
    const read = keychain.getGenericPassword;
    const readSpy = jest.spyOn(keychain, 'getGenericPassword').mockImplementation(async (opts) => {
      await reading;
      return read(opts);
    });
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));

    await t.sdk.initialize(baseConfig);
    fire(tap('cold-start'));
    expect(seen).toEqual([]);
    finishRead();
    await flush();

    expect(ids(seen)).toEqual(['cold-start']);
    readSpy.mockRestore();
  });

  it('drops held taps synchronously when initialize switches accounts', async () => {
    const t = load();
    await logIn(t);
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire(tap('old-account'));
    const initializing = t.sdk.initialize({ ...baseConfig, projectID: 'other-project' });

    fire(tap('during-account-switch'));
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    expect(seen).toEqual([]);
    await initializing;
    await flush();
    expect(seen).toEqual([]);
  });

  it('does not replay the old user’s tap to a handler mounted during sign-in', async () => {
    const t = load();
    await logIn(t);
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire(tap('old-user'));
    const signingIn = t.sdk.setIdentity({ userID: 'bob', signedUserID: 'sig-2' });

    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    await signingIn;
    expect(seen).toEqual([]);
  });

  it('discards an outgoing tap received while the new owner’s Subscribe is pending', async () => {
    const t = load();
    await logIn(t);
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    let finishSubscribe!: () => void;
    const subscribing = new Promise<void>((resolve) => { finishSubscribe = resolve; });
    t.send.mockReturnValueOnce(subscribing);
    const setting = t.sdk.setIdentity({ userID: 'bob', signedUserID: 'sig-2' });
    await flush();
    expect(t.send).toHaveBeenCalledTimes(1);

    fire(tap('late-alice'));
    finishSubscribe();
    await setting;
    fire(tap('bob'));

    expect(ids(seen)).toEqual(['bob']);
  });

  it('preserves the rest of the held batch when a callback signs in as the same owner', async () => {
    const t = load();
    await logIn(t);
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire(tap('first'));
    fire(tap('second'));
    fire(tap('third'));

    const seen: any[] = [];
    let setting: Promise<void> | undefined;
    t.sdk.onPushReceiveHandler((m) => {
      seen.push(m);
      if (seen.length === 1) {
        setting = t.sdk.setIdentity(identity);
        fire(tap('fourth'));
      }
    });
    expect(setting).toBeDefined();
    expect(ids(seen)).toEqual(['first']);
    await setting;

    expect(ids(seen)).toEqual(['first', 'second', 'third', 'fourth']);
  });

  it("a logout drops the held taps: the previous user's content never reaches the next handler", async () => {
    const t = load();
    await logIn(t);
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire(tap('m-alice'));
    await t.sdk.removeIdentity(identity);
    await flush();
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    expect(seen).toEqual([]);
  });

  it('a different user signing in drops the held taps; the same user re-signing keeps them', async () => {
    const t = load();
    await logIn(t);
    t.sdk.onPushReceiveHandler(() => {}).remove();
    fire(tap('m-1'));
    await t.sdk.setIdentity(identity);
    await flush();
    const same: any[] = [];
    t.sdk.onPushReceiveHandler((m) => same.push(m)).remove();
    expect(ids(same)).toEqual(['m-1']);

    fire(tap('m-2'));
    await t.sdk.setIdentity({ userID: 'bob', signedUserID: 'sig-2' });
    await flush();
    const other: any[] = [];
    t.sdk.onPushReceiveHandler((m) => other.push(m));
    expect(other).toEqual([]);
  });
});
