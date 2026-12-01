import { Code, ConnectError } from '@connectrpc/connect';
import { PendingUnsubscribes, type PendingUnsubscribe } from '../src/api/pendingUnsubscribe';
import type { PushRepository } from '../src/api/pushRepository';
import { _store } from './__mocks__/react-native-keychain';
import { baseConfig, flush, identity, loadSdk, logIn } from './sdkTestKit';

const noActiveOwner = async () => null;
const DAY = 24 * 60 * 60 * 1000;

function entry(over: Partial<PendingUnsubscribe> = {}): PendingUnsubscribe {
  return { token: 'token-1', accessToken: 'jwt-alice', configID: 'config-1', owner: 'alice', at: 0, ...over };
}

function repoWith(unsubscribe: jest.Mock): PushRepository {
  return { unsubscribe } as unknown as PushRepository;
}

describe('PendingUnsubscribes', () => {
  beforeEach(() => _store.clear());

  it('keeps a logout across a restart and drops it once the Unsubscribe succeeds', async () => {
    const unsubscribe = jest.fn().mockRejectedValueOnce(new Error('offline')).mockResolvedValue(undefined);
    const now = () => 1000;
    await new PendingUnsubscribes('acct', repoWith(unsubscribe), now).add(entry());

    // A new instance reads the Keychain: the app restarted.
    const restarted = new PendingUnsubscribes('acct', repoWith(unsubscribe), now);
    expect(await restarted.flush(noActiveOwner)).toMatchObject({ left: 1 });
    expect(await restarted.flush(noActiveOwner)).toEqual({ left: 0 });
    expect(unsubscribe).toHaveBeenNthCalledWith(2, 'token-1', 'jwt-alice', 'config-1');
    expect(await new PendingUnsubscribes('acct', repoWith(unsubscribe), now).flush(noActiveOwner)).toEqual({ left: 0 });
    expect(unsubscribe).toHaveBeenCalledTimes(2);
  });

  it('drops an entry the server refuses for good, and one old enough that its JWT expired', async () => {
    const unsubscribe = jest.fn().mockRejectedValue(new ConnectError('expired', Code.Unauthenticated));
    const store = new PendingUnsubscribes('acct', repoWith(unsubscribe), () => 31 * DAY);
    await store.add(entry({ owner: 'old', at: 0 }));
    await store.add(entry({ owner: 'alice', at: 30 * DAY }));

    expect(await store.flush(noActiveOwner)).toEqual({ left: 0 });
    // The old one is not even tried.
    expect(unsubscribe).toHaveBeenCalledTimes(1);
  });

  it('keeps the newest four, one per user and token', async () => {
    const unsubscribe = jest.fn().mockRejectedValue(new Error('offline'));
    const store = new PendingUnsubscribes('acct', repoWith(unsubscribe), () => 0);
    for (const owner of ['a', 'b', 'c', 'd', 'e', 'e']) await store.add(entry({ owner }));

    await store.flush(noActiveOwner);
    expect(unsubscribe.mock.calls.length).toBe(4);
  });

  it('dropOwner forgets only that user', async () => {
    const unsubscribe = jest.fn().mockResolvedValue(undefined);
    const store = new PendingUnsubscribes('acct', repoWith(unsubscribe), () => 0);
    await store.add(entry({ owner: 'alice', accessToken: 'jwt-alice' }));
    await store.add(entry({ owner: 'bob', accessToken: 'jwt-bob' }));

    await store.dropOwner('alice');
    await store.flush(noActiveOwner);
    expect(unsubscribe).toHaveBeenCalledTimes(1);
    expect(unsubscribe).toHaveBeenCalledWith('token-1', 'jwt-bob', 'config-1');
  });
});

describe('removeIdentity when the push API is unreachable', () => {
  let unsubscribe: jest.SpyInstance;

  function setUp() {
    const t = loadSdk();
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    unsubscribe = jest.spyOn(DefaultPushRepository.prototype, 'unsubscribe').mockResolvedValue(undefined);
    // A JWT per user, so a login stores one and a logout has something to unsubscribe with.
    const { DefaultAuthRepository } = require('../src/api/authRepository');
    jest
      .spyOn(DefaultAuthRepository.prototype, 'createSignedToken')
      .mockImplementation(async (config: any, userId: unknown, secret: unknown) => ({
        accessToken: `jwt-${String(userId)}`,
        sinchIdentity: { kind: 'selfSigned', userId, signedUserId: secret },
        expiresAt: new Date(Date.now() + 3_600_000),
        identityHash: `selfSigned.${String(userId)}.${String(secret)}`,
        clientID: config.clientID,
        projectID: config.projectID,
        configID: config.configID,
        region: config.region,
      }));
    const { SinchUnsubscribeError } = require('../src');
    return { t, SinchUnsubscribeError };
  }

  it('logs out on the device, rejects with SinchUnsubscribeError, and retries on the next start', async () => {
    const { t, SinchUnsubscribeError } = setUp();
    await logIn(t);
    unsubscribe.mockRejectedValueOnce(new Error('Envoy down'));

    const removed = t.sdk.removeIdentity(identity);
    await expect(removed).rejects.toBeInstanceOf(SinchUnsubscribeError);
    await expect(removed).rejects.toMatchObject({ cause: new Error('Envoy down') });
    // The device is logged out all the same: the JWT is gone.
    const keychain = require('react-native-keychain')._store as Map<string, string>;
    expect([...keychain.keys()].filter((k) => k.startsWith('com.sinch.push.auth.'))).toEqual([]);
    const failedWith = unsubscribe.mock.calls[0];

    unsubscribe.mockResolvedValue(undefined);
    await t.sdk.initialize(baseConfig);
    await flush();
    expect(unsubscribe).toHaveBeenCalledTimes(2);
    expect(unsubscribe.mock.calls[1]).toEqual(failedWith);

    // Done: the next start sends nothing.
    await t.sdk.initialize(baseConfig);
    await flush();
    expect(unsubscribe).toHaveBeenCalledTimes(2);
  });

  it('retries on the next foreground', async () => {
    const { t } = setUp();
    await logIn(t);
    unsubscribe.mockRejectedValueOnce(new Error('offline')).mockResolvedValue(undefined);
    await t.sdk.removeIdentity(identity).catch(() => {});

    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(unsubscribe).toHaveBeenCalledTimes(2);
  });

  it('a host that calls removeIdentity again retries it, and that call resolves once the server has it', async () => {
    const { t, SinchUnsubscribeError } = setUp();
    await logIn(t);
    unsubscribe.mockRejectedValue(new Error('offline'));
    await expect(t.sdk.removeIdentity(identity)).rejects.toBeInstanceOf(SinchUnsubscribeError);
    await expect(t.sdk.removeIdentity(identity)).rejects.toBeInstanceOf(SinchUnsubscribeError);

    unsubscribe.mockResolvedValue(undefined);
    await expect(t.sdk.removeIdentity(identity)).resolves.toBeUndefined();
    expect(unsubscribe).toHaveBeenCalledTimes(3);
  });

  it('the same user signing in again drops the old Unsubscribe, so it cannot delete the new subscription', async () => {
    const { t } = setUp();
    await logIn(t);
    unsubscribe.mockRejectedValueOnce(new Error('offline')).mockResolvedValue(undefined);
    await t.sdk.removeIdentity(identity).catch(() => {});

    await t.sdk.setIdentity(identity);
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();
    expect(unsubscribe).toHaveBeenCalledTimes(1);
    expect(t.send).toHaveBeenCalled();
    const keychain = require('react-native-keychain');
    expect(keychain._store.has('com.sinch.push.pending-unsubscribe.client-1.project-1.config-1.EU1')).toBe(false);
  });

  it('keeps the previous unsubscribe when the same user’s sign-in fails to mint', async () => {
    const { t, SinchUnsubscribeError } = setUp();
    await logIn(t);
    unsubscribe.mockRejectedValueOnce(new Error('offline'));
    await expect(t.sdk.removeIdentity(identity)).rejects.toBeInstanceOf(SinchUnsubscribeError);
    const failed = unsubscribe.mock.calls[0];
    const { DefaultAuthRepository } = require('../src/api/authRepository');
    DefaultAuthRepository.prototype.createSignedToken.mockRejectedValueOnce(new Error('mint failed'));

    await expect(t.sdk.setIdentity(identity)).rejects.toThrow('mint failed');
    expect(t.send).not.toHaveBeenCalled();
    expect(unsubscribe).toHaveBeenCalledTimes(1);
    await t.sdk.removeIdentity(identity);
    expect(unsubscribe.mock.calls).toEqual([failed, failed]);
  });

  it('a stale logout retries only its requested user and leaves the active user intact', async () => {
    const { t } = setUp();
    await logIn(t);
    const keychain = require('react-native-keychain');
    const pendingService = 'com.sinch.push.pending-unsubscribe.client-1.project-1.config-1.EU1';
    keychain._store.set(pendingService, JSON.stringify(['bob', 'carol'].map((owner) =>
      entry({ owner, accessToken: 'jwt-' + owner, at: Date.now() }),
    )));
    t.native.clearReportOutbox.mockClear();
    t.native.clearE2eeKeys.mockClear();
    t.native.setSharedReportSession.mockClear();

    await t.sdk.removeIdentity({ userID: 'bob', signedUserID: 'sig-2' });

    expect(unsubscribe.mock.calls).toEqual([['token-1', 'jwt-bob', 'config-1']]);
    expect(JSON.parse(keychain._store.get(pendingService))).toMatchObject([{ owner: 'carol' }]);
    expect(t.native.clearReportOutbox).not.toHaveBeenCalled();
    expect(t.native.clearE2eeKeys).not.toHaveBeenCalled();
    expect(t.native.setSharedReportSession).not.toHaveBeenCalled();
    expect(t.send).not.toHaveBeenCalled();
    const auth = keychain._store.get('com.sinch.push.auth.client-1.project-1.config-1.EU1');
    expect(JSON.parse(auth).accessToken).toBe('jwt-alice');
  });

  it('rejects a failed persistent drop and later retries only inactive owners', async () => {
    const { t } = setUp();
    await logIn(t);
    const keychain = require('react-native-keychain');
    const pendingService = 'com.sinch.push.pending-unsubscribe.client-1.project-1.config-1.EU1';
    const old = entry({ accessToken: 'older-jwt-alice', at: Date.now() });
    keychain._store.set(pendingService, JSON.stringify([old]));
    jest.spyOn(keychain, 'resetGenericPassword').mockResolvedValueOnce(false);

    await expect(t.sdk.setIdentity(identity)).rejects.toThrow(/Keychain/i);
    (global as any).__setAppState('background');
    (global as any).__setAppState('active');
    await flush();

    expect(t.send).not.toHaveBeenCalled();
    expect(unsubscribe).not.toHaveBeenCalled();
    expect(JSON.parse(keychain._store.get(pendingService))).toEqual([old]);
  });

  it('matches a legacy stored credential using its JWT owner', async () => {
    const { t } = setUp();
    await logIn(t);
    const keychain = require('react-native-keychain');
    const authService = 'com.sinch.push.auth.client-1.project-1.config-1.EU1';
    const { sinchIdentity: _oldIdentity, ...auth } = JSON.parse(keychain._store.get(authService));
    const payload = Buffer.from(JSON.stringify({ uuid: 'alice' })).toString('base64url');
    const accessToken = `e30.${payload}.sig`;
    keychain._store.set(authService, JSON.stringify({ ...auth, accessToken }));

    await t.sdk.removeIdentity(identity);

    expect(unsubscribe.mock.calls).toEqual([['token-1', accessToken, 'config-1']]);
    expect(keychain._store.has(authService)).toBe(false);
  });

  it('rejects a failed credential save before mirroring or subscribing', async () => {
    const { t } = setUp();
    await t.sdk.initialize(baseConfig);
    await flush();
    t.sdk.setDeviceToken('token-1');
    t.native.setSharedReportSession.mockClear();
    const keychain = require('react-native-keychain');
    jest.spyOn(keychain, 'setGenericPassword').mockResolvedValueOnce(false);

    await expect(t.sdk.setIdentity(identity)).rejects.toThrow(/Keychain/i);
    expect(t.native.setSharedReportSession).not.toHaveBeenCalled();
    expect(t.send).not.toHaveBeenCalled();
  });

  it('surfaces a failed pending write after still clearing the local identity', async () => {
    const { t } = setUp();
    await logIn(t);
    const keychain = require('react-native-keychain');
    unsubscribe.mockRejectedValueOnce(new Error('offline'));
    jest.spyOn(keychain, 'setGenericPassword').mockResolvedValueOnce(false);

    await expect(t.sdk.removeIdentity(identity)).rejects.toThrow(/Keychain/i);

    expect(t.native.setSharedReportSession).toHaveBeenLastCalledWith(null);
    expect(t.native.clearE2eeKeys).toHaveBeenCalled();
    expect(keychain._store.has('com.sinch.push.auth.client-1.project-1.config-1.EU1')).toBe(false);
  });

  it("another user signing in sends the old user's Unsubscribe after the new Subscribe", async () => {
    const { t } = setUp();
    await logIn(t);
    unsubscribe.mockRejectedValueOnce(new Error('offline')).mockResolvedValue(undefined);
    await t.sdk.removeIdentity(identity).catch(() => {});
    const failedWith = unsubscribe.mock.calls[0];

    await t.sdk.setIdentity({ userID: 'bob', signedUserID: 'sig-2' });
    await flush();
    expect(unsubscribe).toHaveBeenCalledTimes(2);
    expect(unsubscribe.mock.calls[1]).toEqual(failedWith);
    expect(t.send.mock.invocationCallOrder[0]).toBeLessThan(unsubscribe.mock.invocationCallOrder[1]!);
  });
});
