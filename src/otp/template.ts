// Template validation and the persisted, version-keyed template cache
// (CONTRACT D5, D7, D20; part 1 §3.1 for the lengths).

import { DEFAULT_OTP_TEMPLATE } from './defaultTemplate';
import type { OtpButtonStyle, OtpButtonTemplate, OtpTemplate, OtpTemplateOutcome } from './types';

const COLOR_RE = /^#[0-9A-Fa-f]{6}([0-9A-Fa-f]{2})?$/;
const TEMPLATE_ID_RE = /^[A-Za-z0-9_.~-]{1,64}$/;
const STYLES: ReadonlyArray<OtpButtonStyle> = ['filled', 'outlined', 'text'];
const MAX_UINT32 = 4294967295;

function color(value: unknown, fallback: string): string {
  return typeof value === 'string' && COLOR_RE.test(value) ? value : fallback;
}

function text(value: unknown, min: number, max: number, fallback: string): string {
  return typeof value === 'string' && value.length >= min && value.length <= max
    ? value
    : fallback;
}

function isRecord(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}

function button(raw: unknown, fallback: OtpButtonTemplate): OtpButtonTemplate {
  const r = isRecord(raw) ? raw : {};
  return {
    color: color(r.color, fallback.color),
    text: text(r.text, 1, 40, fallback.text),
    // Absent = the default's style; present but unknown = `filled` (D5).
    style:
      r.style === undefined
        ? fallback.style
        : STYLES.includes(r.style as OtpButtonStyle)
          ? (r.style as OtpButtonStyle)
          : 'filled',
  };
}

export interface NormalizeOptions {
  /** `http://` image URLs are accepted only when true (dev against a local stack, S11). */
  allowHttpImages?: boolean;
}

/** Per-field fallback to the built-in default; never throws. */
export function normalizeTemplate(raw: unknown, opts: NormalizeOptions = {}): OtpTemplate {
  const d = DEFAULT_OTP_TEMPLATE;
  const r = isRecord(raw) ? raw : {};
  const version =
    typeof r.version === 'number' &&
    Number.isInteger(r.version) &&
    r.version >= 1 &&
    r.version <= MAX_UINT32
      ? r.version
      : d.version;
  const imageUrl =
    typeof r.imageUrl === 'string' &&
    r.imageUrl.length <= 2048 &&
    (r.imageUrl === '' ||
      (opts.allowHttpImages ? /^https?:\/\/\S+$/i : /^https:\/\/\S+$/i).test(r.imageUrl))
      ? r.imageUrl
      : '';
  return {
    templateId:
      typeof r.templateId === 'string' && TEMPLATE_ID_RE.test(r.templateId)
        ? r.templateId
        : d.templateId,
    version,
    backgroundColor: color(r.backgroundColor, d.backgroundColor),
    title: text(r.title, 1, 120, d.title ?? ''),
    subtitle: text(r.subtitle, 0, 300, d.subtitle ?? ''),
    imageUrl,
    primaryButton: button(r.primaryButton, d.primaryButton),
    cancelButton: button(r.cancelButton, d.cancelButton),
  };
}

interface NativeOtpTemplateCache {
  getOtpTemplateCache(): Promise<string | null>;
  setOtpTemplateCache(json: string | null): Promise<void>;
}

// Native stores one opaque blob. Serialize reads as well as writes so a new
// manager cannot observe a retired write before it has been rolled back.
let cacheQueue: Promise<unknown> = Promise.resolve();
const unreadableScopes = new Set<string>();

function withNativeCache<T>(operation: () => Promise<T>): Promise<T> {
  const pending = cacheQueue.then(operation);
  cacheQueue = pending.catch(() => {});
  return pending;
}

function cacheScopes(blob: string | null): Map<string, string> {
  try {
    const parsed: unknown = JSON.parse(blob ?? 'null');
    if (isRecord(parsed) && parsed.v === 2 && isRecord(parsed.scopes)) {
      return new Map(
        Object.entries(parsed.scopes).filter((entry): entry is [string, string] =>
          typeof entry[1] === 'string',
        ),
      );
    }
  } catch {
    // A corrupt or unscoped cache has no safe owner.
  }
  return new Map();
}

export function scopedOtpTemplateCache(
  native: NativeOtpTemplateCache,
  scope: string,
  isCurrent: () => boolean,
): Pick<OtpTemplateStoreDeps, 'readCache' | 'writeCache'> {
  return {
    readCache: () => withNativeCache(async () => {
      if (!isCurrent() || unreadableScopes.has(scope)) return null;
      const scopes = cacheScopes(await native.getOtpTemplateCache());
      return isCurrent() ? scopes.get(scope) ?? null : null;
    }),
    writeCache: (json) => withNativeCache(async () => {
      if (!isCurrent()) return;
      const previous = await native.getOtpTemplateCache();
      if (!isCurrent()) return;
      const scopes = cacheScopes(previous);
      if (json === null) scopes.delete(scope);
      else scopes.set(scope, json);
      try {
        await native.setOtpTemplateCache(JSON.stringify({ v: 2, scopes: Object.fromEntries(scopes) }));
        if (isCurrent()) unreadableScopes.delete(scope);
      } finally {
        if (!isCurrent()) {
          try {
            await native.setOtpTemplateCache(previous);
          } catch {
            // Ignore this scope until a current lookup can replace its value.
            unreadableScopes.add(scope);
          }
        }
      }
    }),
  };
}

export function clearScopedOtpTemplateCache(native: NativeOtpTemplateCache): Promise<void> {
  return withNativeCache(async () => {
    await native.setOtpTemplateCache(null);
    unreadableScopes.clear();
  });
}

export interface OtpTemplateStoreDeps {
  readCache(): Promise<string | null>;
  writeCache(json: string | null): Promise<void>;
  /** `GetOtpTemplate` (3 s timeout inside); `undefined` = the project default. */
  fetchTemplate(templateId: string | undefined): Promise<unknown>;
  /** A retired lab lookup can neither mutate entries nor write to native. */
  isCurrent?(): boolean;
  /** See `NormalizeOptions.allowHttpImages`; default false. */
  allowHttpImages?: boolean;
}

export interface OtpTemplateResolution {
  template: OtpTemplate;
  outcome: OtpTemplateOutcome;
  /** Message of the fetch failure behind `stale` / `default_used`. */
  error?: string;
}

/** Cache key for "the project's default template" (`@` is outside the id charset). */
export const DEFAULT_ALIAS = '@default';

export class OtpTemplateStore {
  private entries: Map<string, OtpTemplate> | null = null;
  private loading: Promise<Map<string, OtpTemplate>> | null = null;
  private inflight = new Map<string, Promise<OtpTemplate>>();

  constructor(private readonly deps: OtpTemplateStoreDeps) {}

  async resolve(
    templateId: string | undefined,
    templateVersion: number | undefined,
  ): Promise<OtpTemplateResolution> {
    const entries = await this.load();
    this.assertCurrent();
    const key = templateId ?? DEFAULT_ALIAS;
    const cached = entries.get(key);
    if (cached && (templateVersion === undefined || cached.version >= templateVersion)) {
      return { template: cached, outcome: 'cached' };
    }
    try {
      const template = await this.fetchShared(key, templateId);
      this.assertCurrent();
      return { template, outcome: 'fetched' };
    } catch (e) {
      this.assertCurrent();
      const error = e instanceof Error ? e.message : String(e);
      const stale = (await this.load()).get(key);
      return stale
        ? { template: stale, outcome: 'stale', error }
        : { template: DEFAULT_OTP_TEMPLATE, outcome: 'default_used', error };
    }
  }

  /** Drops every entry, in memory and natively. */
  async clear(): Promise<void> {
    this.entries = new Map();
    this.loading = null;
    this.inflight.clear();
    try {
      await this.deps.writeCache(null);
    } catch {
      // nothing more to do: the in-memory cache is empty
    }
  }

  private fetchShared(key: string, templateId: string | undefined): Promise<OtpTemplate> {
    const running = this.inflight.get(key);
    if (running) return running;
    const p = (async () => {
      const raw = await this.deps.fetchTemplate(templateId);
      const normalized = normalizeTemplate(raw, { allowHttpImages: this.deps.allowHttpImages });
      const entries = await this.load();
      this.assertCurrent();
      // Under the requested id: that is the key the next push will look up.
      const template = templateId ? { ...normalized, templateId } : normalized;
      entries.set(template.templateId, template);
      if (templateId === undefined) entries.set(DEFAULT_ALIAS, template);
      await this.persist(entries);
      return template;
    })();
    this.inflight.set(key, p);
    const done = () => {
      if (this.inflight.get(key) === p) this.inflight.delete(key);
    };
    p.then(done, done);
    return p;
  }

  private load(): Promise<Map<string, OtpTemplate>> {
    if (this.entries) return Promise.resolve(this.entries);
    if (!this.loading) {
      this.loading = (async () => {
        const map = new Map<string, OtpTemplate>();
        try {
          const blob = await this.deps.readCache();
          if (blob) {
            const parsed: unknown = JSON.parse(blob);
            if (isRecord(parsed) && parsed.v === 1 && isRecord(parsed.entries)) {
              for (const [key, value] of Object.entries(parsed.entries)) {
                if (isRecord(value)) {
                  map.set(
                    key,
                    normalizeTemplate(value, { allowHttpImages: this.deps.allowHttpImages }),
                  );
                }
              }
            }
          }
        } catch {
          map.clear(); // corrupt blob or unreadable store = empty cache
        }
        // A clear() that ran while loading wins.
        if (!this.entries) this.entries = map;
        return this.entries;
      })();
    }
    return this.loading;
  }

  private assertCurrent(): void {
    if (this.deps.isCurrent?.() === false) throw new Error('OTP template lookup retired');
  }

  private async persist(entries: Map<string, OtpTemplate>): Promise<void> {
    const blob = JSON.stringify({ v: 1, entries: Object.fromEntries(entries) });
    try {
      await this.deps.writeCache(blob);
    } catch {
      // the entry still serves this session
    }
  }
}
