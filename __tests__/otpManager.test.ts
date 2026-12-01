import { Code, ConnectError } from '@connectrpc/connect';
import { snapshotOtpAppearance } from '../src/otp/appearance';
import { OtpManager, OTP_FOREGROUND_LIST_INTERVAL_MS } from '../src/otp/manager';
import type { OtpAppearance, OtpEvent, OtpPresentation, OtpRequest } from '../src/otp/types';
import { templateGolden } from './otpGoldenFiles';
import { baseConfig, flush as realFlush, loadSdk } from './sdkTestKit';

const template = templateGolden();
const NOW = 1763469700000;
const SEC = NOW / 1000;
const CODE = '482913';

function req(id: string, over: Partial<OtpRequest> = {}): OtpRequest {
  return {
    requestId: id,
    messageId: id,
    mode: 'code',
    code: CODE,
    templateId: 'default',
    templateVersion: 1,
    expiresAt: SEC + 300,
    ...over,
  };
}

const tick = (ms = 0) => jest.advanceTimersByTimeAsync(ms);
const errCode = (p: Promise<unknown>) =>
  p.then(
    () => undefined,
    (e: any) => e.code,
  );

function setup(opts: {
  token?: string | null;
  active?: boolean;
  launchId?: string;
  appearance?: OtpAppearance;
} = {}) {
  const native = {
    getOtpTemplateCache: jest.fn(async (): Promise<string | null> => null),
    setOtpTemplateCache: jest.fn(async (_json: string | null) => undefined),
    dismissOtpNotification: jest.fn(async (_id: string) => undefined),
    setSocketHandlerRegistered: jest.fn(async (_v: boolean) => undefined),
    ...(opts.launchId ? { consumeLaunchOtpHint: async () => opts.launchId } : {}),
  };
  const repository = {
    getOtpTemplate: jest.fn(async (id: string | undefined, _t: string) => ({
      ...template,
      templateId: id ?? 'default',
    })),
    listPendingOtpRequests: jest.fn(
      async (_id: string | undefined, _t: string): Promise<OtpRequest[]> => [],
    ),
    respondOtp: jest.fn(
      async (_id: string, _result: string, _t: string): Promise<any> => 'accepted',
    ),
  };
  const state = {
    token: opts.token === undefined ? 'jwt' : opts.token,
    active: opts.active ?? true,
    gate: null as Promise<void> | null,
  };
  let onHint: (id: string) => void = () => {};
  const manager = new OtpManager({
    templateCacheScope: 'test-scope',
    appearance: snapshotOtpAppearance(opts.appearance),
    native,
    repository,
    currentAccessToken: async () => {
      if (state.gate) await state.gate;
      return state.token;
    },
    isAppActive: () => state.active,
    now: () => Date.now(),
    setTimer: (fn, ms) => setTimeout(fn, ms),
    clearTimer: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
    subscribeToHints: (h) => {
      onHint = h;
      return { remove: () => {} };
    },
  });
  const events: OtpEvent[] = [];
  manager.onOtpEvent((e) => events.push(e));
  const shown: Array<OtpPresentation | null> = [];
  manager.presenter.subscribe((p) => shown.push(p));
  const current = () => shown[shown.length - 1] ?? null;
  return { manager, native, repository, state, events, current, hint: (id: string) => onHint(id) };
}


function setupWithLaunch(launch: string | Error) {
  const t = setup();
  t.manager.dispose();
  const repository = t.repository;
  const manager = new OtpManager({
    templateCacheScope: 'test-scope',
    native: {
      ...t.native,
      consumeLaunchOtpHint: async () => {
        if (launch instanceof Error) throw launch;
        return launch;
      },
    },
    repository,
    currentAccessToken: async () => 'jwt',
    isAppActive: () => true,
    now: () => Date.now(),
    setTimer: (fn, ms) => setTimeout(fn, ms),
    clearTimer: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
    subscribeToHints: () => ({ remove: () => {} }),
  });
  const shown: Array<OtpPresentation | null> = [];
  // The screen mounts after start(), as in the SDK.
  const start = () => {
    manager.start();
    manager.presenter.subscribe((p) => shown.push(p));
  };
  return { manager, start, repository, current: () => shown[shown.length - 1] ?? null };
}

type T = ReturnType<typeof setup>;
const results = (t: T) => t.events.filter((e) => e.type === 'result');

beforeEach(() => {
  jest.useFakeTimers();
  jest.setSystemTime(NOW);
  jest.spyOn(console, 'warn').mockImplementation(() => {});
  jest.spyOn(console, 'log').mockImplementation(() => {});
});
afterEach(() => {
  jest.useRealTimers();
  jest.restoreAllMocks();
});

describe('intake', () => {
  it('hint -> filtered list -> screen -> primary -> RespondOtp CONFIRMED -> accepted, dismissed, closed', async () => {
    const t = setup();
    t.manager.start();
    await tick();
    t.repository.listPendingOtpRequests.mockClear();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1')]);

    t.hint('m1');
    await tick();
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledWith('m1', 'jwt');
    expect(t.current()?.request).toMatchObject({ requestId: 'm1', code: CODE });
    expect(t.current()?.templateOutcome).toBeUndefined();
    expect(t.current()?.template.primaryButton.text).toBe('Done');

    await t.manager.presenter.answer('m1', 'primary');
    expect(t.repository.respondOtp).toHaveBeenCalledWith('m1', 'CONFIRMED', 'jwt');
    expect(t.current()).toBeNull();
    expect(t.native.dismissOtpNotification).toHaveBeenCalledWith('m1');
    expect(results(t)).toEqual([
      { type: 'result', requestId: 'm1', mode: 'code', action: 'primary', status: 'accepted' },
    ]);
  });

  it('answers a cold tap and a push with zero template calls despite a stale cache and newer wire metadata', async () => {
    const launch = req('tap', { templateId: 'stale', templateVersion: 42 });
    const pushed = req('push', {
      mode: 'approve', code: undefined, templateId: undefined, templateVersion: undefined,
      templateHash: 'new-wire-template-hash',
    });
    const t = setup({ active: false, launchId: 'tap', appearance: { title: 'Host appearance' } });
    t.native.getOtpTemplateCache.mockResolvedValue(
      JSON.stringify({ v: 1, entries: { stale: { ...template, version: 1, title: 'Stale' } } }),
    );
    t.repository.getOtpTemplate.mockImplementation(() => new Promise(() => {}));
    t.repository.listPendingOtpRequests.mockImplementation(async (id) => {
      if (id === 'tap') return [launch];
      if (id === 'push') return [pushed];
      return [launch];
    });
    t.manager.start();
    await tick();
    t.state.active = true;
    t.manager.onAppActive();
    await tick();
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledWith('tap', 'jwt');
    expect(t.current()?.request).toEqual(launch);
    expect(t.current()?.template.title).toBe('Host appearance');

    t.hint('push');
    await tick();
    expect(t.current()?.request).toEqual(launch);
    await t.manager.presenter.answer('tap', 'primary');
    expect(t.current()?.request).toEqual(pushed);
    expect(t.current()?.template.primaryButton.text).toBe('Approve');
    await t.manager.presenter.answer('push', 'primary');
    expect(t.repository.respondOtp.mock.calls).toEqual([
      ['tap', 'CONFIRMED', 'jwt'],
      ['push', 'APPROVED', 'jwt'],
    ]);
    expect(t.current()).toBeNull();
    expect(t.repository.getOtpTemplate).not.toHaveBeenCalled();
    expect(t.native.getOtpTemplateCache).not.toHaveBeenCalled();
    expect(t.native.setOtpTemplateCache).not.toHaveBeenCalled();
    expect(t.events.map(e => e.type)).toEqual(['request', 'request', 'result', 'result']);
  });

  it('defers to a handler installed by the request listener and restores the modal on clear', async () => {
    const t = setup();
    const handler = jest.fn();
    t.manager.onOtpEvent((event) => {
      if (event.type === 'request') t.manager.setHandler(handler);
    });
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1')]);
    t.manager.start();
    await tick();
    expect(handler).toHaveBeenCalledWith(req('m1'));
    expect(t.current()).toBeNull();
    t.manager.setHandler(null);
    expect(t.current()?.request.requestId).toBe('m1');
    expect(t.events.filter(e => e.type === 'request')).toHaveLength(1);
  });

  it('start lists once when active; inactive start waits for the first active', async () => {
    const t = setup({ active: false });
    t.manager.start();
    await tick();
    expect(t.repository.listPendingOtpRequests).not.toHaveBeenCalled();
    t.state.active = true;
    t.manager.onAppActive();
    await tick();
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledWith(undefined, 'jwt');
  });

  it('throttles foreground lists to one per 30 s; a hint while inactive lists its id on the next', async () => {
    const t = setup();
    t.manager.start();
    await tick();
    const lists = () => t.repository.listPendingOtpRequests.mock.calls.length;
    expect(lists()).toBe(1);
    t.manager.onAppActive();
    t.manager.onAppActive();
    await tick(10_000);
    expect(lists()).toBe(1);

    t.state.active = false;
    t.hint('m9');
    await tick();
    expect(lists()).toBe(1); // remembered, not fetched
    t.state.active = true;
    t.manager.onAppActive();
    await tick();
    expect(lists()).toBe(2);
    expect(t.repository.listPendingOtpRequests).toHaveBeenLastCalledWith('m9', 'jwt');

    t.manager.onAppActive();
    await tick();
    expect(lists()).toBe(2);
    await tick(OTP_FOREGROUND_LIST_INTERVAL_MS);
    t.manager.onAppActive();
    await tick();
    expect(lists()).toBe(3);
  });

  it('no token: skips quietly; a failing list warns once and does not loop', async () => {
    const t = setup({ token: null });
    t.manager.start();
    await tick(60_000);
    expect(t.repository.listPendingOtpRequests).not.toHaveBeenCalled();
    expect(console.warn).not.toHaveBeenCalled();

    t.state.token = 'jwt';
    t.repository.listPendingOtpRequests.mockRejectedValue(new Error('boom'));
    t.manager.refresh();
    await tick(60_000);
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledTimes(1);
    expect(console.warn).toHaveBeenCalledTimes(1);
    expect(console.warn).toHaveBeenCalledWith('[sinch] listing pending OTP requests failed');
  });

  it('shows the oldest request first, one at a time', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('a'), req('b')]);
    t.manager.start();
    await tick();
    expect(t.current()?.request.requestId).toBe('a');
    await t.manager.presenter.answer('a', 'cancel');
    await tick();
    expect(t.current()?.request.requestId).toBe('b');
  });

  it('an unfiltered list without the shown request closes the screen; a filtered miss removes it', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('a'), req('b')]);
    t.manager.start();
    await tick();
    expect(t.current()?.request.requestId).toBe('a');

    t.repository.listPendingOtpRequests.mockResolvedValue([req('b')]);
    t.manager.refresh();
    await tick();
    expect(t.current()?.request.requestId).toBe('b');
    expect(await errCode(t.manager.respond('a', 'CONFIRMED'))).toBe('E_OTP_UNKNOWN_REQUEST');

    t.repository.listPendingOtpRequests.mockResolvedValue([]);
    t.hint('b');
    await tick();
    expect(t.current()).toBeNull();
  });

  it('a slower unfiltered list does not remove a request a newer hint list added', async () => {
    const t = setup();
    t.manager.start();
    await tick();
    let answerStale: (rows: OtpRequest[]) => void = () => {};
    t.repository.listPendingOtpRequests.mockImplementationOnce(
      () => new Promise<OtpRequest[]>((r) => (answerStale = r)),
    );
    t.manager.refresh(); // started before m2 existed
    await tick();
    t.repository.listPendingOtpRequests.mockResolvedValueOnce([req('m2')]);
    t.hint('m2');
    await tick();
    expect(t.current()?.request.requestId).toBe('m2');
    answerStale([]);
    await tick();
    expect(t.current()?.request.requestId).toBe('m2');
  });

  it('a list that still returns an answered request does not show it again', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('a')]);
    t.manager.start();
    await tick();
    await t.manager.presenter.answer('a', 'primary');
    t.manager.refresh();
    await tick();
    expect(t.current()).toBeNull();
    expect(await errCode(t.manager.respond('a', 'CONFIRMED'))).toBe('E_OTP_ALREADY_ANSWERED');
  });

  it('delivers nothing while the app is inactive', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('a')]);
    t.manager.start();
    await tick();
    t.manager.presenter.answer('a', 'cancel');
    await tick();
    t.state.active = false;
    t.repository.listPendingOtpRequests.mockResolvedValue([req('z')]);
    t.manager.refresh();
    await tick();
    expect(t.current()).toBeNull();
    t.state.active = true;
    t.manager.onAppActive();
    await tick();
    expect(t.current()?.request.requestId).toBe('z');
  });
});

describe('handler', () => {
  it('gets the fetched request with its code once; no template fetch, no screen', async () => {
    const t = setup();
    const handler = jest.fn();
    t.manager.setHandler(handler);
    t.repository.listPendingOtpRequests.mockResolvedValue([req('h1')]);
    t.manager.start();
    await tick();
    t.manager.refresh();
    await tick();
    expect(handler).toHaveBeenCalledTimes(1);
    expect(handler.mock.calls[0][0]).toMatchObject({ requestId: 'h1', code: CODE });
    expect(t.repository.getOtpTemplate).not.toHaveBeenCalled();
    expect(t.current()).toBeNull();
    expect(t.events.some((e) => JSON.stringify(e).includes(CODE))).toBe(false);

    await t.manager.respond('h1', 'CONFIRMED');
    expect(t.repository.respondOtp).toHaveBeenCalledWith('h1', 'CONFIRMED', 'jwt');
  });
});

describe('answer', () => {
  async function shown(t: T, over: Partial<OtpRequest> = {}) {
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1', over)]);
    t.manager.start();
    await tick();
    expect(t.current()).not.toBeNull();
  }

  it('local checks: invalid value, unknown id, locally expired', async () => {
    const t = setup();
    await shown(t);
    expect(await errCode(t.manager.respond('m1', 'EXPIRED'))).toBe('E_OTP_INVALID_RESULT');
    expect(await errCode(t.manager.respond('nope', 'CONFIRMED'))).toBe('E_OTP_UNKNOWN_REQUEST');
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
    t.state.active = false;
    jest.setSystemTime(NOW + 301_000);
    expect(await errCode(t.manager.respond('m1', 'CONFIRMED'))).toBe('E_OTP_EXPIRED');
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
  });

  it.each([
    ['already_answered', 'E_OTP_ALREADY_ANSWERED', 'already_answered'],
    ['expired', 'E_OTP_EXPIRED', 'expired'],
  ])('outcome %s rejects %s', async (outcome, code, status) => {
    const t = setup();
    await shown(t);
    t.repository.respondOtp.mockResolvedValue(outcome);
    expect(await errCode(t.manager.presenter.answer('m1', 'primary'))).toBe(code);
    expect(t.current()).toBeNull();
    expect(results(t)).toMatchObject([{ status }]);
    expect(t.native.dismissOtpNotification).toHaveBeenCalledWith('m1');
  });

  it.each([
    [Code.InvalidArgument, 'E_OTP_INVALID_RESULT'],
    [Code.NotFound, 'E_OTP_UNKNOWN_REQUEST'],
  ])('ConnectError %s rejects %s, event rejected, fixed warning', async (c, code) => {
    const t = setup();
    await shown(t);
    t.repository.respondOtp.mockRejectedValue(new ConnectError('detail-with-secret', c));
    expect(await errCode(t.manager.presenter.answer('m1', 'primary'))).toBe(code);
    expect(t.current()).toBeNull();
    expect(results(t)).toMatchObject([{ status: 'rejected' }]);
    expect(JSON.stringify((console.warn as jest.Mock).mock.calls)).not.toContain('detail');
  });

  it('other codes and an unspecified outcome fail with the lowercased code / unspecified', async () => {
    const t = setup();
    await shown(t);
    t.repository.respondOtp.mockRejectedValue(new ConnectError('x', Code.PermissionDenied));
    expect(await errCode(t.manager.presenter.answer('m1', 'primary'))).toBe('E_OTP_REPORT_FAILED');
    expect(results(t)).toMatchObject([{ status: 'failed', error: 'permissiondenied' }]);

    const u = setup();
    await shown(u);
    u.repository.respondOtp.mockResolvedValue('unspecified');
    expect(await errCode(u.manager.presenter.answer('m1', 'primary'))).toBe('E_OTP_REPORT_FAILED');
    expect(results(u)).toMatchObject([{ status: 'failed', error: 'unspecified' }]);
  });

  it('a transient failure retries with backoff, then succeeds; the screen is already closed', async () => {
    const t = setup();
    await shown(t);
    t.repository.respondOtp
      .mockRejectedValueOnce(new ConnectError('x', Code.Unavailable))
      .mockRejectedValueOnce(new Error('network'))
      .mockResolvedValueOnce('accepted');
    const done = jest.fn();
    const p = t.manager.presenter.answer('m1', 'primary').then(done);
    await tick();
    expect(t.current()).toBeNull();
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(1);
    await tick(1999);
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(1);
    await tick(1);
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(2);
    await tick(3999);
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(2);
    await tick(1);
    await p;
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(3);
    expect(done).toHaveBeenCalled();
    expect(results(t)).toMatchObject([{ status: 'accepted' }]);
  });

  it('retries at once when the app becomes active', async () => {
    const t = setup();
    await shown(t);
    t.repository.respondOtp
      .mockRejectedValueOnce(new ConnectError('x', Code.Unavailable))
      .mockResolvedValueOnce('accepted');
    const p = t.manager.presenter.answer('m1', 'primary');
    await tick();
    t.manager.onAppActive();
    await p;
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(2);
  });

  it('gives up at expiresAt: E_OTP_REPORT_FAILED, expired_before_sent', async () => {
    const t = setup();
    await shown(t, { expiresAt: SEC + 20 });
    t.repository.respondOtp.mockRejectedValue(new ConnectError('x', Code.Unavailable));
    const p = errCode(t.manager.presenter.answer('m1', 'primary'));
    await tick(25_000);
    expect(await p).toBe('E_OTP_REPORT_FAILED');
    expect(results(t)).toMatchObject([{ status: 'failed', error: 'expired_before_sent' }]);
    const calls = t.repository.respondOtp.mock.calls.length;
    await tick(60_000);
    expect(t.repository.respondOtp.mock.calls.length).toBe(calls);
  });

  it('no token is transient', async () => {
    const t = setup();
    await shown(t);
    t.state.token = null;
    const p = t.manager.presenter.answer('m1', 'primary');
    await tick(2000);
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
    t.state.token = 'jwt';
    await tick(4000);
    await p;
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(1);
  });
});

describe('expiry', () => {
  it('closes the screen, emits expired, dismisses the notification, sends nothing', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1', { expiresAt: SEC + 10 })]);
    t.manager.start();
    await tick();
    expect(t.current()).not.toBeNull();
    await tick(10_000);
    expect(t.current()).toBeNull();
    expect(t.events.filter((e) => e.type === 'expired')).toEqual([{ type: 'expired', requestId: 'm1' }]);
    expect(t.native.dismissOtpNotification).toHaveBeenCalledWith('m1');
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
  });
});

describe('identity epoch', () => {
  it('closes the screen, forgets requests and resets the throttle', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1')]);
    t.manager.start();
    await tick();
    expect(t.current()).not.toBeNull();
    t.manager.identityChanged();
    expect(t.current()).toBeNull();
    expect(await errCode(t.manager.respond('m1', 'CONFIRMED'))).toBe('E_OTP_UNKNOWN_REQUEST');
    t.repository.listPendingOtpRequests.mockClear();
    t.manager.onAppActive();
    await tick();
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledTimes(1);
  });

  it('drops a list that started before the change', async () => {
    const t = setup();
    await tick(); // the list the mounted screen started
    t.repository.listPendingOtpRequests.mockClear();
    let release: () => void = () => {};
    t.state.gate = new Promise<void>((r) => (release = r));
    t.repository.listPendingOtpRequests.mockResolvedValue([req('old')]);
    t.manager.start();
    await tick();
    t.manager.identityChanged();
    t.state.gate = null;
    release();
    await tick();
    expect(t.current()).toBeNull();
    expect(t.repository.listPendingOtpRequests).not.toHaveBeenCalled();

    // a list already waiting on the server is dropped as well
    let resolveList: (r: OtpRequest[]) => void = () => {};
    t.repository.listPendingOtpRequests.mockReturnValue(new Promise((r) => (resolveList = r)));
    t.manager.refresh();
    await tick();
    t.manager.identityChanged();
    resolveList([req('old')]);
    await tick();
    expect(t.current()).toBeNull();
  });

  it('stops an in-flight respond: nothing more is sent, rejects E_OTP_REPORT_FAILED identity_changed', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1')]);
    t.manager.start();
    await tick();
    t.repository.respondOtp.mockRejectedValue(new ConnectError('x', Code.Unavailable));
    const p = errCode(t.manager.presenter.answer('m1', 'primary'));
    await tick();
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(1);
    t.manager.identityChanged();
    expect(await p).toBe('E_OTP_REPORT_FAILED');
    expect(results(t)).toMatchObject([{ status: 'failed', error: 'identity_changed' }]);
    await tick(60_000);
    expect(t.repository.respondOtp).toHaveBeenCalledTimes(1);
    expect(t.native.dismissOtpNotification).not.toHaveBeenCalled();
  });
});

describe('security review round 1', () => {
  const deferred = <T>() => {
    let resolve: (v: T) => void = () => {};
    const promise = new Promise<T>((r) => (resolve = r));
    return { promise, resolve };
  };

  it('S1: a closed gate ignores hints, app-active, refresh and getPending until it opens', async () => {
    const t = setup();
    t.manager.start();
    await tick();
    t.manager.closeGate();
    t.repository.listPendingOtpRequests.mockClear();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('g1')]);
    t.hint('g1');
    t.manager.onAppActive();
    t.manager.refresh();
    await tick(60_000);
    expect(t.repository.listPendingOtpRequests).not.toHaveBeenCalled();
    expect(await t.manager.getPending()).toEqual([]);
    expect(t.current()).toBeNull();

    t.manager.openGate();
    t.manager.refresh();
    await tick();
    expect(t.current()?.request.requestId).toBe('g1');
    expect(await t.manager.getPending()).toHaveLength(1);
  });

  it('S1: a list in flight when the gate closes is dropped, and a hint while closed is not remembered', async () => {
    const t = setup({ active: false });
    t.state.active = true;
    const d = deferred<OtpRequest[]>();
    t.repository.listPendingOtpRequests.mockReturnValueOnce(d.promise);
    t.manager.refresh();
    await tick();
    t.manager.closeGate();
    d.resolve([req('old')]);
    await tick();
    expect(t.current()).toBeNull();
    t.state.active = false;
    t.hint('x');
    t.state.active = true;
    t.manager.openGate();
    t.repository.listPendingOtpRequests.mockClear();
    t.manager.onAppActive();
    await tick();
    // first list after reopening is the throttle-free unfiltered one, not a remembered hint
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledTimes(1);
  });

  it('S2: getPending returns [] when disposed during the token or the list await', async () => {
    const t = setup();
    const gate = deferred<void>();
    t.state.gate = gate.promise;
    const p1 = t.manager.getPending();
    await tick();
    t.manager.dispose();
    t.state.gate = null;
    gate.resolve();
    expect(await p1).toEqual([]);

    const t2 = setup();
    const d = deferred<OtpRequest[]>();
    t2.repository.listPendingOtpRequests.mockReturnValue(d.promise);
    const p2 = t2.manager.getPending();
    await tick();
    t2.manager.dispose();
    d.resolve([req('a')]);
    expect(await p2).toEqual([]);
    expect(await t2.manager.getPending()).toEqual([]);
  });

  it('S4: an older unfiltered list returning X does not resurrect X after a newer filtered miss', async () => {
    const t = setup();
    t.manager.start();
    await tick();
    const old = deferred<OtpRequest[]>();
    t.repository.listPendingOtpRequests.mockReturnValueOnce(old.promise);
    t.manager.refresh();
    await tick();
    t.repository.listPendingOtpRequests.mockResolvedValueOnce([]);
    t.hint('X');
    await tick();
    old.resolve([req('X')]);
    await tick();
    expect(t.current()).toBeNull();
    expect(await errCode(t.manager.respond('X', 'CONFIRMED'))).toBe('E_OTP_UNKNOWN_REQUEST');
  });

  it('S4: an older filtered miss does not remove X a newer unfiltered list returned', async () => {
    const t = setup();
    t.manager.start();
    await tick();
    const old = deferred<OtpRequest[]>();
    t.repository.listPendingOtpRequests.mockReturnValueOnce(old.promise);
    t.hint('X');
    await tick();
    t.repository.listPendingOtpRequests.mockResolvedValueOnce([req('X')]);
    t.manager.refresh();
    await tick();
    expect(t.current()?.request.requestId).toBe('X');
    old.resolve([]);
    await tick();
    expect(t.current()?.request.requestId).toBe('X');
  });

  it('S5: expiry while the token lookup is pending sends nothing', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1', { expiresAt: SEC + 10 })]);
    t.manager.start();
    await tick();
    const gate = deferred<void>();
    t.state.gate = gate.promise;
    const p = errCode(t.manager.presenter.answer('m1', 'primary'));
    await tick();
    jest.setSystemTime(NOW + 11_000);
    gate.resolve();
    expect(await p).toBe('E_OTP_REPORT_FAILED');
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
    expect(results(t)).toMatchObject([{ status: 'failed', error: 'expired_before_sent' }]);
  });

  it('S7: start lists the cold-start launch id first and shows that request', async () => {
    const t = setupWithLaunch('L1');
    t.repository.listPendingOtpRequests.mockResolvedValue([req('L1')]);
    t.start();
    await tick();
    expect(t.repository.listPendingOtpRequests.mock.calls[0]).toEqual(['L1', 'jwt']);
    expect(t.current()?.request.requestId).toBe('L1');
  });

  it('S7: a rejecting or missing consumeLaunchOtpHint is ignored', async () => {
    const t = setupWithLaunch(new Error('boom'));
    t.start();
    await tick();
    expect(t.repository.listPendingOtpRequests.mock.calls[0]).toEqual([undefined, 'jwt']);
  });
});

describe('security review round 2', () => {
  const closed = (t: T) => t.events.filter((e) => e.type === 'closed');

  it('S6: a hint while inactive lists that id on app-active, not an unfiltered list', async () => {
    const t = setup();
    t.manager.start();
    await tick();
    t.state.active = false;
    t.hint('h1');
    t.state.active = true;
    t.repository.listPendingOtpRequests.mockClear();
    t.manager.onAppActive();
    await tick();
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledWith('h1', 'jwt');
    expect(t.repository.listPendingOtpRequests).not.toHaveBeenCalledWith(undefined, 'jwt');
    expect(t.repository.listPendingOtpRequests).toHaveBeenCalledTimes(1);
  });

  it('S7: a launch id while inactive lists that id (filtered) on app-active', async () => {
    const t = setup({ active: false });
    t.manager.dispose();
    const active = { v: false };
    const repository = t.repository;
    const manager = new OtpManager({
      templateCacheScope: 'test-scope',
      native: { ...t.native, consumeLaunchOtpHint: async () => 'launch1' },
      repository,
      currentAccessToken: async () => 'jwt',
      isAppActive: () => active.v,
      now: () => Date.now(),
      setTimer: (fn, ms) => setTimeout(fn, ms),
      clearTimer: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
      subscribeToHints: () => ({ remove: () => {} }),
    });
    manager.start();
    await tick();
    expect(repository.listPendingOtpRequests).not.toHaveBeenCalled();
    active.v = true;
    manager.onAppActive();
    await tick();
    expect(repository.listPendingOtpRequests).toHaveBeenCalledWith('launch1', 'jwt');
    expect(repository.listPendingOtpRequests).toHaveBeenCalledTimes(2); // scoped + first unfiltered
  });

  it('D23: a withdrawn request emits closed once; expiry emits expired, not closed', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1'), req('m2', { expiresAt: SEC + 10 })]);
    t.manager.start();
    await tick();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m2', { expiresAt: SEC + 10 })]);
    t.manager.refresh();
    await tick();
    t.manager.refresh();
    await tick();
    expect(closed(t)).toEqual([{ type: 'closed', requestId: 'm1' }]);
    await tick(11_000);
    expect(t.events.filter((e) => e.type === 'expired')).toEqual([{ type: 'expired', requestId: 'm2' }]);
    expect(closed(t)).toHaveLength(1);
  });

  it('D23: an identity change emits closed for the open request, not for an answered one', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1'), req('m2')]);
    t.manager.start();
    await tick();
    await t.manager.presenter.answer('m1', 'primary');
    t.manager.identityChanged();
    expect(closed(t)).toEqual([{ type: 'closed', requestId: 'm2' }]);
  });
});

describe('security review round 3', () => {
  it('S1: a closed listener runs after the gate closed and the entries are gone', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1')]);
    t.manager.start();
    await tick();
    const seen: Array<Promise<unknown>> = [];
    t.manager.onOtpEvent((e) => {
      if (e.type !== 'closed') return;
      seen.push(errCode(t.manager.respond(e.requestId, 'CONFIRMED')));
      seen.push(errCode(t.manager.presenter.answer(e.requestId, 'primary')));
      seen.push(t.manager.getPending());
      t.manager.refresh();
    });
    t.repository.listPendingOtpRequests.mockClear();
    t.manager.closeGate();
    await tick();
    expect(seen).toHaveLength(3);
    expect(await seen[0]).toBe('E_OTP_UNKNOWN_REQUEST');
    expect(await seen[1]).toBe('E_OTP_UNKNOWN_REQUEST');
    expect(await seen[2]).toEqual([]);
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
    expect(t.repository.listPendingOtpRequests).not.toHaveBeenCalled();
  });

  it('S7: the hint listener exists before consumeLaunchOtpHint signals ready', async () => {
    const t = setup();
    t.manager.dispose();
    const order: string[] = [];
    const manager = new OtpManager({
      templateCacheScope: 'test-scope',
      native: {
        ...t.native,
        consumeLaunchOtpHint: async () => {
          order.push('consume');
          return null;
        },
      },
      repository: t.repository,
      currentAccessToken: async () => 'jwt',
      isAppActive: () => true,
      now: () => Date.now(),
      setTimer: (fn, ms) => setTimeout(fn, ms),
      clearTimer: (h) => clearTimeout(h as ReturnType<typeof setTimeout>),
      subscribeToHints: () => {
        order.push('subscribe');
        return { remove: () => {} };
      },
    });
    manager.start();
    await tick();
    expect(order).toEqual(['subscribe', 'consume']);
  });

  it('M1/D23: a request the server omits after its expiresAt emits expired, not closed', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1', { expiresAt: SEC + 10 })]);
    t.manager.start();
    await tick();
    // The clock passes expiresAt before the expiry timer has run.
    jest.setSystemTime(NOW + 11_000);
    t.repository.listPendingOtpRequests.mockResolvedValue([]);
    t.manager.refresh();
    await tick();
    expect(t.events.filter((e) => e.type === 'expired')).toEqual([{ type: 'expired', requestId: 'm1' }]);
    expect(t.events.filter((e) => e.type === 'closed')).toEqual([]);
  });
});

describe('security review round 4', () => {
  it('S1: the presenter hears of a gate close only after the entries and answers are retired', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1')]);
    t.manager.start();
    await tick();
    expect(t.current()?.request.requestId).toBe('m1');
    const seen: Array<Promise<unknown>> = [];
    t.manager.presenter.subscribe((p) => {
      if (p !== null) return;
      // The modal's onClose answering synchronously.
      seen.push(errCode(t.manager.presenter.answer('m1', 'primary')));
      seen.push(errCode(t.manager.respond('m1', 'CONFIRMED')));
    });
    t.manager.closeGate();
    await tick();
    expect(seen).toHaveLength(2);
    expect(await seen[0]).toBe('E_OTP_UNKNOWN_REQUEST');
    expect(await seen[1]).toBe('E_OTP_UNKNOWN_REQUEST');
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
  });

  it('S1: respondToOtp rejects while the gate is closed, even for a request it knows', async () => {
    const t = setup();
    t.manager.closeGate();
    const sim = t.manager.simulateOtp({ mode: 'code', code: '1234' })!;
    expect(await errCode(t.manager.respond(sim.requestId, 'CONFIRMED'))).toBe('E_OTP_UNKNOWN_REQUEST');
    t.manager.openGate();
    expect(await errCode(t.manager.respond(sim.requestId, 'CONFIRMED'))).toBeUndefined();
  });

  it('S1: a withdrawn request is forgotten before the presenter closes its screen', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1')]);
    t.manager.start();
    await tick();
    const seen: Array<Promise<unknown>> = [];
    t.manager.presenter.subscribe((p) => {
      if (p === null) seen.push(errCode(t.manager.respond('m1', 'CONFIRMED')));
    });
    t.repository.listPendingOtpRequests.mockResolvedValue([]);
    t.manager.refresh();
    await tick();
    expect(await seen[0]).toBe('E_OTP_UNKNOWN_REQUEST');
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
  });

  it('P1: no request event for a queued entry the same list then closes', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([
      req('m1', { expiresAt: SEC + 10 }),
      req('m2'),
    ]);
    t.manager.start();
    await tick();
    expect(t.current()?.request.requestId).toBe('m1');
    // m1 expires in this list (the clock passed it), which would free the screen for m2;
    // the same list no longer returns m2.
    jest.setSystemTime(NOW + 11_000);
    t.repository.listPendingOtpRequests.mockResolvedValue([]);
    t.manager.refresh();
    await tick();
    const about = (id: string) =>
      t.events.filter((e) => 'requestId' in e && e.requestId === id).map((e) => e.type);
    expect(about('m1')).toEqual(['expired']);
    expect(about('m2')).toEqual(['closed']);
    expect(t.events.filter((e) => e.type === 'request').map((e: any) => e.request.requestId)).toEqual(['m1']);
    expect(t.current()).toBeNull();
  });
});

describe('getPending', () => {
  it('returns the server list minus answered requests, without delivering', async () => {
    const t = setup({ active: false });
    t.repository.listPendingOtpRequests.mockResolvedValue([req('a'), req('b')]);
    expect((await t.manager.getPending()).map((r) => r.requestId)).toEqual(['a', 'b']);
    expect(t.current()).toBeNull();
  });
});

describe('simulate', () => {
  it('is local only: shown, never sent, answering reports local_only', async () => {
    const t = setup({ appearance: {
      title: 'Local appearance',
      logoUrl: 'https://example.test/logo.png',
      imageUrl: 'https://example.test/illustration.png',
    } });
    const r = t.manager.simulateOtp({ mode: 'code', code: '1234' });
    expect(r).toMatchObject({ mode: 'code', code: '1234' });
    expect(r?.requestId).toMatch(/^sim-/);
    await tick();
    expect(t.current()?.request.requestId).toBe(r?.requestId);
    expect(t.current()?.template.title).toBe('Local appearance');
    expect(t.current()?.logoUrl).toBeUndefined();
    expect(t.current()?.template.imageUrl).toBeUndefined();
    expect(t.repository.getOtpTemplate).not.toHaveBeenCalled();

    t.repository.listPendingOtpRequests.mockResolvedValue([]);
    t.manager.refresh();
    await tick();
    expect(t.current()).not.toBeNull(); // never listed away

    await t.manager.presenter.answer(r!.requestId, 'primary');
    expect(results(t)).toMatchObject([{ status: 'local_only' }]);
    expect(t.repository.respondOtp).not.toHaveBeenCalled();
    expect(t.native.dismissOtpNotification).not.toHaveBeenCalled();
  });

  it('validates mode and code', () => {
    const t = setup();
    expect(t.manager.simulateOtp({ mode: 'code', code: 'abc' })).toBeNull();
    expect(t.manager.simulateOtp({ mode: 'code' })).toBeNull();
    expect(t.manager.simulateOtp({ mode: 'x' as any })).toBeNull();
    expect(t.manager.simulateOtp({ mode: 'approve', code: 'ignored' })).not.toHaveProperty('code');
  });
});

describe('secrecy and hard rules', () => {
  it('never puts the code or the result in an event or a console call', async () => {
    const t = setup();
    t.repository.listPendingOtpRequests.mockResolvedValue([req('m1'), req('m2', { mode: 'approve', code: undefined })]);
    t.manager.start();
    await tick();
    t.repository.respondOtp.mockRejectedValueOnce(new ConnectError('x', Code.InvalidArgument));
    await errCode(t.manager.presenter.answer('m1', 'primary'));
    t.repository.respondOtp.mockRejectedValueOnce(new ConnectError('x', Code.Unavailable));
    void t.manager.presenter.answer('m2', 'primary');
    await tick(5000);
    t.manager.identityChanged();
    const out = JSON.stringify([
      t.events,
      (console.warn as jest.Mock).mock.calls,
      (console.log as jest.Mock).mock.calls,
    ]);
    for (const secret of [CODE, 'CONFIRMED', 'APPROVED']) expect(out).not.toContain(secret);
    expect(t.native.setSocketHandlerRegistered).not.toHaveBeenCalled();
  });
});

describe('through the SDK entry point', () => {
  beforeEach(() => {
    jest.useFakeTimers({ doNotFake: ['setImmediate', 'nextTick', 'queueMicrotask'] });
    jest.setSystemTime(NOW);
  });
  afterEach(() => {
    delete (globalThis as any).__DEV__;
  });

  function load() {
    const t = loadSdk();
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    const list = jest
      .spyOn(DefaultPushRepository.prototype, 'listPendingOtpRequests')
      .mockResolvedValue([]);
    // The kit's fake fetch mints an empty token.
    const { DefaultAuthDataSource } = require('../src/api/authDataSource');
    jest.spyOn(DefaultAuthDataSource.prototype, 'currentAccessToken').mockResolvedValue('jwt');
    return { ...t, list };
  }

  it('initialize + mounting the modal + a handler never call setSocketHandlerRegistered', async () => {
    const { sdk, native } = load();
    await sdk.initialize(baseConfig);
    const { getOtpPresenter } = require('../src/otp/presenter');
    const off = getOtpPresenter().subscribe(() => {});
    sdk.setOtpHandler(jest.fn());
    await realFlush();
    off();
    expect(native.setSocketHandlerRegistered).not.toHaveBeenCalled();
  });

  it('leaves the screen idle when the automatic list returns UNIMPLEMENTED', async () => {
    const { sdk, list } = load();
    const { getOtpPresenter } = require('../src/otp/presenter') as typeof import('../src/otp/presenter');
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    const fetch = jest.spyOn(DefaultPushRepository.prototype, 'getOtpTemplate');
    const respond = jest.spyOn(DefaultPushRepository.prototype, 'respondOtp');
    const seen = jest.fn();
    const off = getOtpPresenter().subscribe(seen);
    list.mockRejectedValue(new ConnectError('OTP is unavailable on this backend', Code.Unimplemented));

    await sdk.initialize(baseConfig);
    await realFlush();
    await tick(5 * OTP_FOREGROUND_LIST_INTERVAL_MS);
    await realFlush();

    expect(list.mock.calls).toEqual([[undefined, 'jwt']]);
    expect(seen).toHaveBeenCalledWith(null);
    expect(seen.mock.calls.every(([screen]) => screen === null)).toBe(true);
    expect(fetch).not.toHaveBeenCalled();
    expect(respond).not.toHaveBeenCalled();
    off();
  });

  it('respondToOtp before initialize rejects E_OTP_UNKNOWN_REQUEST', async () => {
    const { sdk } = load();
    expect(await errCode(sdk.respondToOtp('x', 'APPROVED'))).toBe('E_OTP_UNKNOWN_REQUEST');
  });

  it('a handler set before initialize gets the fetched request; a hint lists that id', async () => {
    const { sdk, list } = load();
    const handler = jest.fn();
    sdk.setOtpHandler(handler);
    await sdk.initialize(baseConfig);
    sdk.setDeviceToken('token-1');
    await sdk.setIdentity({ userID: 'alice', signedUserID: 's1' });
    await realFlush();
    list.mockClear();
    list.mockResolvedValue([req('p1')]);
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'p1' });
    await realFlush();
    expect(list).toHaveBeenCalledWith('p1', expect.any(String));
    expect(handler).toHaveBeenCalledTimes(1);
    expect(handler.mock.calls[0][0]).toMatchObject({ requestId: 'p1', code: CODE });
  });

  it('copies nested appearance for queued requests and resets it on a new account initialization', async () => {
    const { sdk, list } = load();
    const { getOtpPresenter } = require('../src/otp/presenter') as typeof import('../src/otp/presenter');
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    const respond = jest.spyOn(DefaultPushRepository.prototype, 'respondOtp').mockResolvedValue('accepted');
    const appearance = {
      title: 'First account',
      primaryButton: { text: 'Verify', style: 'text' as const },
    };
    const seen: Array<OtpPresentation | null> = [];
    const off = getOtpPresenter().subscribe(p => seen.push(p));
    const current = () => seen[seen.length - 1];
    const events: OtpEvent[] = [];
    const sub = sdk.onOtpEvent(e => events.push(e));
    list.mockResolvedValue([req('one'), req('two')]);
    await sdk.initialize({ ...baseConfig, otpAppearance: appearance });
    await realFlush();
    expect(current()?.template.title).toBe('First account');
    expect(current()?.template.primaryButton).toMatchObject({ text: 'Verify', style: 'text' });

    appearance.title = 'Mutated';
    appearance.primaryButton.text = 'Mutated';
    await getOtpPresenter().answer('one', 'primary');
    expect(current()?.request.requestId).toBe('two');
    expect(current()?.template.title).toBe('First account');
    expect(current()?.template.primaryButton.text).toBe('Verify');

    list.mockResolvedValue([]);
    await sdk.initialize({ ...baseConfig, projectID: 'other-project', clientID: 'other-client' });
    await realFlush();
    expect(current()).toBeNull();
    expect(events).toContainEqual({ type: 'closed', requestId: 'two' });
    await expect(sdk.respondToOtp('two', 'CONFIRMED')).rejects.toMatchObject({ code: 'E_OTP_UNKNOWN_REQUEST' });

    list.mockResolvedValue([req('three', { mode: 'approve', code: undefined })]);
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'three' });
    await realFlush();
    expect(current()?.request.requestId).toBe('three');
    expect(current()?.template).toMatchObject({
      title: 'Verification',
      primaryButton: { text: 'Approve', style: 'filled' },
    });
    expect(respond).toHaveBeenCalledTimes(1);
    off();
    sub.remove();
  });

  it('keeps only the latest manager when a closed event reenters initialize', async () => {
    const { sdk, list } = load();
    const { KeychainTokenStorage } = require('../src/api/tokenStorage') as typeof import('../src/api/tokenStorage');
    const { DefaultAuthDataSource } = require('../src/api/authDataSource') as typeof import('../src/api/authDataSource');
    jest.spyOn(DefaultAuthDataSource.prototype, 'currentAccessToken').mockRestore();
    jest.spyOn(KeychainTokenStorage.prototype, 'read').mockImplementation(async function (this: unknown) {
      return { accessToken: (this as { service: string }).service } as any;
    });
    const initial = { ...baseConfig, clientID: 'initial' };
    const superseded = { ...baseConfig, clientID: 'superseded' };
    const latest = { ...baseConfig, clientID: 'latest' };
    list.mockResolvedValue([req('old')]);
    await sdk.initialize(initial);
    await realFlush();

    let reentered: Promise<void> | undefined;
    sdk.onOtpEvent((event) => {
      if (event.type === 'closed' && event.requestId === 'old') reentered = sdk.initialize(latest);
    });
    list.mockClear().mockResolvedValue([]);
    await sdk.initialize(superseded);
    expect(reentered).toBeDefined();
    await reentered;
    await realFlush();
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'new-hint' });
    await realFlush();

    expect((global as any).__sinchPushListenerCount()['SinchPush:onOtpHint']).toBe(1);
    expect(list.mock.calls).toEqual([
      [undefined, expect.stringContaining('.latest.')],
      ['new-hint', expect.stringContaining('.latest.')],
    ]);
  });

  it('never sends a previous account token to a new account without a stored token', async () => {
    const { sdk } = load();
    const { KeychainTokenStorage } = require('../src/api/tokenStorage') as typeof import('../src/api/tokenStorage');
    const { DefaultAuthDataSource } = require('../src/api/authDataSource') as typeof import('../src/api/authDataSource');
    jest.spyOn(DefaultAuthDataSource.prototype, 'currentAccessToken').mockRestore();
    jest.spyOn(KeychainTokenStorage.prototype, 'read').mockImplementation(async function (this: unknown) {
      const service = (this as { service: string }).service;
      return service.includes('.client-1.') ? { accessToken: 'old-account-token' } as any : null;
    });
    const originalFetch = globalThis.fetch;
    const mintHeaders: Array<string | null> = [];
    globalThis.fetch = (input, init) => {
      if (String(input).includes('https://latest-chat.example.test/')) {
        mintHeaders.push(new Headers(init?.headers).get('authorization'));
      }
      return originalFetch(input, init);
    };
    await sdk.initialize(baseConfig);
    await realFlush();
    await sdk.initialize({
      ...baseConfig, clientID: 'latest', env: 'custom',
      customChatApiUrl: 'https://latest-chat.example.test',
      customPushApiUrl: 'https://latest-push.example.test',
    });
    await sdk.setIdentity({ userID: 'latest-user', signedUserID: 'latest-signature' });
    expect(mintHeaders).toEqual([null]);
  });

  it.each(['ios', 'android'] as const)('uses the %s app locale for the built-in action labels', async (os) => {
    const { sdk, list } = load();
    const { Platform, I18nManager, Settings } = require('react-native');
    const { getOtpPresenter } = require('../src/otp/presenter') as typeof import('../src/otp/presenter');
    Platform.OS = os;
    if (os === 'ios') {
      jest.spyOn(Settings, 'get').mockImplementation((key) => key === 'AppleLanguages' ? ['ar-SA'] : 'en_US');
    } else {
      jest.spyOn(I18nManager, 'getConstants').mockReturnValue({ localeIdentifier: 'ar_EG' });
    }
    list.mockResolvedValue([req('localized', { mode: 'approve' })]);
    const seen = jest.fn();
    const off = getOtpPresenter().subscribe(seen);
    await sdk.initialize({ ...baseConfig, otpAppearance: { primaryButton: { text: ' ' } } });
    await realFlush();

    expect(seen).toHaveBeenLastCalledWith(expect.objectContaining({
      template: expect.objectContaining({
        primaryButton: expect.objectContaining({ text: 'موافقة' }),
        cancelButton: expect.objectContaining({ text: 'إلغاء' }),
      }),
    }));
    off();
  });

  it.each([
    ['project', { projectID: 'second-project' }],
    ['endpoint', { env: 'custom' as const, customPushApiUrl: 'https://push.example.test', customChatApiUrl: 'https://chat.example.test' }],
  ] as const)('isolates the persisted lab cache by %s', async (_field, config) => {
    const { sdk, native } = load();
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    const fetch = jest.spyOn(DefaultPushRepository.prototype, 'getOtpTemplate')
      .mockResolvedValueOnce({ ...template, title: 'Project A' })
      .mockResolvedValueOnce({ ...template, title: 'Project B' });
    let cache: string | null = null;
    jest.spyOn(native, 'getOtpTemplateCache').mockImplementation(async () => cache);
    jest.spyOn(native, 'setOtpTemplateCache').mockImplementation(async (value) => { cache = value as string | null; });
    (globalThis as any).__DEV__ = true;

    await sdk.initialize(baseConfig);
    await expect(sdk.__fetchOtpTemplate()).resolves.toMatchObject({
      outcome: 'fetched', template: { title: 'Project A' },
    });
    await sdk.initialize({ ...baseConfig, ...config });
    await expect(sdk.__fetchOtpTemplate()).resolves.toMatchObject({
      outcome: 'fetched', template: { title: 'Project B' },
    });
    await sdk.initialize(baseConfig);
    await expect(sdk.__fetchOtpTemplate()).resolves.toMatchObject({
      outcome: 'cached', template: { title: 'Project A' },
    });
    expect(fetch).toHaveBeenCalledTimes(2);
  });

  it('drops an in-flight lab fetch when its manager is retired', async () => {
    const { sdk, native } = load();
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    let finishFetch!: (value: typeof template) => void;
    const pendingTemplate = new Promise<typeof template>((resolve) => { finishFetch = resolve; });
    const fetch = jest.spyOn(DefaultPushRepository.prototype, 'getOtpTemplate')
      .mockReturnValueOnce(pendingTemplate)
      .mockResolvedValueOnce({ ...template, title: 'Account B' });
    const write = jest.spyOn(native, 'setOtpTemplateCache');
    (globalThis as any).__DEV__ = true;

    await sdk.initialize(baseConfig);
    const oldLookup = sdk.__fetchOtpTemplate();
    await realFlush();
    expect(fetch).toHaveBeenCalledTimes(1);
    await sdk.initialize({ ...baseConfig, clientID: 'account-b' });
    finishFetch({ ...template, title: 'Retired account A' });
    await expect(oldLookup).resolves.toBeNull();
    expect(write).not.toHaveBeenCalled();
    await expect(sdk.__fetchOtpTemplate()).resolves.toMatchObject({
      outcome: 'fetched', template: { title: 'Account B' },
    });
  });

  it.each(['reinitialize', 'change identity', 'reinitialize and rollback fails'] as const)(
    'isolates a retired native write from the next account when we %s',
    async (transition) => {
      const { sdk, native } = load();
      const { DefaultPushRepository } = require('../src/api/pushRepository');
      const fetch = jest.spyOn(DefaultPushRepository.prototype, 'getOtpTemplate')
        .mockResolvedValueOnce({ ...template, title: 'Retired account A' })
        .mockResolvedValueOnce({ ...template, title: 'Account B' });
      let cache: string | null = JSON.stringify({ v: 1, entries: { '@default': template } });
      const oldBlob = cache;
      let finishWrite!: () => void;
      const writing = new Promise<void>((resolve) => { finishWrite = resolve; });
      jest.spyOn(native, 'getOtpTemplateCache').mockImplementation(async () => cache);
      const write = jest.spyOn(native, 'setOtpTemplateCache')
        .mockImplementation(async (value) => { cache = value as string | null; })
        .mockImplementationOnce(async (value) => {
          cache = value as string | null;
          await writing;
        });
      const events = jest.fn();
      sdk.onOtpEvent(events);
      (globalThis as any).__DEV__ = true;
      await sdk.initialize(baseConfig);
      const oldLookup = sdk.__fetchOtpTemplate();
      await realFlush();
      expect(write).toHaveBeenCalledTimes(1);
      expect(cache).toContain('Retired account A');

      if (transition === 'change identity') {
        await sdk.setIdentity({ userID: 'account-b', signedUserID: 's2' });
      } else {
        await sdk.initialize({ ...baseConfig, clientID: 'account-b' });
      }
      if (transition === 'reinitialize and rollback fails') {
        write.mockRejectedValueOnce(new Error('native write failed'));
      }
      const nextLookup = sdk.__fetchOtpTemplate();
      await realFlush();
      expect(fetch).toHaveBeenCalledTimes(1);
      finishWrite();
      await expect(oldLookup).resolves.toBeNull();
      await expect(nextLookup).resolves.toMatchObject({
        outcome: 'fetched', template: { title: 'Account B' },
      });
      expect(write).toHaveBeenNthCalledWith(2, oldBlob);
      expect(cache).not.toContain('Retired account A');
      expect(events.mock.calls.filter(([e]) => e.type === 'template')).toHaveLength(1);
    },
  );

  it('the explicit lab lookup reaches the RPC with an empty cache, only in dev', async () => {
    const { sdk, native } = load();
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    const fetch = jest.spyOn(DefaultPushRepository.prototype, 'getOtpTemplate').mockResolvedValue(template);
    const readCache = jest.spyOn(native, 'getOtpTemplateCache').mockResolvedValue(null);
    const events: OtpEvent[] = [];
    const sub = sdk.onOtpEvent(e => events.push(e));
    await sdk.initialize(baseConfig);
    await expect(sdk.__fetchOtpTemplate('test-lab')).resolves.toBeNull();
    expect(fetch).not.toHaveBeenCalled();
    (globalThis as any).__DEV__ = true;
    await expect(sdk.__fetchOtpTemplate('test-lab')).resolves.toMatchObject({ outcome: 'fetched' });
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(fetch).toHaveBeenCalledWith('test-lab', 'jwt');
    expect(readCache).toHaveBeenCalledTimes(2);
    expect(events).toEqual([{ type: 'template', requestId: 'lab', outcome: 'fetched', templateId: 'test-lab', version: 1 }]);
    sub.remove();
  });

  it('setIdentity to another user drops the previous user requests and lists again; the same user keeps them', async () => {
    const { sdk, list } = load();
    await sdk.initialize(baseConfig);
    sdk.setDeviceToken('token-1');
    await sdk.setIdentity({ userID: 'alice', signedUserID: 's1' });
    await realFlush();
    sdk.setOtpHandler(jest.fn());
    list.mockResolvedValue([req('p1')]);
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'p1' });
    await realFlush();

    list.mockClear();
    list.mockResolvedValue([]);
    await sdk.setIdentity({ userID: 'alice', signedUserID: 's2' });
    await realFlush();
    expect(list).not.toHaveBeenCalled();
    expect(await errCode(sdk.respondToOtp('p1', 'CONFIRMED'))).not.toBe('E_OTP_UNKNOWN_REQUEST');

    await sdk.setIdentity({ userID: 'bob', signedUserID: 's3' });
    await realFlush();
    expect(list).toHaveBeenCalledWith(undefined, expect.any(String));
    expect(await errCode(sdk.respondToOtp('p1', 'CONFIRMED'))).toBe('E_OTP_UNKNOWN_REQUEST');
  });

  it('removeIdentity drops pending requests', async () => {
    const { sdk, list } = load();
    await sdk.initialize(baseConfig);
    await sdk.setIdentity({ userID: 'u', signedUserID: 's' });
    sdk.setOtpHandler(jest.fn());
    list.mockResolvedValue([req('p3')]);
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'p3' });
    await realFlush();
    await sdk.removeIdentity({ userID: 'u', signedUserID: 's' });
    await realFlush();
    expect(await errCode(sdk.respondToOtp('p3', 'APPROVED'))).toBe('E_OTP_UNKNOWN_REQUEST');
  });

  it('S1: during a pending setIdentity to another user nothing is listed; success reopens, failure keeps it closed', async () => {
    const { sdk, list } = load();
    await sdk.initialize(baseConfig);
    sdk.setDeviceToken('token-1');
    await sdk.setIdentity({ userID: 'alice', signedUserID: 's1' });
    await realFlush();
    const { DefaultAuthDataSource } = require('../src/api/authDataSource');
    let release: () => void = () => {};
    const gate = new Promise<void>((r) => (release = r));
    const gen = jest
      .spyOn(DefaultAuthDataSource.prototype, 'generateToken')
      .mockImplementationOnce(async () => {
        await gate;
        throw new Error('mint failed');
      });
    list.mockClear();
    const p = sdk.setIdentity({ userID: 'bob', signedUserID: 's3' }).catch(() => 'failed');
    await realFlush();
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'h1' });
    expect(await sdk.getPendingOtpRequests()).toEqual([]);
    release();
    expect(await p).toBe('failed');
    await realFlush();
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'h1' });
    expect(await sdk.getPendingOtpRequests()).toEqual([]);
    expect(list).not.toHaveBeenCalled();
    gen.mockRestore();
    await sdk.setIdentity({ userID: 'bob', signedUserID: 's3' });
    await realFlush();
    expect(list).toHaveBeenCalled();
  });

  it('S1: a retry for the same user after a failure that stored its token reopens the gate', async () => {
    const { sdk, list } = load();
    await sdk.initialize(baseConfig);
    sdk.setDeviceToken('token-1');
    await sdk.setIdentity({ userID: 'alice', signedUserID: 's1' });
    await realFlush();
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    const sub = jest
      .spyOn(DefaultPushRepository.prototype, 'sendDeviceToken')
      .mockRejectedValueOnce(new Error('subscribe failed'));
    // bob's token is stored, then Subscribe fails: the gate stays closed.
    await expect(sdk.setIdentity({ userID: 'bob', signedUserID: 's3' })).rejects.toThrow(
      'subscribe failed',
    );
    await realFlush();
    list.mockClear();
    expect(await sdk.getPendingOtpRequests()).toEqual([]);
    expect(list).not.toHaveBeenCalled();
    sub.mockRestore();
    // Same owner now (bob's token is stored), so only "any success reopens" lets this list.
    await sdk.setIdentity({ userID: 'bob', signedUserID: 's3' });
    await realFlush();
    expect(list).toHaveBeenCalled();
  });

  it('S1: a setIdentity queued ahead of removeIdentity cannot reopen the gate mid-removal', async () => {
    const { sdk, list } = load();
    const { DefaultAuthRepository, AuthModel } = require('../src/api/authRepository');
    jest.spyOn(DefaultAuthRepository.prototype, 'createSignedToken').mockImplementation(
      async (config: any, userId: unknown, signedUserId: unknown) =>
        new AuthModel({ ...config, accessToken: 'jwt', sinchIdentity: { kind: 'selfSigned', userId, signedUserId } }),
    );
    await sdk.initialize(baseConfig);
    sdk.setDeviceToken('token-1');
    await sdk.setIdentity({ userID: 'alice', signedUserID: 's1' });
    await realFlush();
    const { DefaultPushRepository } = require('../src/api/pushRepository');
    let release: () => void = () => {};
    const unsub = jest
      .spyOn(DefaultPushRepository.prototype, 'unsubscribe')
      .mockImplementation(() => new Promise<void>((r) => (release = r)));
    const set = sdk.setIdentity({ userID: 'bob', signedUserID: 's2' });
    const rem = sdk.removeIdentity({ userID: 'bob', signedUserID: 's2' });
    await set;
    await realFlush();
    expect(unsub).toHaveBeenCalled();
    list.mockClear();
    list.mockResolvedValue([req('p1')]);
    (global as any).__fireSinchPushEvent('SinchPush:onOtpHint', { messageId: 'p1' });
    await realFlush();
    expect(await sdk.getPendingOtpRequests()).toEqual([]);
    expect(list).not.toHaveBeenCalled();
    release();
    await rem;
    await realFlush();
    expect(await sdk.getPendingOtpRequests()).toEqual([req('p1')]);
  });

  describe('S3: https only', () => {
    const custom = (url: string) => ({
      ...baseConfig,
      env: 'custom' as const,
      customPushApiUrl: url,
      customChatApiUrl: 'https://chat.example.test',
    });
    function spies() {
      const { DefaultPushRepository } = require('../src/api/pushRepository');
      return {
        tpl: jest.spyOn(DefaultPushRepository.prototype, 'getOtpTemplate'),
        resp: jest.spyOn(DefaultPushRepository.prototype, 'respondOtp'),
      };
    }

    it('http with __DEV__ false never reaches the repository', async () => {
      const { sdk, list } = load();
      const { tpl, resp } = spies();
      await sdk.initialize(custom('http://push.example.test'));
      await realFlush();
      await expect(sdk.getPendingOtpRequests()).rejects.toThrow('OTP requires https');
      expect(list).not.toHaveBeenCalled();
      expect(tpl).not.toHaveBeenCalled();
      expect(resp).not.toHaveBeenCalled();
    });

    it('https works', async () => {
      const { sdk, list } = load();
      await sdk.initialize(custom('https://push.example.test'));
      await realFlush();
      expect(list).toHaveBeenCalled();
    });

    it('http works when __DEV__ is true', async () => {
      (globalThis as any).__DEV__ = true;
      const { sdk, list } = load();
      await sdk.initialize(custom('http://push.example.test'));
      await realFlush();
      expect(list).toHaveBeenCalled();
    });
  });

  it('__simulateOtp is dev only', async () => {
    const { sdk } = load();
    await sdk.initialize(baseConfig);
    expect(sdk.__simulateOtp({ mode: 'approve' })).toBeNull();
    (globalThis as any).__DEV__ = true;
    expect(sdk.__simulateOtp({ mode: 'approve' })).toMatchObject({ mode: 'approve' });
  });
});
