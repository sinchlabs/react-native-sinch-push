// The OTP manager (CONTRACT §0, pull model). A push or relay message is only a
// hint: the manager lists the pending requests from the server, keeps them in
// memory, shows the oldest one (or hands them to a custom handler) and answers
// with `RespondOtp`, retrying transient failures in memory until `expiresAt`.
//
// Hard rules: it never calls `setSocketHandlerRegistered` (a global flag that
// would silence every relay notification), never sends `EXPIRED` (D12), never
// logs or emits `code` / the result value (D16), and persists nothing.

import { Code, ConnectError } from '@connectrpc/connect';
import type { OtpRespondOutcome } from '../api/pushRepository';
import { appearanceTemplate } from './appearance';
import { OtpResultPolicy, otpError } from './resultPolicy';
import {
  clearScopedOtpTemplateCache,
  OtpTemplateStore,
  scopedOtpTemplateCache,
  type OtpTemplateResolution,
} from './template';
import {
  OtpErrorCode,
  type OtpAction,
  type OtpAnswerStatus,
  type OtpAppearance,
  type OtpEvent,
  type OtpHandler,
  type OtpMode,
  type OtpPresentation,
  type OtpPresenter,
  type OtpRequest,
  type OtpTemplate,
} from './types';

/** Backoff of the in-memory answer retry: 2 s doubling, at most 30 s. */
export const OTP_RETRY_BASE_MS = 2000;
export const OTP_RETRY_MAX_MS = 30_000;
/** An unfiltered list runs at most this often on app-active (a hint or `refresh` ignores it). */
export const OTP_FOREGROUND_LIST_INTERVAL_MS = 30_000;

const MAX_TIMER_MS = 2_147_483_647;
/** Answered / expired entries older than this past `expiresAt` are forgotten. */
const TERMINAL_KEEP_MS = 300_000;
const CODE_RE = /^[0-9]{4,10}$/;

export interface OtpManagerDeps {
  appearance?: OtpAppearance;
  locale?(): string | undefined;
  templateCacheScope: string;
  native: {
    getOtpTemplateCache(): Promise<string | null>;
    setOtpTemplateCache(json: string | null): Promise<void>;
    dismissOtpNotification(requestId: string): Promise<void>;
    /** Once: the OTP message id of the notification tap that cold-started the app, else `null`. */
    consumeLaunchOtpHint?(): Promise<string | null>;
  };
  repository: {
    getOtpTemplate(templateId: string | undefined, accessToken: string): Promise<OtpTemplate>;
    listPendingOtpRequests(
      messageId: string | undefined,
      accessToken: string,
    ): Promise<OtpRequest[]>;
    respondOtp(messageId: string, result: string, accessToken: string): Promise<OtpRespondOutcome>;
  };
  currentAccessToken(): Promise<string | null | undefined>;
  /** `AppState.currentState === 'active'`: nothing is delivered otherwise. */
  isAppActive(): boolean;
  /** Accept `http://` template images (dev against a local stack only). */
  allowHttpImages?: boolean;
  /** Epoch milliseconds. */
  now(): number;
  setTimer(fn: () => void, ms: number): unknown;
  clearTimer(handle: unknown): void;
  /** The native `SinchPush:onOtpHint` event. */
  subscribeToHints(handler: (messageId: string) => void): { remove(): void };
}

type State = 'pending' | 'presenting' | 'shown' | 'handed_off' | 'answered' | 'expired';

interface Entry {
  request: OtpRequest;
  state: State;
  timer: unknown;
  /** Handler generation this request was last handed to. */
  handedGen: number;
  announced: boolean;
  /** Dev preview: never listed away, never sent. */
  simulated: boolean;
}

/** What one list call saw of one request id; `seq` is the list's start order. */
interface Observation {
  seq: number;
  present: boolean;
}

interface Job {
  entry: Entry;
  result: string;
  action: OtpAction;
  failures: number;
  timer: unknown;
  running: boolean;
  resolve(): void;
  reject(e: Error): void;
}

const TRANSIENT_CODES: ReadonlySet<number> = new Set([
  Code.Unavailable,
  Code.DeadlineExceeded,
  Code.Unknown,
  Code.Internal,
  Code.ResourceExhausted,
  Code.Aborted,
  Code.Unauthenticated,
]);

const isOpen = (e: Entry): boolean => e.state !== 'answered' && e.state !== 'expired';

const warn = (message: string): void => {
  // eslint-disable-next-line no-console
  console.warn(message);
};

export class OtpManager {
  /** The seam `<SinchOtpModal />` subscribes to; register it with `setOtpPresenter`. */
  readonly presenter: OtpPresenter;

  /** Insertion order = oldest first. */
  private readonly entries = new Map<string, Entry>();
  private readonly jobs = new Set<Job>();
  private readonly presenterListeners = new Set<(p: OtpPresentation | null) => void>();
  private readonly eventListeners = new Set<(e: OtpEvent) => void>();
  private templates: OtpTemplateStore | null = null;
  private handler: OtpHandler | null = null;
  private handlerGen = 0;
  private presentation: OtpPresentation | null = null;
  private presentingId: string | null = null;
  /** Bumped whenever the screen is taken away, including from a request event listener. */
  private presentGen = 0;
  /** Identity epoch: a list or answer started under an older one is dropped. */
  private epoch = 0;
  private lastListAt: number | null = null;
  private listed = false;
  /** Hint / launch ids that arrived while the app was inactive: one scoped list each on app-active. */
  private readonly waitingIds = new Set<string>();
  private simSeq = 0;
  /** Start order of list calls. */
  private listSeq = 0;
  /** Per-id observations of lists; ids an unfiltered list did not return are implied absent. */
  private readonly observed = new Map<string, Observation>();
  /** Start seq of the newest completed unfiltered list. */
  private unfilteredSeq = 0;
  /** Closed while the credential changes (S1): nothing is listed, hinted or returned. */
  private gated = false;
  /** `consumeLaunchOtpHint` is in flight: the launch id lists before the unfiltered list. */
  private launchPending = false;
  private sub: { remove(): void } | null = null;
  private disposed = false;
  /** A list is being applied: delivery waits for the end (P1). */
  private reconciling = false;
  /** Events held back until an identity change has finished (S1). */
  private held: OtpEvent[] | null = null;

  constructor(private readonly deps: OtpManagerDeps) {
    this.presenter = {
      subscribe: (listener) => this.subscribePresenter(listener),
      answer: (requestId, action) => {
        const entry = this.entries.get(requestId);
        if (!entry) return Promise.reject(unknownRequest());
        return this.answer(entry, OtpResultPolicy.resultFor(action, entry.request), action);
      },
    };
  }

  /**
   * Subscribes to the hint event and lists once when the app is active. The hint listener exists
   * before `consumeLaunchOtpHint` runs: that call is native's signal that taps can go to it (S7).
   */
  start(): void {
    if (this.disposed || this.sub) return;
    const sub = this.deps.subscribeToHints((id) => {
      if (this.disposed || this.gated) return;
      if (this.deps.isAppActive()) void this.list(id);
      else this.waitingIds.add(id);
    });
    if (this.disposed) {
      sub.remove();
      return;
    }
    this.sub = sub;
    void this.startLists();
  }

  /** The notification tap that cold-started the app lists its own id first, then the usual list. */
  private async startLists(): Promise<void> {
    let launchId: string | null = null;
    this.launchPending = true;
    try {
      const consume = this.deps.native.consumeLaunchOtpHint;
      if (consume) launchId = (await consume.call(this.deps.native)) ?? null;
    } catch {
      launchId = null;
    }
    this.launchPending = false;
    if (this.disposed) return;
    if (typeof launchId === 'string' && launchId) {
      // Not active yet: the next app-active lists this id (scoped) instead.
      if (this.deps.isAppActive()) void this.list(launchId);
      else if (!this.gated) this.waitingIds.add(launchId);
    }
    this.listIfNone();
  }

  /** AppState became `active`: list (throttled unless a hint waits) and retry waiting answers. */
  onAppActive(): void {
    if (this.disposed) return;
    this.dispatch();
    if (this.gated) return;
    const due =
      this.lastListAt === null ||
      this.deps.now() - this.lastListAt >= OTP_FOREGROUND_LIST_INTERVAL_MS;
    for (const id of [...this.waitingIds]) {
      this.waitingIds.delete(id);
      void this.list(id);
    }
    if (due) void this.list();
    for (const job of [...this.jobs]) {
      if (job.running || job.timer === null) continue;
      this.deps.clearTimer(job.timer);
      job.timer = null;
      void this.attempt(job);
    }
  }

  /** Unfiltered list now, ignoring the throttle. */
  refresh(): void {
    if (!this.disposed && !this.gated) void this.list();
  }

  dispose(): void {
    if (this.disposed) return;
    this.disposed = true;
    this.sub?.remove();
    this.sub = null;
    this.identityChanged();
  }

  /** The identity changed (logout or another user): forget everything; in-flight work is dropped. */
  identityChanged(): void {
    // Everything is forgotten before any listener hears of it, so a listener cannot act for the
    // departing identity (S1).
    const held: OtpEvent[] = [];
    this.held = held;
    try {
      this.epoch++;
      this.templates = null;
      this.reset();
      this.lastListAt = null;
      this.listed = false;
      this.waitingIds.clear();
      this.observed.clear();
      this.unfilteredSeq = 0;
    } finally {
      this.held = null;
    }
    this.dropPresentation();
    for (const e of held) this.emit(e);
  }

  /** Closes the OTP gate and forgets everything: the credential is changing. */
  closeGate(): void {
    this.gated = true;
    this.identityChanged();
  }

  /** The credential transition succeeded. `true` when the gate was closed. */
  openGate(): boolean {
    const was = this.gated;
    this.gated = false;
    return was;
  }

  onOtpEvent(listener: (e: OtpEvent) => void): { remove(): void } {
    this.eventListeners.add(listener);
    return { remove: () => void this.eventListeners.delete(listener) };
  }

  /** Custom handler (D17): no template fetch, no presentation. `null` goes back to the modal. */
  setHandler(handler: OtpHandler | null): () => void {
    this.handler = handler;
    if (handler) {
      this.handlerGen++;
      this.dropPresentation();
      this.listIfNone();
    } else {
      for (const e of this.entries.values()) if (e.state === 'handed_off') e.state = 'pending';
    }
    this.dispatch();
    return () => {
      if (this.handler === handler && handler !== null) this.setHandler(null);
    };
  }

  /** `respondToOtp` (D23). Settles with the server's outcome. */
  respond(requestId: string, result: string): Promise<void> {
    const entry = this.entries.get(requestId);
    if (!entry) return Promise.reject(unknownRequest());
    return this.answer(entry, result, result === 'CANCELLED' ? 'cancel' : 'primary');
  }

  /** The server's pending requests, minus locally answered / expired ones, without delivering them. */
  async getPending(): Promise<OtpRequest[]> {
    const epoch = this.epoch;
    const stale = (): boolean => this.disposed || this.gated || epoch !== this.epoch;
    if (stale()) return [];
    const token = await this.deps.currentAccessToken();
    if (!token || stale()) return [];
    const rows = await this.deps.repository.listPendingOtpRequests(undefined, token);
    if (stale()) return [];
    return rows.filter((r) => {
      const known = this.entries.get(r.requestId);
      return !(known && !isOpen(known)) && r.expiresAt * 1000 > this.deps.now();
    });
  }

  async clearTemplateCache(): Promise<void> {
    this.templates = null;
    try {
      await clearScopedOtpTemplateCache(this.deps.native);
    } catch {
      // The in-memory store has already been discarded.
    }
  }

  private templateStore(): OtpTemplateStore {
    if (this.templates) return this.templates;
    const epoch = this.epoch;
    const isCurrent = (): boolean =>
      !this.disposed && !this.gated && this.epoch === epoch && this.templates === store;
    const store = new OtpTemplateStore({
      ...scopedOtpTemplateCache(this.deps.native, this.deps.templateCacheScope, isCurrent),
      isCurrent,
      allowHttpImages: this.deps.allowHttpImages === true,
      fetchTemplate: async (templateId) => {
        const token = await this.deps.currentAccessToken();
        if (!token || !isCurrent()) throw new Error('no current access token');
        return this.deps.repository.getOtpTemplate(templateId, token);
      },
    });
    this.templates = store;
    return store;
  }

  /** Explicit lab lookup. Normal delivery never reads or updates the template cache. */
  async fetchLabTemplate(templateId?: string): Promise<OtpTemplateResolution | null> {
    if (this.disposed || this.gated) return null;
    const store = this.templateStore();
    const resolution = await store.resolve(templateId, undefined).catch(() => null);
    if (!resolution || this.templates !== store) return null;
    const { outcome, template } = resolution;
    const result = {
      outcome,
      template,
      ...(resolution.error ? { error: 'template_fetch_failed' } : {}),
    };
    this.emit({
      type: 'template',
      requestId: 'lab',
      outcome,
      templateId: template.templateId,
      version: template.version,
      ...(result.error ? { error: result.error } : {}),
    });
    return this.templates === store ? result : null;
  }

  /** Dev/test aid: a local preview. Never listed away, never sent; `null` for a bad mode or code. */
  simulateOtp(o: {
    mode: OtpMode;
    code?: string;
    templateId?: string;
    templateVersion?: number;
    expiresInSeconds?: number;
  }): OtpRequest | null {
    if (o.mode !== 'code' && o.mode !== 'approve') return null;
    if (o.mode === 'code' && !(typeof o.code === 'string' && CODE_RE.test(o.code))) return null;
    const ttl = o.expiresInSeconds ?? 300;
    if (!Number.isFinite(ttl) || ttl <= 0) return null;
    const id = `sim-${++this.simSeq}-${this.deps.now().toString(36)}`;
    const request: OtpRequest = {
      requestId: id,
      messageId: id,
      mode: o.mode,
      ...(o.mode === 'code' ? { code: o.code } : {}),
      ...(o.templateId ? { templateId: o.templateId } : {}),
      ...(o.templateVersion ? { templateVersion: o.templateVersion } : {}),
      expiresAt: Math.floor(this.deps.now() / 1000 + ttl),
    };
    this.adopt(request, true);
    return { ...request };
  }

  // --- intake ---------------------------------------------------------------

  private listIfNone(): void {
    if (!this.listed && !this.launchPending && this.deps.isAppActive()) void this.list();
  }

  /** `ListPendingOtpRequests`; unfiltered replaces the open set, filtered adds or removes one id. */
  private async list(messageId?: string): Promise<void> {
    if (this.disposed || this.gated) return;
    const epoch = this.epoch;
    const seq = ++this.listSeq;
    if (!messageId) {
      this.lastListAt = this.deps.now();
      this.listed = true;
    }
    let rows: OtpRequest[];
    try {
      const token = await this.deps.currentAccessToken();
      if (epoch !== this.epoch || this.disposed || this.gated) return;
      if (!token) {
        if (!messageId) this.lastListAt = null;
        return;
      }
      rows = await this.deps.repository.listPendingOtpRequests(messageId, token);
    } catch {
      if (epoch === this.epoch) warn('[sinch] listing pending OTP requests failed');
      return;
    }
    if (epoch !== this.epoch || this.disposed || this.gated) return;
    // P1: nothing is delivered until the whole list is applied (dispatch runs once, at the end).
    this.reconciling = true;
    try {
      this.reconcile(rows, seq, messageId);
    } finally {
      this.reconciling = false;
    }
    this.dispatch();
  }

  private reconcile(rows: OtpRequest[], seq: number, messageId?: string): void {
    const now = this.deps.now();
    for (const [id, e] of this.entries) {
      if (!isOpen(e) && e.request.expiresAt * 1000 + TERMINAL_KEEP_MS < now) this.entries.delete(id);
    }
    const returned = new Set(rows.map((r) => r.requestId));
    for (const [id, e] of [...this.entries]) {
      if (e.simulated || !isOpen(e)) continue;
      if (!(messageId ? id === messageId && !returned.has(id) : !returned.has(id))) continue;
      // A newer list saw it present: this older answer must not remove it.
      const o = this.observation(id);
      if (o && o.seq > seq && o.present) continue;
      // Past its expiresAt it expired, whatever the server says (D23).
      if (e.request.expiresAt * 1000 <= now) this.expire(e);
      else this.remove(e);
    }
    for (const r of rows) {
      // A newer list saw it absent: this older answer must not bring it back.
      const o = this.observation(r.requestId);
      if (o && o.seq > seq && !o.present) continue;
      this.adopt(r, false);
    }
    for (const id of returned) this.observe(id, seq, true);
    if (messageId) {
      if (!returned.has(messageId)) this.observe(messageId, seq, false);
    } else if (seq > this.unfilteredSeq) {
      this.unfilteredSeq = seq;
      // Older observations are implied by the unfiltered list: forget them.
      for (const [id, o] of this.observed) if (o.seq < seq) this.observed.delete(id);
    }
  }

  /** The newest known observation of an id: its own, or the implied absence of an unfiltered list. */
  private observation(id: string): Observation | null {
    const o = this.observed.get(id);
    if (o && o.seq >= this.unfilteredSeq) return o;
    return this.unfilteredSeq > 0 ? { seq: this.unfilteredSeq, present: false } : null;
  }

  private observe(id: string, seq: number, present: boolean): void {
    const o = this.observation(id);
    if (o && o.seq > seq) return;
    this.observed.set(id, { seq, present });
  }

  private adopt(request: OtpRequest, simulated: boolean): void {
    if (this.entries.has(request.requestId)) return;
    if (request.expiresAt * 1000 <= this.deps.now()) return;
    const entry: Entry = {
      request,
      state: 'pending',
      timer: null,
      handedGen: 0,
      announced: false,
      simulated,
    };
    this.entries.set(request.requestId, entry);
    this.armExpiry(entry);
    if (simulated) this.dispatch();
  }

  /** Forgets an open entry the server no longer returns; its screen closes; one `closed` event. */
  private remove(entry: Entry): void {
    this.clearEntryTimer(entry);
    // Forgotten before the presenter hears of it, so its onClose cannot answer it (S1).
    this.entries.delete(entry.request.requestId);
    if (this.presentingId === entry.request.requestId) this.dropPresentation();
    if (!entry.simulated && isOpen(entry)) this.emit({ type: 'closed', requestId: entry.request.requestId });
  }

  // --- expiry ---------------------------------------------------------------

  private armExpiry(entry: Entry): void {
    const left = entry.request.expiresAt * 1000 - this.deps.now();
    entry.timer = this.deps.setTimer(
      () => {
        entry.timer = null;
        if (!isOpen(entry)) return;
        if (entry.request.expiresAt * 1000 <= this.deps.now()) this.expire(entry);
        else this.armExpiry(entry);
      },
      Math.min(Math.max(left, 0), MAX_TIMER_MS),
    );
  }

  /** Local only: one `expired` event, the screen closes, the notification goes, nothing is sent (D12). */
  private expire(entry: Entry): void {
    if (!isOpen(entry)) return;
    this.clearEntryTimer(entry);
    entry.state = 'expired';
    if (this.presentingId === entry.request.requestId) this.dropPresentation();
    this.emit({ type: 'expired', requestId: entry.request.requestId });
    this.dismiss(entry);
    this.dispatch();
  }

  private clearEntryTimer(entry: Entry): void {
    if (entry.timer !== null) {
      this.deps.clearTimer(entry.timer);
      entry.timer = null;
    }
  }

  // --- delivery -------------------------------------------------------------

  private dispatch(): void {
    if (this.disposed || this.gated || this.reconciling || !this.deps.isAppActive()) return;
    if (this.handler) this.dispatchToHandler(this.handler);
    else if (this.presenterListeners.size > 0) this.presentNext();
  }

  private announce(entry: Entry): void {
    if (entry.announced) return;
    entry.announced = true;
    const { code: _code, ...request } = entry.request;
    this.emit({ type: 'request', request });
  }

  private dispatchToHandler(handler: OtpHandler): void {
    for (const entry of [...this.entries.values()]) {
      if (this.disposed || this.gated || this.handler !== handler) return;
      if (this.entries.get(entry.request.requestId) !== entry) continue;
      if (!isOpen(entry) || entry.handedGen === this.handlerGen) continue;
      if (entry.request.expiresAt * 1000 <= this.deps.now()) {
        this.expire(entry);
        continue;
      }
      entry.handedGen = this.handlerGen;
      entry.state = 'handed_off';
      this.announce(entry);
      if (this.disposed || this.gated || this.handler !== handler) return;
      if (this.entries.get(entry.request.requestId) !== entry || !isOpen(entry)) continue;
      try {
        const out = handler({ ...entry.request });
        if (out && typeof (out as Promise<void>).catch === 'function') {
          (out as Promise<void>).catch(warnHandler);
        }
      } catch (e) {
        warnHandler(e);
      }
    }
  }

  private presentNext(): void {
    if (this.presentingId !== null) return;
    let target: Entry | undefined;
    for (const e of this.entries.values()) {
      if (e.state === 'pending') {
        target = e;
        break;
      }
    }
    if (!target) return;
    const entry = target;
    const { requestId, mode } = entry.request;
    this.presentingId = requestId;
    entry.state = 'presenting';
    const gen = this.presentGen;
    this.announce(entry);

    // Automatic template resolution and its diagnostic are paused for programmatic appearance.
    // const resolution = await this.templates.resolve(entry.request.templateId, entry.request.templateVersion);
    // this.emit({ type: 'template', requestId, outcome: resolution.outcome, ... });
    if (gen !== this.presentGen || this.presentingId !== requestId || entry.state !== 'presenting') {
      return;
    }
    if (entry.request.expiresAt * 1000 <= this.deps.now()) {
      this.expire(entry);
      return;
    }
    if (
      this.disposed || this.gated || this.handler ||
      !this.deps.isAppActive() || this.presenterListeners.size === 0
    ) {
      this.dropPresentation();
      return;
    }
    const appearance = this.deps.appearance ?? {};
    const template = appearanceTemplate(appearance, mode, this.deps.locale?.());
    entry.state = 'shown';
    this.presentation = {
      request: { ...entry.request },
      // Simulated requests work offline, with the configured text and colors.
      template: entry.simulated ? { ...template, imageUrl: undefined } : template,
      logoUrl: entry.simulated ? undefined : appearance.logoUrl,
    };
    this.notifyPresenter();
  }

  /** Takes the screen away; an unanswered request goes back to `pending`. */
  private dropPresentation(): void {
    if (this.presentingId === null) return;
    const entry = this.entries.get(this.presentingId);
    if (entry && (entry.state === 'presenting' || entry.state === 'shown')) entry.state = 'pending';
    this.presentGen++;
    this.presentingId = null;
    if (this.presentation) {
      this.presentation = null;
      this.notifyPresenter();
    }
  }

  private subscribePresenter(listener: (p: OtpPresentation | null) => void): () => void {
    this.presenterListeners.add(listener);
    listener(this.presentation);
    if (this.presenterListeners.size === 1) {
      this.listIfNone();
      this.dispatch();
    }
    return () => {
      if (!this.presenterListeners.delete(listener)) return;
      if (this.presenterListeners.size === 0) this.dropPresentation();
    };
  }

  private notifyPresenter(): void {
    for (const l of [...this.presenterListeners]) l(this.presentation);
  }

  // --- answer ---------------------------------------------------------------

  private answer(entry: Entry, result: string, action: OtpAction): Promise<void> {
    const { requestId, mode } = entry.request;
    const epoch = this.epoch;
    try {
      // The credential is changing (S1): nothing is answered for either identity.
      if (this.gated) throw unknownRequest();
      if (entry.state === 'answered') {
        throw otpError(OtpErrorCode.alreadyAnswered, 'OTP request is already answered');
      }
      if (!OtpResultPolicy.acceptsResult(entry.request, result)) {
        throw otpError(OtpErrorCode.invalidResult, 'OTP result is not accepted for this request');
      }
      OtpResultPolicy.validateResult(result);
      if (entry.state === 'expired' || entry.request.expiresAt * 1000 <= this.deps.now()) {
        this.expire(entry);
        throw otpError(OtpErrorCode.expired, 'OTP request is expired');
      }
    } catch (e) {
      return Promise.reject(e);
    }

    this.clearEntryTimer(entry);
    // Terminal before any presenter notification or host callback: the modal's
    // onClose may call respondToOtp synchronously.
    entry.state = 'answered';
    if (this.presentingId === requestId) this.dropPresentation();
    this.dispatch();

    if (entry.simulated) {
      this.emit({ type: 'result', requestId, mode, action, status: 'local_only' });
      return Promise.resolve();
    }
    if (this.disposed || this.epoch !== epoch) {
      return Promise.reject(otpError(OtpErrorCode.reportFailed, 'OTP answer identity_changed'));
    }
    return new Promise<void>((resolve, reject) => {
      const job: Job = { entry, result, action, failures: 0, timer: null, running: false, resolve, reject };
      this.jobs.add(job);
      void this.attempt(job);
    });
  }

  /** Settles the job once: event, promise, and (for a server outcome) the notification. */
  private finish(
    job: Job,
    status: OtpAnswerStatus,
    error: OtpErrorCode | null,
    label?: string,
    keepNotification = false,
  ): void {
    if (!this.jobs.delete(job)) return;
    if (job.timer !== null) this.deps.clearTimer(job.timer);
    job.timer = null;
    const { requestId, mode } = job.entry.request;
    this.emit({
      type: 'result',
      requestId,
      mode,
      action: job.action,
      status,
      ...(label ? { error: label } : {}),
    });
    if (!keepNotification) this.dismiss(job.entry);
    if (error === null) job.resolve();
    else job.reject(otpError(error, `OTP answer ${label ?? status}`));
  }

  private async attempt(job: Job): Promise<void> {
    if (!this.jobs.has(job)) return;
    const { requestId, expiresAt } = job.entry.request;
    if (this.deps.now() >= expiresAt * 1000) {
      this.finish(job, 'failed', OtpErrorCode.reportFailed, 'expired_before_sent');
      return;
    }
    job.running = true;
    try {
      const token = await this.deps.currentAccessToken();
      if (!this.jobs.has(job)) return;
      if (!token) throw new Error('no access token');
      // The clock may have passed expiresAt while the token was looked up.
      if (this.deps.now() >= expiresAt * 1000) {
        this.finish(job, 'failed', OtpErrorCode.reportFailed, 'expired_before_sent');
        return;
      }
      const outcome = await this.deps.repository.respondOtp(requestId, job.result, token);
      if (!this.jobs.has(job)) return;
      switch (outcome) {
        case 'accepted':
          this.finish(job, 'accepted', null);
          break;
        case 'already_answered':
          this.finish(job, 'already_answered', OtpErrorCode.alreadyAnswered);
          break;
        case 'expired':
          this.finish(job, 'expired', OtpErrorCode.expired);
          break;
        default:
          this.finish(job, 'failed', OtpErrorCode.reportFailed, 'unspecified');
      }
    } catch (e) {
      if (!this.jobs.has(job)) return;
      this.failed(job, e);
    } finally {
      job.running = false;
    }
  }

  private failed(job: Job, e: unknown): void {
    if (!(e instanceof ConnectError) || TRANSIENT_CODES.has(e.code)) {
      job.failures++;
      const backoff = Math.min(OTP_RETRY_BASE_MS * 2 ** (job.failures - 1), OTP_RETRY_MAX_MS);
      const left = Math.max(job.entry.request.expiresAt * 1000 - this.deps.now(), 0);
      job.timer = this.deps.setTimer(() => {
        job.timer = null;
        void this.attempt(job);
      }, Math.min(backoff, left));
      return;
    }
    const label = (Code[e.code] ?? String(e.code)).toLowerCase();
    if (e.code === Code.InvalidArgument) {
      warn('[sinch] the server rejected the OTP answer');
      this.finish(job, 'rejected', OtpErrorCode.invalidResult, label);
    } else if (e.code === Code.NotFound) {
      warn('[sinch] the server does not know the OTP request');
      this.finish(job, 'rejected', OtpErrorCode.unknownRequest, label);
    } else {
      this.finish(job, 'failed', OtpErrorCode.reportFailed, label);
    }
  }

  // --- helpers --------------------------------------------------------------

  /** Removes the delivered notification; fire and forget. */
  private dismiss(entry: Entry): void {
    if (entry.simulated) return;
    try {
      void this.deps.native.dismissOtpNotification(entry.request.requestId).catch(() => {});
    } catch {
      // a missing native method must not break the flow
    }
  }

  /** Retires the answer jobs and the entries; the caller then drops the presentation (S1). */
  private reset(): void {
    for (const job of [...this.jobs]) {
      this.finish(job, 'failed', OtpErrorCode.reportFailed, 'identity_changed', true);
    }
    for (const e of this.entries.values()) {
      this.clearEntryTimer(e);
      if (!e.simulated && isOpen(e)) this.emit({ type: 'closed', requestId: e.request.requestId });
    }
    this.entries.clear();
  }

  private emit(event: OtpEvent): void {
    if (this.held) {
      this.held.push(event);
      return;
    }
    for (const l of [...this.eventListeners]) {
      try {
        l(event);
      } catch {
        // a diagnostics listener must not break the flow
      }
    }
  }
}

function unknownRequest(): Error {
  return otpError(OtpErrorCode.unknownRequest, 'OTP request is unknown');
}

function warnHandler(_e?: unknown): void {
  warn('[sinch] OTP handler threw');
}
