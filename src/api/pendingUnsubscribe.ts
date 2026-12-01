import { Code, ConnectError } from '@connectrpc/connect';
import * as Keychain from 'react-native-keychain';
import type { PushRepository } from './pushRepository';

/** A logout whose `Unsubscribe` did not reach the push API, with what a retry needs. */
export type PendingUnsubscribe = {
  /** The device token the server holds for that user. */
  token: string;
  /** The logged-out user's JWT: the server deletes the row of the user it names. */
  accessToken: string;
  configID: string;
  /** The logged-out user (`userId`). */
  owner: string;
  /** When the logout failed, ms since the epoch. */
  at: number;
};

export type FlushResult = {
  /** Entries still pending after this run. */
  left: number;
  /** The last error that kept an entry, if any. */
  error?: unknown;
};

const SERVICE = 'com.sinch.push.pending-unsubscribe';
/** Oldest first; one more logout drops the oldest. */
const MAX_ENTRIES = 4;
/** Past this the JWT has expired for sure, so a retry can only fail. */
const MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000;

/** A retry that can never succeed: the server refused the request itself. */
function isPermanent(e: unknown): boolean {
  if (!(e instanceof ConnectError)) return false;
  switch (e.code) {
    case Code.Unauthenticated:
    case Code.PermissionDenied:
    case Code.InvalidArgument:
    case Code.NotFound:
      return true;
    default:
      return false;
  }
}

/**
 * Logouts that are done on the device but not on the server. Without the retry the server
 * keeps the subscriber, and the logged-out user's pushes still reach this device.
 *
 * Kept in the Keychain (the entry holds a JWT), per SDK account. Not thread-safe: every
 * caller runs inside the SDK's serialized identity queue.
 */
export class PendingUnsubscribes {
  private readonly service: string;

  constructor(
    account: string,
    private readonly repo: PushRepository,
    private readonly now: () => number = Date.now,
  ) {
    this.service = `${SERVICE}.${account}`;
  }

  async add(entry: PendingUnsubscribe): Promise<void> {
    const list = (await this.read()).filter(
      (e) => !(e.token === entry.token && e.owner === entry.owner),
    );
    list.push(entry);
    await this.write(list.slice(-MAX_ENTRIES));
  }

  /**
   * `owner` signs in again: its new `Subscribe` decides the server state, and a late
   * `Unsubscribe` with the old JWT would delete the fresh subscription.
   */
  async dropOwner(owner: string): Promise<void> {
    const list = await this.read();
    const kept = list.filter((e) => e.owner !== owner);
    if (kept.length !== list.length) await this.write(kept);
  }

  /** Retry inactive owners, optionally only the one named by an explicit logout. */
  async flush(
    readActiveOwner: () => Promise<string | null | undefined>,
    onlyOwner?: string,
  ): Promise<FlushResult> {
    const list = await this.read();
    if (list.length === 0) return { left: 0 };
    const activeOwner = await readActiveOwner();
    // An unknown owner can be any entry, so it is unsafe to send any retry.
    if (activeOwner === undefined) return { left: 0 };
    const kept: PendingUnsubscribe[] = [];
    let left = 0;
    let error: unknown;
    for (const entry of list) {
      if (entry.owner === activeOwner || (onlyOwner !== undefined && entry.owner !== onlyOwner)) {
        kept.push(entry);
        continue;
      }
      if (this.now() - entry.at > MAX_AGE_MS) continue;
      try {
        await this.repo.unsubscribe(entry.token, entry.accessToken, entry.configID);
      } catch (e) {
        if (isPermanent(e)) continue;
        kept.push(entry);
        left++;
        error = e;
      }
    }
    if (kept.length !== list.length) await this.write(kept);
    return error === undefined ? { left } : { left, error };
  }

  private async read(): Promise<PendingUnsubscribe[]> {
    const creds = await Keychain.getGenericPassword({ service: this.service });
    const parsed: unknown = creds && creds.password ? JSON.parse(creds.password) : [];
    return Array.isArray(parsed) ? (parsed as PendingUnsubscribe[]) : [];
  }

  private async write(list: PendingUnsubscribe[]): Promise<void> {
    const saved = list.length === 0
      ? await Keychain.resetGenericPassword({ service: this.service })
      : await Keychain.setGenericPassword('pending', JSON.stringify(list), {
          service: this.service,
          accessible: Keychain.ACCESSIBLE.AFTER_FIRST_UNLOCK_THIS_DEVICE_ONLY,
        });
    if (!saved) throw new Error('Keychain could not save the pending unsubscribes');
  }
}
