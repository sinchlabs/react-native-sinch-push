import * as Keychain from 'react-native-keychain';
import type { AuthModel, Region } from './authRepository';

export type StoredAuthorization = AuthModel & { credentialScope?: string };

export interface TokenStorage {
  read(): Promise<StoredAuthorization | null>;
  save(token: StoredAuthorization, credentialScope?: string): Promise<void>;
  delete(): Promise<void>;
}

const SERVICE = 'com.sinch.push.auth';

export function accountKeyFor(config: {
  clientID: string;
  projectID: string;
  configID: string;
  region: Region;
  customPushApiUrl?: string;
}): string {
  const regionComponent =
    config.region === 'eu1'
      ? 'EU1'
      : config.region === 'us1'
        ? 'US1'
        : `custom.${config.customPushApiUrl ?? 'unknown'}`;
  return [
    config.clientID,
    config.projectID,
    config.configID,
    regionComponent,
  ].join('.');
}

export class KeychainTokenStorage implements TokenStorage {
  private readonly service: string;

  constructor(account: string) {
    this.service = `${SERVICE}.${account}`;
  }

  async read(): Promise<StoredAuthorization | null> {
    const creds = await Keychain.getGenericPassword({ service: this.service });
    if (!creds || creds.password === '') return null;
    try {
      return JSON.parse(creds.password) as StoredAuthorization;
    } catch {
      return null;
    }
  }

  async save(token: StoredAuthorization, credentialScope = token.credentialScope): Promise<void> {
    const saved = await Keychain.setGenericPassword('token', JSON.stringify({ ...token, credentialScope }), {
      service: this.service,
      accessible: Keychain.ACCESSIBLE.AFTER_FIRST_UNLOCK_THIS_DEVICE_ONLY,
    });
    if (!saved) throw new Error('Keychain could not save the push credential');
  }

  async delete(): Promise<void> {
    const removed = await Keychain.resetGenericPassword({ service: this.service });
    if (!removed) throw new Error('Keychain could not delete the push credential');
  }
}
