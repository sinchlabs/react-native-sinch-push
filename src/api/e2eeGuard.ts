// The last line of defence of S8: native strips `sinch.push.enc`, `sinch.push.fetch` and
// `sinch.push.kid` from every map it emits, so none of them should ever reach JS. If one does
// anyway (a native path that missed the strip), it is dropped here and a warning names the key,
// never its value: `enc` is public ciphertext, but the fetch token is a bearer secret.

export const SEALED_PUSH_KEYS = [
  'sinch.push.enc',
  'sinch.push.fetch',
  'sinch.push.kid',
] as const;

let warned = false;

/** Test hook: the guard warns once per process. */
export function resetE2eeGuardWarning(): void {
  warned = false;
}

/**
 * `map` without the sealed-push keys. The very same object when it had none (the common case:
 * no allocation), a copy otherwise. A non-object comes back unchanged.
 */
export function stripSealedKeys<T>(map: T): T {
  if (map == null || typeof map !== 'object') return map;
  const record = map as unknown as Record<string, unknown>;
  const present = SEALED_PUSH_KEYS.filter((key) => key in record);
  if (present.length === 0) return map;
  const copy: Record<string, unknown> = { ...record };
  for (const key of present) delete copy[key];
  if (!warned) {
    warned = true;
    // eslint-disable-next-line no-console
    console.warn(
      `[sinch] a native push event carried ${present.join(', ')}; dropped (native should have stripped it)`,
    );
  }
  return copy as unknown as T;
}
