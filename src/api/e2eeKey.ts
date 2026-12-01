// What the native E2EE key bridge hands JS, and how JS turns it into the `encryption_key`
// of a `Subscribe` (CONTRACT E15, part 4 section 2.2/2.3).
//
// JS only ever sees the PUBLIC key. `getE2eeKey` answers one of:
//   * `{ publicKey: <base64>, keyId, createdAtSeconds }` - register this key (`pending` until the
//     Subscribe that carries it succeeds, then `confirmE2eeKey(keyId)`);
//   * `{ withdraw: true }` - this install lost the capability to decrypt in the background after it
//     had registered a key: send `encryption_key` present with an EMPTY `public_key`, then
//     `confirmE2eeWithdraw()` (only after that Subscribe resolved);
//   * `null` - this install registers no key (the field is left out of the Subscribe).
// Anything else (a shape native never produces) is treated as `null` and logged.

import type { SubscribeEncryptionKey } from './deviceInfo';

export type E2eeKeyOffer =
  | { kind: 'key'; keyId: string; key: SubscribeEncryptionKey }
  | { kind: 'withdraw' }
  | { kind: 'none' };

const X25519_PUBLIC_KEY_BYTES = 32;
/** `base64url(SHA-256(public_key)[0:8])`, no padding. */
const KEY_ID_RE = /^[A-Za-z0-9_-]{11}$/;
const BASE64_RE = /^[A-Za-z0-9+/]*={0,2}$/;

const SEXTETS = (() => {
  const table = new Int16Array(128).fill(-1);
  const alphabet = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/';
  for (let i = 0; i < alphabet.length; i++) table[alphabet.charCodeAt(i)] = i;
  return table;
})();

/**
 * Strict standard-alphabet base64 (padding required, length a multiple of 4) to bytes, without
 * `atob`/`Buffer`: Hermes has neither. `null` for anything else.
 */
export function base64ToBytes(text: string): Uint8Array | null {
  if (text.length === 0 || text.length % 4 !== 0 || !BASE64_RE.test(text)) return null;
  const padding = text.endsWith('==') ? 2 : text.endsWith('=') ? 1 : 0;
  const out = new Uint8Array((text.length / 4) * 3 - padding);
  let o = 0;
  for (let i = 0; i < text.length; i += 4) {
    const c0 = SEXTETS[text.charCodeAt(i)]!;
    const c1 = SEXTETS[text.charCodeAt(i + 1)]!;
    const c2 = text.charCodeAt(i + 2) === 61 ? 0 : SEXTETS[text.charCodeAt(i + 2)]!;
    const c3 = text.charCodeAt(i + 3) === 61 ? 0 : SEXTETS[text.charCodeAt(i + 3)]!;
    const triple = (c0 << 18) | (c1 << 12) | (c2 << 6) | c3;
    out[o++] = (triple >> 16) & 0xff;
    if (o < out.length) out[o++] = (triple >> 8) & 0xff;
    if (o < out.length) out[o++] = triple & 0xff;
  }
  return out;
}

/** Reads the answer of `getE2eeKey`; an unusable value is `none` (the Subscribe goes without a key). */
export function parseE2eeKeyOffer(value: unknown): E2eeKeyOffer {
  if (value == null) return { kind: 'none' };
  if (typeof value !== 'object') return unusable();
  const v = value as Record<string, unknown>;
  if (v.withdraw === true) return { kind: 'withdraw' };
  const { publicKey, keyId, createdAtSeconds } = v;
  if (typeof publicKey !== 'string' || typeof keyId !== 'string' || !KEY_ID_RE.test(keyId)) {
    return unusable();
  }
  if (typeof createdAtSeconds !== 'number' || !Number.isFinite(createdAtSeconds)) return unusable();
  const bytes = base64ToBytes(publicKey);
  if (bytes === null || bytes.length !== X25519_PUBLIC_KEY_BYTES) return unusable();
  return {
    kind: 'key',
    keyId,
    key: {
      publicKey: bytes,
      keyId,
      createdAtUnixSeconds: BigInt(Math.max(0, Math.trunc(createdAtSeconds))),
    },
  };
}

/** The `encryption_key` of a withdraw: present, with an empty `public_key` (CONTRACT E15). */
export function withdrawEncryptionKey(): SubscribeEncryptionKey {
  return { publicKey: new Uint8Array(0), keyId: '', createdAtUnixSeconds: BigInt(0) };
}

function unusable(): E2eeKeyOffer {
  // eslint-disable-next-line no-console
  console.warn('[sinch] getE2eeKey returned an unusable value; subscribing without a key');
  return { kind: 'none' };
}
