import type {
  AppConfig,
  AuthModel,
  AuthRepository,
  SinchIdentity,
} from './authRepository';
import { decodeJwtClaims } from './jwtClaims';
import { setAuthToken } from './transport';
import type { StoredAuthorization, TokenStorage } from './tokenStorage';

export interface AuthDataSource {
  generateToken(config: AppConfig, identity: SinchIdentity): Promise<AuthModel>;
  currentAccessToken(): Promise<string | null>;
  currentAuthorization(): Promise<AuthModel | null>;
  isLoggedIn(): Promise<boolean>;
  identityHashValue(): Promise<string | null>;
  deleteToken(): Promise<void>;
}

export class DefaultAuthDataSource implements AuthDataSource {
  constructor(
    private readonly repo: AuthRepository,
    private readonly storage: TokenStorage,
    private readonly onTokenChanged: (token: string | null) => void = setAuthToken,
    private readonly isCurrent: () => boolean = () => true,
    private readonly scope?: { credentialKey: string; waitForPreviousMint(): Promise<void> | undefined },
  ) {}

  async generateToken(
    config: AppConfig,
    identity: SinchIdentity,
  ): Promise<AuthModel> {
    const previous = await this.storage.read();
    const cached = this.forCurrentScope(previous);
    this.requireCurrent();
    if (
      cached &&
      cached.clientID === config.clientID &&
      cached.projectID === config.projectID &&
      cached.configID === config.configID &&
      cached.region === config.region &&
      identityHashOf(identity) === cached.identityHash &&
      !isExpired(cached.accessToken)
    ) {
      this.onTokenChanged(cached.accessToken);
      return cached;
    }

    let token: AuthModel;
    if (identity.kind === 'anonymous') {
      token = await this.repo.createAnonymousToken(config);
    } else if (identity.kind === 'selfSigned') {
      token = await this.repo.createSignedToken(
        config,
        identity.userId,
        identity.signedUserId,
      );
    } else {
      const secret = await hmacSha512Hex(identity.userId, identity.appSecret);
      this.requireCurrent();
      token = await this.repo.createSignedToken(config, identity.userId, secret);
    }

    this.requireCurrent();
    await this.storage.save(token, this.scope?.credentialKey);
    if (!this.isCurrent()) {
      // The serialized identity operation may have been superseded during the write.
      // Preserve the prior record's provenance when restoring it.
      if (previous) await this.storage.save(previous);
      else await this.storage.delete();
      this.requireCurrent();
    }
    this.onTokenChanged(token.accessToken);
    return token;
  }

  private requireCurrent(): void {
    if (!this.isCurrent()) throw new Error('SDK configuration changed while setting identity');
  }

  private forCurrentScope(auth: StoredAuthorization | null): AuthModel | null {
    // Older SDKs saved credentials without a scope. Newly written credentials carry their
    // endpoints in the same Keychain record, so a failed rollback cannot transfer them.
    return this.scope && auth?.credentialScope !== undefined && auth.credentialScope !== this.scope.credentialKey
      ? null
      : auth;
  }

  async currentAccessToken(): Promise<string | null> {
    if (!this.isCurrent()) return null;
    const auth = await this.readAuthorization();
    return this.isCurrent() ? (auth?.accessToken ?? null) : null;
  }

  async currentAuthorization(): Promise<AuthModel | null> {
    return this.readAuthorization();
  }

  private async readAuthorization(): Promise<AuthModel | null> {
    const previousMint = this.scope?.waitForPreviousMint();
    if (previousMint) await previousMint;
    return this.forCurrentScope(await this.storage.read());
  }

  async isLoggedIn(): Promise<boolean> {
    return (await this.currentAuthorization()) !== null;
  }

  async identityHashValue(): Promise<string | null> {
    const m = await this.currentAuthorization();
    if (!m) return null;
    // A stored token is plain JSON, so the model's `identityHash` getter is gone.
    return m.identityHash ?? (m.sinchIdentity ? identityHashOf(m.sinchIdentity) : null);
  }

  async deleteToken(): Promise<void> {
    await this.storage.delete();
    this.onTokenChanged(null);
  }
}

/** Whether the JWT carries an `exp` that has passed (no `exp`: not expired). */
function isExpired(accessToken: string): boolean {
  const exp = decodeJwtClaims(accessToken)?.exp;
  return exp !== undefined && exp * 1000 <= Date.now();
}

export function identityHashOf(identity: SinchIdentity): string {
  if (identity.kind === 'selfSignedWithAppSecret') {
    return `selfSigned.${identity.userId}`;
  }
  if (identity.kind === 'selfSigned') {
    return `selfSigned.${identity.userId}.${identity.signedUserId}`;
  }
  return `anonymous`;
}

async function hmacSha512Hex(message: string, key: string): Promise<string> {
  const CryptoJS = await import('crypto-js');
  return CryptoJS.HmacSHA512(message, key).toString(CryptoJS.enc.Hex);
}
