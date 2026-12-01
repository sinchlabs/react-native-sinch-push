// E2EE in JS (R5, part 4 section 2.3): Subscribe carries the key, pending/confirm/withdraw, the
// fingerprint, the identity hooks, the resubscribe flag and the S8 guard. Decryption is native
// only; JS sees public keys and nothing else.

import { create, toBinary } from '@bufbuild/protobuf';
import { SubscribeRequestSchema } from '../src/generated/sinch/push/sdk/v1beta1/sdk_pb';
import { base64ToBytes, parseE2eeKeyOffer } from '../src/api/e2eeKey';
import { subscribeFingerprint } from '../src/api/deviceInfo';
import { resetE2eeGuardWarning, stripSealedKeys } from '../src/api/e2eeGuard';
import { baseConfig, flush, identity, loadSdk, type SdkUnderTest } from './sdkTestKit';

// A JWT whose payload is {"appId":"app-1","uuid":"u-1"} (signature irrelevant: never verified here).
function jwtWith(claims: Record<string, unknown>): string {
  const b64 = (o: unknown) =>
    Buffer.from(JSON.stringify(o)).toString('base64').replace(/=+$/, '').replace(/\+/g, '-').replace(/\//g, '_');
  return `${b64({ alg: 'none' })}.${b64(claims)}.sig`;
}

const PUBLIC_KEY = new Uint8Array(32).map((_, i) => i + 1);
const PUBLIC_KEY_B64 = Buffer.from(PUBLIC_KEY).toString('base64');
const KEY_ID = 'AAECAwQFBgc'; // 11 base64url characters
const OFFER = { publicKey: PUBLIC_KEY_B64, keyId: KEY_ID, createdAtSeconds: 1_800_000_000 };

function load(): SdkUnderTest {
  const t = loadSdk();
  t.native.configureE2ee = jest.fn(async () => undefined);
  t.native.configureE2eeWithoutExtension = jest.fn(async () => undefined);
  t.native.bindE2eeIdentity = jest.fn(async () => undefined);
  t.native.getE2eeKey = jest.fn(async () => OFFER);
  t.native.confirmE2eeKey = jest.fn(async () => undefined);
  t.native.confirmE2eeWithdraw = jest.fn(async () => undefined);
  t.native.clearE2eeKeys = jest.fn(async () => undefined);
  t.native.consumeE2eeResubscribe = jest.fn(async () => false);
  // The JWT the auth call hands back carries an appId claim.
  const { DefaultAuthRepository, AuthModel } = require('../src/api/authRepository');
  jest
    .spyOn(DefaultAuthRepository.prototype, 'createSignedToken')
    .mockImplementation(async (c: any, userId: any, secret: any) => {
      return new AuthModel({
        accessToken: jwtWith({ appId: 'app-1', uuid: `uuid-${userId}` }),
        sinchIdentity: { kind: 'selfSigned', userId, signedUserId: secret },
        clientID: c.clientID,
        projectID: c.projectID,
        configID: c.configID,
        region: c.region,
      });
    });
  return t;
}

describe('base64ToBytes / parseE2eeKeyOffer', () => {
  it('decodes standard base64 strictly', () => {
    expect(Array.from(base64ToBytes('AQID')!)).toEqual([1, 2, 3]);
    expect(Array.from(base64ToBytes('AQI=')!)).toEqual([1, 2]);
    expect(Array.from(base64ToBytes('AQ==')!)).toEqual([1]);
    expect(base64ToBytes('')).toBeNull();
    expect(base64ToBytes('AQI')).toBeNull();
    expect(base64ToBytes('AQ-_')).toBeNull();
    expect(base64ToBytes('AQ=A')).toBeNull();
  });

  it('reads a key, a withdraw and null', () => {
    const key = parseE2eeKeyOffer(OFFER);
    expect(key.kind).toBe('key');
    if (key.kind === 'key') {
      expect(key.key.publicKey).toEqual(PUBLIC_KEY);
      expect(key.key.keyId).toBe(KEY_ID);
      expect(key.key.createdAtUnixSeconds).toBe(BigInt(1_800_000_000));
    }
    expect(parseE2eeKeyOffer({ withdraw: true })).toEqual({ kind: 'withdraw' });
    expect(parseE2eeKeyOffer(null)).toEqual({ kind: 'none' });
  });

  it('treats an unusable offer as no key, never as a half key', () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    for (const bad of [
      'x',
      {},
      { ...OFFER, publicKey: Buffer.alloc(31).toString('base64') },
      { ...OFFER, keyId: 'short' },
      { ...OFFER, createdAtSeconds: 'now' },
      { ...OFFER, publicKey: 5 },
    ]) {
      expect(parseE2eeKeyOffer(bad)).toEqual({ kind: 'none' });
    }
    warn.mockRestore();
  });
});

describe('subscribeFingerprint', () => {
  it('is byte for byte the old string when there is no key, and changes with the key id only', () => {
    const none = subscribeFingerprint('t', 'c', null);
    expect(none).toBe(
      JSON.stringify({
        token: 't',
        configID: 'c',
        installationId: null,
        sdkVersion: null,
        osVersion: null,
        bundleId: null,
        backgroundService: null,
      }),
    );
    expect(subscribeFingerprint('t', 'c', null, undefined)).toBe(none);
    expect(subscribeFingerprint('t', 'c', null, 'K1')).not.toBe(none);
    expect(subscribeFingerprint('t', 'c', null, 'K1')).not.toBe(subscribeFingerprint('t', 'c', null, 'K2'));
    expect(subscribeFingerprint('t', 'c', null, 'withdraw')).not.toBe(none);
  });
});

describe('Subscribe carries the encryption key', () => {
  afterEach(() => {
    jest.restoreAllMocks();
  });

  it('puts field 12 on the wire as a message, and a withdraw as an empty public_key', () => {
    const withKey = create(SubscribeRequestSchema, {
      token: 't',
      encryptionKey: { publicKey: PUBLIC_KEY, keyId: KEY_ID, createdAtUnixSeconds: BigInt(7) },
    });
    const withdraw = create(SubscribeRequestSchema, {
      token: 't',
      encryptionKey: { publicKey: new Uint8Array(0), keyId: '', createdAtUnixSeconds: BigInt(0) },
    });
    const absent = create(SubscribeRequestSchema, { token: 't' });
    const hasField12 = (bytes: Uint8Array) => {
      // field 12, wire type 2 = tag 0x62
      for (let i = 0; i < bytes.length; i++) if (bytes[i] === 0x62) return true;
      return false;
    };
    expect(hasField12(toBinary(SubscribeRequestSchema, withKey))).toBe(true);
    expect(hasField12(toBinary(SubscribeRequestSchema, withdraw))).toBe(true);
    expect(toBinary(SubscribeRequestSchema, withdraw).slice(-2)).toEqual(new Uint8Array([0x62, 0x00]));
    expect(hasField12(toBinary(SubscribeRequestSchema, absent))).toBe(false);
  });

  it('sends the key, then confirms it only after the Subscribe resolved', async () => {
    const t = load();
    const order: string[] = [];
    t.send.mockImplementation(async () => {
      order.push('subscribe');
    });
    t.native.confirmE2eeKey = jest.fn(async () => {
      order.push('confirm');
    });
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);

    expect(t.native.getE2eeKey).toHaveBeenCalledWith('app-1');
    const info = t.send.mock.calls[0]![3] as any;
    expect(info.encryptionKey.publicKey).toEqual(PUBLIC_KEY);
    expect(info.encryptionKey.keyId).toBe(KEY_ID);
    expect(order).toEqual(['subscribe', 'confirm']);
    expect(t.native.confirmE2eeKey).toHaveBeenCalledWith(KEY_ID);
  });

  it('binds the identity (appId byte-exact, user) before the key is asked for', async () => {
    const t = load();
    const order: string[] = [];
    t.native.bindE2eeIdentity = jest.fn(async () => {
      order.push('bind');
    });
    t.native.getE2eeKey = jest.fn(async () => {
      order.push('getKey');
      return OFFER;
    });
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);

    expect(t.native.bindE2eeIdentity).toHaveBeenCalledWith('app-1', identity.userID);
    expect(order.slice(0, 2)).toEqual(['bind', 'getKey']);
  });

  it('a failed Subscribe leaves the key pending: no confirm, the next attempt resends the same key', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    t.send.mockRejectedValueOnce(new Error('offline'));
    await expect(t.sdk.setIdentity(identity)).rejects.toThrow('offline');
    expect(t.native.confirmE2eeKey).not.toHaveBeenCalled();

    await t.sdk.setIdentity(identity);
    expect((t.send.mock.calls[1]![3] as any).encryptionKey.keyId).toBe(KEY_ID);
    expect(t.native.confirmE2eeKey).toHaveBeenCalledTimes(1);
  });

  it('a rotation is one more Subscribe; the same key id is not', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    await flush();
    t.send.mockClear();

    // App start again with the same key: nothing to send.
    await (t.sdk as any).initialize(baseConfig);
    await flush();
    expect(t.send).not.toHaveBeenCalled();

    // A rotated key (new pending id) is sent.
    t.native.getE2eeKey = jest.fn(async () => ({ ...OFFER, keyId: 'BBECAwQFBgc' }));
    await (t.sdk as any).initialize(baseConfig);
    await flush();
    expect(t.send).toHaveBeenCalledTimes(1);
    expect((t.send.mock.calls[0]![3] as any).encryptionKey.keyId).toBe('BBECAwQFBgc');
  });

  it('an install with no key sends no field 12 and never calls confirm', async () => {
    const t = load();
    t.native.getE2eeKey = jest.fn(async () => null);
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);

    const info = t.send.mock.calls[0]![3] as any;
    expect(info?.encryptionKey).toBeUndefined();
    expect(t.native.confirmE2eeKey).not.toHaveBeenCalled();
    expect(t.native.confirmE2eeWithdraw).not.toHaveBeenCalled();
  });

  it('a getE2eeKey failure never blocks the Subscribe', async () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    const t = load();
    t.native.getE2eeKey = jest.fn(async () => {
      throw new Error('keystore');
    });
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);

    expect(t.send).toHaveBeenCalledTimes(1);
    expect((t.send.mock.calls[0]![3] as any)?.encryptionKey).toBeUndefined();
    warn.mockRestore();
  });

  it('withdraw: empty public_key, confirmE2eeWithdraw only after it resolved, no extra Subscribe after', async () => {
    const t = load();
    t.native.getE2eeKey = jest.fn(async () => ({ withdraw: true }));
    const order: string[] = [];
    t.send.mockImplementation(async () => {
      order.push('subscribe');
    });
    t.native.confirmE2eeWithdraw = jest.fn(async () => {
      order.push('confirmWithdraw');
    });
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);

    const key = (t.send.mock.calls[0]![3] as any).encryptionKey;
    expect(key.publicKey.length).toBe(0);
    expect(key.keyId).toBe('');
    expect(order).toEqual(['subscribe', 'confirmWithdraw']);
    expect(t.native.confirmE2eeKey).not.toHaveBeenCalled();

    // Native now offers no key (markers cleared): the recorded fingerprint is that state's.
    await flush();
    t.send.mockClear();
    t.native.getE2eeKey = jest.fn(async () => null);
    await (t.sdk as any).initialize(baseConfig);
    await flush();
    expect(t.send).not.toHaveBeenCalled();
  });

  it('a failed withdraw Subscribe confirms nothing', async () => {
    const t = load();
    t.native.getE2eeKey = jest.fn(async () => ({ withdraw: true }));
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    t.send.mockRejectedValueOnce(new Error('offline'));
    await expect(t.sdk.setIdentity(identity)).rejects.toThrow('offline');
    expect(t.native.confirmE2eeWithdraw).not.toHaveBeenCalled();
  });

  it('a confirm that fails is retried next start (the fingerprint is not recorded)', async () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    const t = load();
    t.native.confirmE2eeKey = jest.fn(async () => {
      throw new Error('disk');
    });
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    await flush();
    t.send.mockClear();
    t.native.confirmE2eeKey = jest.fn(async () => undefined);

    await (t.sdk as any).initialize(baseConfig);
    await flush();
    expect(t.send).toHaveBeenCalledTimes(1);
    expect(t.native.confirmE2eeKey).toHaveBeenCalledWith(KEY_ID);
    warn.mockRestore();
  });

  it('configures the iOS extension flag before the first key is asked for', async () => {
    const t = load();
    await t.sdk.initialize({ ...baseConfig, ios: { appGroup: 'group.x', e2eeExtension: true } });
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    expect(t.native.configureE2ee).toHaveBeenCalledWith(true);
    expect(t.native.configureE2ee.mock.invocationCallOrder[0]).toBeLessThan(
      t.native.getE2eeKey.mock.invocationCallOrder[0],
    );
  });

  it('the extension flag defaults to false', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    expect(t.native.configureE2ee).toHaveBeenCalledWith(false);
  });

  // H19: E2EE without a notification service extension.
  it('configures the without-extension flag, after the extension flag and before the first key is asked for', async () => {
    const t = load();
    await t.sdk.initialize({ ...baseConfig, ios: { e2eeWithoutExtension: true } });
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    expect(t.native.configureE2ee).toHaveBeenCalledWith(false);
    expect(t.native.configureE2eeWithoutExtension).toHaveBeenCalledWith(true);
    expect(t.native.configureE2ee.mock.invocationCallOrder[0]).toBeLessThan(
      t.native.configureE2eeWithoutExtension.mock.invocationCallOrder[0],
    );
    expect(t.native.configureE2eeWithoutExtension.mock.invocationCallOrder[0]).toBeLessThan(
      t.native.getE2eeKey.mock.invocationCallOrder[0],
    );
  });

  it('the without-extension flag defaults to false and needs no App Group', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    await flush();
    expect(t.native.configureE2eeWithoutExtension).toHaveBeenCalledWith(false);
  });

  it('both flags are handed to native as set: the extension mode wins there, not in JS', async () => {
    const t = load();
    await t.sdk.initialize({
      ...baseConfig,
      ios: { appGroup: 'group.x', e2eeExtension: true, e2eeWithoutExtension: true },
    });
    await flush();
    expect(t.native.configureE2ee).toHaveBeenCalledWith(true);
    expect(t.native.configureE2eeWithoutExtension).toHaveBeenCalledWith(true);
  });

  it('removeIdentity wipes the keys and never withdraws', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    await t.sdk.removeIdentity(identity);

    expect(t.native.clearE2eeKeys).toHaveBeenCalledTimes(1);
    expect(t.native.confirmE2eeWithdraw).not.toHaveBeenCalled();
  });

  it('the resubscribe flag forces one Subscribe at start, and on foreground', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    await flush();
    t.send.mockClear();

    t.native.consumeE2eeResubscribe = jest.fn(async () => true);
    await (t.sdk as any).initialize(baseConfig);
    await flush();
    expect(t.send).toHaveBeenCalledTimes(1);

    t.send.mockClear();
    t.native.consumeE2eeResubscribe = jest.fn().mockResolvedValueOnce(true).mockResolvedValue(false);
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(t.send).toHaveBeenCalledTimes(1);
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(t.send).toHaveBeenCalledTimes(1);
  });
});

describe('the resubscribe flag and a start with nothing to subscribe with (K10)', () => {
  it('stays armed on foreground while there is no identity, and is spent on the Subscribe once there is', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await flush();
    const consume = jest.fn().mockResolvedValueOnce(true).mockResolvedValue(false);
    t.native.consumeE2eeResubscribe = consume;
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(consume).not.toHaveBeenCalled();
    expect(t.send).not.toHaveBeenCalled();

    await t.sdk.setIdentity(identity);
    await flush();
    t.send.mockClear();
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(consume).toHaveBeenCalled();
  });
});

describe('the resubscribe flag in a background wake (AO-07b)', () => {
  const EVENT_BACKGROUND_WAKE = 'SinchPushBackgroundWake';
  const wake = (wakeId: string) => (global as any).__fireSinchPushEvent(EVENT_BACKGROUND_WAKE, { wakeId });

  async function loggedIn() {
    const t = load();
    t.native.getReportOutbox = jest.fn(async () => []);
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    await flush();
    t.send.mockClear();
    return t;
  }

  afterEach(() => {
    jest.restoreAllMocks();
    jest.useRealTimers();
  });

  it('re-sends the key in a wake when native flagged one, and then answers the wake', async () => {
    const t = await loggedIn();
    t.native.consumeE2eeResubscribe = jest.fn(async () => true);

    wake('w-1');
    await flush();

    expect(t.send).toHaveBeenCalledTimes(1);
    expect(t.native.confirmE2eeKey).toHaveBeenCalledWith(KEY_ID);
    expect(t.native.completeBackgroundWake).toHaveBeenCalledTimes(1);
    expect(t.native.completeBackgroundWake).toHaveBeenCalledWith('w-1', true);
  });

  it('does not Subscribe in a wake when nothing is flagged', async () => {
    const t = await loggedIn();

    wake('w-2');
    await flush();

    expect(t.send).not.toHaveBeenCalled();
    expect(t.native.completeBackgroundWake).toHaveBeenCalledWith('w-2', true);
  });

  it('still answers the wake when the Subscribe fails, and keeps the flag for the next try', async () => {
    const t = await loggedIn();
    jest.spyOn(console, 'warn').mockImplementation(() => {});
    // The native flag as the bridge keeps it: a read, ended only by the confirm of a successful Subscribe.
    let flagged = true;
    t.native.consumeE2eeResubscribe = jest.fn(async () => flagged);
    t.native.confirmE2eeKey = jest.fn(async () => {
      flagged = false;
    });
    t.send.mockRejectedValueOnce(new Error('offline'));

    wake('w-3');
    await flush();

    expect(t.native.completeBackgroundWake).toHaveBeenCalledWith('w-3', true);
    expect(t.native.confirmE2eeKey).not.toHaveBeenCalled();
    expect(flagged).toBe(true);

    // The next foreground sends it again, and only that success ends the request.
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(t.send).toHaveBeenCalledTimes(2);
    expect(t.native.confirmE2eeKey).toHaveBeenCalledTimes(1);
    expect(flagged).toBe(false);
  });

  it('a Subscribe that never returns cannot hold the wake past its deadline', async () => {
    const t = await loggedIn();
    t.native.consumeE2eeResubscribe = jest.fn(async () => true);
    t.send.mockImplementation(() => new Promise(() => {}));
    jest.useFakeTimers({ doNotFake: ['setImmediate', 'nextTick'] });

    wake('w-4');
    await jest.advanceTimersByTimeAsync(19_000);
    expect(t.native.completeBackgroundWake).not.toHaveBeenCalled();
    await jest.advanceTimersByTimeAsync(1_000);

    expect(t.native.completeBackgroundWake).toHaveBeenCalledTimes(1);
    expect(t.native.completeBackgroundWake).toHaveBeenCalledWith('w-4', true);
  });
});

describe('a flagged re-send with no key to offer', () => {
  afterEach(() => jest.restoreAllMocks());

  it('is not forced: an unchanged install does not Subscribe without a key, and the flag stays armed', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    await flush();
    t.send.mockClear();
    // Before first unlock (or with the key store unavailable) native offers nothing on a capable device.
    t.native.getE2eeKey = jest.fn(async () => null);
    t.native.consumeE2eeResubscribe = jest.fn(async () => true);
    t.native.confirmE2eeKey.mockClear();
    // The first try differs from the last Subscribe (the key offer is gone), so it goes out once, unconfirmed.
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(t.native.consumeE2eeResubscribe).toHaveBeenCalled();
    expect(t.send).toHaveBeenCalledTimes(1);

    // From then on nothing changed: neither a start nor a foreground forces a keyless Subscribe for the armed flag.
    t.send.mockClear();
    await (t.sdk as any).initialize(baseConfig);
    await flush();
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    t.native.getReportOutbox = jest.fn(async () => []);
    (global as any).__fireSinchPushEvent('SinchPushBackgroundWake', { wakeId: 'w-none' });
    await flush();
    expect(t.native.completeBackgroundWake).toHaveBeenCalledWith('w-none', true);
    expect(t.send).not.toHaveBeenCalled();
    expect(t.native.confirmE2eeKey).not.toHaveBeenCalled();
  });
});

describe('a flagged re-send that turns out to be a withdraw', () => {
  afterEach(() => jest.restoreAllMocks());

  it('is confirmed as a withdraw, which is what ends the flag natively', async () => {
    const t = load();
    await t.sdk.initialize(baseConfig);
    t.sdk.setDeviceToken('token-1');
    await t.sdk.setIdentity(identity);
    await flush();
    t.send.mockClear();
    t.native.getE2eeKey = jest.fn(async () => ({ withdraw: true }));
    t.native.consumeE2eeResubscribe = jest.fn(async () => true);
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();

    expect(t.send).toHaveBeenCalledTimes(1);
    expect(t.native.confirmE2eeWithdraw).toHaveBeenCalledTimes(1);
  });
});

describe('the S8 guard', () => {
  beforeEach(() => resetE2eeGuardWarning());
  afterEach(() => jest.restoreAllMocks());

  it('returns the same map when it has none of the sealed keys', () => {
    const map = { a: '1' };
    expect(stripSealedKeys(map)).toBe(map);
  });

  it('drops enc, fetch and kid, warns once, and never prints a value', () => {
    const warn = jest.spyOn(console, 'warn').mockImplementation(() => {});
    const cleaned = stripSealedKeys({
      'sinch.push.enc': 'SECRET-ENVELOPE',
      'sinch.push.fetch': 'SECRET-TOKEN',
      'sinch.push.kid': 'kid',
      keep: 'x',
    });
    expect(cleaned).toEqual({ keep: 'x' });
    stripSealedKeys({ 'sinch.push.enc': 'again' });
    expect(warn).toHaveBeenCalledTimes(1);
    const text = String(warn.mock.calls[0]![0]);
    expect(text).toContain('sinch.push.enc');
    expect(text).not.toContain('SECRET');
  });

  it('is applied to every native push event', () => {
    jest.spyOn(console, 'warn').mockImplementation(() => {});
    const t = load();
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    (global as any).__fireSinchPushEvent('SinchPush:onPushReceived', {
      data: { 'sinch.push.fetch': 'TOKEN', 'sinch.push.message_id': 'm1' },
      source: 'fcm',
    });
    expect(seen).toHaveLength(1);
    expect(seen[0].data).toEqual({ 'sinch.push.message_id': 'm1' });
  });

  it('H19 R2: a tapped message keeps `tapped: true`, so a host tells it from a receipt of the same id', () => {
    const t = load();
    const seen: any[] = [];
    t.sdk.onPushReceiveHandler((m) => seen.push(m));
    (global as any).__fireSinchPushEvent('SinchPush:onPushReceived', {
      data: { 'sinch.push.message_id': 'm1' },
      source: 'apns',
      title: 'Real title',
      body: 'Real body',
      tapped: true,
    });
    (global as any).__fireSinchPushEvent('SinchPush:onPushReceived', {
      data: { 'sinch.push.message_id': 'm1' },
      source: 'apns',
    });
    expect(seen).toHaveLength(2);
    expect(seen[0]).toMatchObject({ source: 'apns', title: 'Real title', body: 'Real body', tapped: true });
    expect(seen[0].data).toEqual({ 'sinch.push.message_id': 'm1' });
    expect(seen[1].tapped).toBeUndefined();
  });
});
