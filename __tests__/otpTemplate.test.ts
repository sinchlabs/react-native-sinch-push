import { DEFAULT_OTP_TEMPLATE } from '../src/otp/defaultTemplate';
import { normalizeTemplate, OtpTemplateStore } from '../src/otp/template';
import { templateGolden } from './otpGoldenFiles';

const golden = templateGolden();

function makeStore(opts: { blob?: string | null; fetch?: jest.Mock; allowHttpImages?: boolean } = {}) {
  const disk = { blob: opts.blob ?? (null as string | null) };
  const fetchTemplate =
    opts.fetch ?? jest.fn(async (id?: string) => ({ ...golden, templateId: id ?? 'proj', version: 2 }));
  const deps = {
    readCache: jest.fn(async () => disk.blob),
    writeCache: jest.fn(async (json: string | null) => {
      disk.blob = json;
    }),
    fetchTemplate,
    allowHttpImages: opts.allowHttpImages,
  };
  return { store: new OtpTemplateStore(deps), deps, disk, fetchTemplate };
}

describe('normalizeTemplate', () => {
  it('round-trips the golden unchanged', () => {
    expect(normalizeTemplate(golden)).toEqual(golden);
    expect(normalizeTemplate(golden)).toEqual(DEFAULT_OTP_TEMPLATE);
  });

  it('never throws on junk and returns the default', () => {
    for (const junk of [null, undefined, 5, 'x', [], {}]) {
      expect(normalizeTemplate(junk)).toEqual(DEFAULT_OTP_TEMPLATE);
    }
  });

  it('falls back per field on invalid colours', () => {
    const t = normalizeTemplate({
      ...golden,
      backgroundColor: 'red',
      primaryButton: { ...golden.primaryButton, color: '#12345' },
      cancelButton: { ...golden.cancelButton, color: '#11223344' },
      title: 'Custom',
    });
    expect(t.backgroundColor).toBe('#FFFFFF');
    expect(t.primaryButton.color).toBe('#0B5FFF');
    expect(t.cancelButton.color).toBe('#11223344');
    expect(t.title).toBe('Custom');
  });

  it('an unknown style becomes filled; an absent one takes the default style', () => {
    const t = normalizeTemplate({
      ...golden,
      primaryButton: { ...golden.primaryButton, style: 'glass' },
      cancelButton: { color: '#000000', text: 'No', style: 7 },
    });
    expect(t.primaryButton.style).toBe('filled');
    expect(t.cancelButton.style).toBe('filled');
    expect(normalizeTemplate({ ...golden, cancelButton: { color: '#000000', text: 'No' } }).cancelButton.style).toBe('outlined');
    expect(normalizeTemplate({ ...golden, cancelButton: { ...golden.cancelButton, style: 'text' } }).cancelButton.style).toBe('text');
  });

  it('enforces lengths and image url', () => {
    const t = normalizeTemplate({
      ...golden,
      title: '',
      subtitle: 'x'.repeat(301),
      imageUrl: 'ftp://x/y.png',
      primaryButton: { ...golden.primaryButton, text: 'x'.repeat(41) },
    });
    expect(t.title).toBe('Verification');
    expect(t.subtitle).toBe('Confirm it is you');
    expect(t.imageUrl).toBe('');
    expect(t.primaryButton.text).toBe('Confirm');
    expect(normalizeTemplate({ ...golden, subtitle: '' }).subtitle).toBe('');
    expect(normalizeTemplate({ ...golden, imageUrl: 'https://x.test/a.png' }).imageUrl).toBe('https://x.test/a.png');
    expect(normalizeTemplate({ ...golden, imageUrl: 'http://127.0.0.1/a.png' }).imageUrl).toBe('');
    expect(normalizeTemplate({ ...golden, imageUrl: 'http://127.0.0.1/a.png' }, { allowHttpImages: true }).imageUrl).toBe('http://127.0.0.1/a.png');
  });

  it('keeps a valid version and defaults an invalid one', () => {
    expect(normalizeTemplate({ ...golden, version: 7 }).version).toBe(7);
    expect(normalizeTemplate({ ...golden, version: 0 }).version).toBe(1);
    expect(normalizeTemplate({ ...golden, version: 1.5 }).version).toBe(1);
  });
});

describe('OtpTemplateStore (D7)', () => {
  it('fetches on a miss, then serves the entry with no call (same version)', async () => {
    const { store, fetchTemplate } = makeStore();
    const a = await store.resolve('t1', 2);
    expect(a.outcome).toBe('fetched');
    expect(fetchTemplate).toHaveBeenCalledWith('t1');
    const b = await store.resolve('t1', 2);
    expect(b.outcome).toBe('cached');
    expect(fetchTemplate).toHaveBeenCalledTimes(1);
  });

  it('an older request version is served from cache with no call', async () => {
    const { store, fetchTemplate } = makeStore();
    await store.resolve('t1', 2);
    expect((await store.resolve('t1', 1)).outcome).toBe('cached');
    expect(fetchTemplate).toHaveBeenCalledTimes(1);
  });

  it('a newer request version refetches and replaces the entry', async () => {
    const fetch = jest
      .fn()
      .mockResolvedValueOnce({ ...golden, templateId: 't1', version: 2 })
      .mockResolvedValueOnce({ ...golden, templateId: 't1', version: 3, title: 'New' });
    const { store } = makeStore({ fetch });
    await store.resolve('t1', 2);
    const r = await store.resolve('t1', 3);
    expect(r.outcome).toBe('fetched');
    expect(r.template.title).toBe('New');
    expect(fetch).toHaveBeenCalledTimes(2);
    expect((await store.resolve('t1', 3)).outcome).toBe('cached');
  });

  it('no request version + cached entry = no call', async () => {
    const { store, fetchTemplate } = makeStore();
    await store.resolve('t1', 2);
    expect((await store.resolve('t1', undefined)).outcome).toBe('cached');
    expect(fetchTemplate).toHaveBeenCalledTimes(1);
  });

  it('no request version and a miss fetches', async () => {
    const { store, fetchTemplate } = makeStore();
    expect((await store.resolve('t9', undefined)).outcome).toBe('fetched');
    expect(fetchTemplate).toHaveBeenCalledTimes(1);
  });

  it('a failed refetch serves the stale entry of that id', async () => {
    const fetch = jest
      .fn()
      .mockResolvedValueOnce({ ...golden, templateId: 't1', version: 2 })
      .mockRejectedValueOnce(new Error('offline'));
    const { store } = makeStore({ fetch });
    await store.resolve('t1', 2);
    const r = await store.resolve('t1', 5);
    expect(r.outcome).toBe('stale');
    expect(r.template.version).toBe(2);
    expect(r.error).toBe('offline');
  });

  it('a failed fetch with no entry uses the built-in default', async () => {
    const { store } = makeStore({ fetch: jest.fn().mockRejectedValue(new Error('offline')) });
    const r = await store.resolve('t1', 1);
    expect(r.outcome).toBe('default_used');
    expect(r.template).toEqual(DEFAULT_OTP_TEMPLATE);
  });

  it('a request without an id fetches with no id and caches under the returned id and the default alias', async () => {
    const { store, fetchTemplate } = makeStore({
      fetch: jest.fn(async () => ({ ...golden, templateId: 'proj-default', version: 4 })),
    });
    const first = await store.resolve(undefined, undefined);
    expect(first.outcome).toBe('fetched');
    expect(fetchTemplate).toHaveBeenCalledWith(undefined);
    expect((await store.resolve(undefined, undefined)).outcome).toBe('cached');
    expect((await store.resolve('proj-default', 4)).outcome).toBe('cached');
    expect(fetchTemplate).toHaveBeenCalledTimes(1);
  });

  it('persists as {v:1,entries} and a new store reads it with no fetch', async () => {
    const a = makeStore();
    await a.store.resolve('t1', 2);
    const blob = JSON.parse(a.disk.blob as string);
    expect(blob.v).toBe(1);
    expect(blob.entries.t1.version).toBe(2);

    const b = makeStore({ blob: a.disk.blob });
    expect((await b.store.resolve('t1', 2)).outcome).toBe('cached');
    expect(b.fetchTemplate).not.toHaveBeenCalled();
  });

  it('loads the blob lazily, once', async () => {
    const { store, deps } = makeStore();
    expect(deps.readCache).not.toHaveBeenCalled();
    await store.resolve('a', 2);
    await store.resolve('b', 2);
    await store.resolve('a', 2);
    expect(deps.readCache).toHaveBeenCalledTimes(1);
  });

  it('concurrent requests for one id share one fetch', async () => {
    let release!: () => void;
    const gate = new Promise<void>((r) => (release = r));
    const fetch = jest.fn(async () => {
      await gate;
      return { ...golden, templateId: 't1', version: 2 };
    });
    const { store } = makeStore({ fetch });
    const p = [store.resolve('t1', 2), store.resolve('t1', 2), store.resolve('t1', 2)];
    await new Promise((r) => setImmediate(r));
    release();
    const out = await Promise.all(p);
    expect(fetch).toHaveBeenCalledTimes(1);
    expect(out.every((r) => r.outcome === 'fetched')).toBe(true);
  });

  it.each([['not json'], ['{"v":2,"entries":{}}'], ['{"v":1}'], ['[]'], ['null']])(
    'a corrupt blob (%s) is an empty cache',
    async (blob) => {
      const { store, fetchTemplate } = makeStore({ blob });
      expect((await store.resolve('t1', 2)).outcome).toBe('fetched');
      expect(fetchTemplate).toHaveBeenCalledTimes(1);
    },
  );

  it('an unreadable native store is an empty cache', async () => {
    const { store, deps } = makeStore();
    deps.readCache.mockRejectedValue(new Error('io'));
    expect((await store.resolve('t1', 2)).outcome).toBe('fetched');
  });

  it('clear() empties memory and native', async () => {
    const { store, deps, fetchTemplate } = makeStore();
    await store.resolve('t1', 2);
    await store.clear();
    expect(deps.writeCache).toHaveBeenLastCalledWith(null);
    expect((await store.resolve('t1', 2)).outcome).toBe('fetched');
    expect(fetchTemplate).toHaveBeenCalledTimes(2);
  });

  it('a failed persist still serves the entry', async () => {
    const { store, deps } = makeStore();
    deps.writeCache.mockRejectedValue(new Error('io'));
    expect((await store.resolve('t1', 2)).outcome).toBe('fetched');
    expect((await store.resolve('t1', 2)).outcome).toBe('cached');
  });
});

describe('http images (S11)', () => {
  const http = { ...golden, templateId: 't1', version: 2, imageUrl: 'http://127.0.0.1/a.png' };

  it('a fetched template with an http image loses it by default, keeps it with allowHttpImages', async () => {
    const a = makeStore({ fetch: jest.fn(async () => http) });
    expect((await a.store.resolve('t1', 2)).template.imageUrl).toBe('');
    const b = makeStore({ fetch: jest.fn(async () => http), allowHttpImages: true });
    expect((await b.store.resolve('t1', 2)).template.imageUrl).toBe('http://127.0.0.1/a.png');
  });

  it('a cached template with an http image is normalized the same way', async () => {
    const blob = JSON.stringify({ v: 1, entries: { t1: http } });
    expect((await makeStore({ blob }).store.resolve('t1', 2)).template.imageUrl).toBe('');
    expect(
      (await makeStore({ blob, allowHttpImages: true }).store.resolve('t1', 2)).template.imageUrl,
    ).toBe('http://127.0.0.1/a.png');
  });
});
