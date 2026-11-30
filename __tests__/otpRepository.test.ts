import { Code, ConnectError } from '@connectrpc/connect';
import { PushEventType } from '../src/generated/sinch/push/events/v1beta1/events_pb';
import { DefaultPushRepository, OTP_RPC_TIMEOUT_MS } from '../src/api/pushRepository';
import { fakeTransport } from './fakeTransport';
import { templateGolden } from './otpGoldenFiles';

const golden = templateGolden();

const wire = {
  templateId: 'default',
  version: 1,
  backgroundColor: '#FFFFFF',
  title: 'Verification',
  subtitle: 'Confirm it is you',
  imageUrl: '',
  primaryButton: { color: '#0B5FFF', text: 'Confirm', style: 'filled' },
  cancelButton: { color: '#6B7280', text: 'Cancel', style: 'outlined' },
};

describe('DefaultPushRepository OTP', () => {
  describe('getOtpTemplate', () => {
    it('sends the raw authorization header, the template_id and a 3 s timeout', async () => {
      const seen: any[] = [];
      const repo = new DefaultPushRepository(
        fakeTransport((method, request, header, timeoutMs) => {
          seen.push({ method, request, auth: new Headers(header).get('authorization'), timeoutMs });
          return wire;
        }),
      );

      const template = await repo.getOtpTemplate('promo_1', 'jwt-1');

      expect(seen).toHaveLength(1);
      expect(seen[0].method).toBe('GetOtpTemplate');
      expect(seen[0].auth).toBe('jwt-1');
      expect(seen[0].request.templateId).toBe('promo_1');
      expect(seen[0].timeoutMs).toBe(3000);
      expect(template).toEqual(golden);
    });

    it('leaves template_id absent when none is given', async () => {
      let request: any;
      const repo = new DefaultPushRepository(
        fakeTransport((_m, r) => {
          request = r;
          return wire;
        }),
      );
      await repo.getOtpTemplate(undefined, 'jwt-1');
      expect(request.templateId).toBeUndefined();
    });

    it('surfaces the Connect error with its code', async () => {
      const repo = new DefaultPushRepository(
        fakeTransport(() => {
          throw new ConnectError('no such template', Code.NotFound);
        }),
      );
      await expect(repo.getOtpTemplate('x', 'jwt-1')).rejects.toMatchObject({ code: Code.NotFound });
    });
  });

  describe('listPendingOtpRequests', () => {
    const row = (over: Record<string, unknown> = {}) => ({
      messageId: 'm1',
      mode: 1,
      code: '482913',
      expiresAtUnixSeconds: 1763470000n,
      templateId: 'promo_1',
      templateVersion: 3,
      ...over,
    });

    it('sends the auth header, an optional message_id and a 10 s timeout', async () => {
      const seen: any[] = [];
      const repo = new DefaultPushRepository(
        fakeTransport((method, request, header, timeoutMs) => {
          seen.push({ method, request, auth: new Headers(header).get('authorization'), timeoutMs });
          return { requests: [] };
        }),
      );
      await repo.listPendingOtpRequests('m1', 'jwt-1');
      await repo.listPendingOtpRequests(undefined, 'jwt-1');
      expect(seen[0]).toMatchObject({ method: 'ListPendingOtpRequests', auth: 'jwt-1', timeoutMs: OTP_RPC_TIMEOUT_MS });
      expect(OTP_RPC_TIMEOUT_MS).toBe(10_000);
      expect(seen[0].request.messageId).toBe('m1');
      expect(seen[1].request.messageId).toBeUndefined();
    });

    it('maps rows in server order and drops the bad ones', async () => {
      const repo = new DefaultPushRepository(
        fakeTransport(() => ({
          requests: [
            row(),
            row({ messageId: 'a', mode: 2, code: '999999', templateId: '', templateVersion: 0 }),
            row({ messageId: 'unspec', mode: 0 }),
            row({ messageId: 'nocode', code: undefined }),
            row({ messageId: 'short', code: '123' }),
            row({ messageId: 'letters', code: '12ab34' }),
            row({ messageId: 'long', code: '12345678901' }),
            row({ messageId: 'c2', code: '1234' }),
          ],
        })),
      );
      expect(await repo.listPendingOtpRequests(undefined, 'jwt-1')).toEqual([
        {
          requestId: 'm1',
          messageId: 'm1',
          mode: 'code',
          code: '482913',
          templateId: 'promo_1',
          templateVersion: 3,
          expiresAt: 1763470000,
        },
        { requestId: 'a', messageId: 'a', mode: 'approve', expiresAt: 1763470000 },
        { requestId: 'c2', messageId: 'c2', mode: 'code', code: '1234', templateId: 'promo_1', templateVersion: 3, expiresAt: 1763470000 },
      ]);
    });

    it('treats field 5 without a legacy version as the current server hash', async () => {
      const repo = new DefaultPushRepository(fakeTransport(() => ({
        requests: [row({ templateId: 'sha256:09b4d1', templateVersion: undefined })],
      })));
      const [request] = await repo.listPendingOtpRequests(undefined, 'jwt');
      expect(request).toMatchObject({ requestId: 'm1', templateHash: 'sha256:09b4d1' });
      expect(request).not.toHaveProperty('templateId');
      expect(request).not.toHaveProperty('templateVersion');
    });

    it('surfaces the Connect error with its code', async () => {
      const repo = new DefaultPushRepository(
        fakeTransport(() => {
          throw new ConnectError('x', Code.Unavailable);
        }),
      );
      await expect(repo.listPendingOtpRequests(undefined, 'jwt-1')).rejects.toMatchObject({
        code: Code.Unavailable,
      });
    });
  });

  describe('respondOtp', () => {
    it('sends message_id and result with the auth header and a 10 s timeout', async () => {
      const seen: any[] = [];
      const repo = new DefaultPushRepository(
        fakeTransport((method, request, header, timeoutMs) => {
          seen.push({ method, request, auth: new Headers(header).get('authorization'), timeoutMs });
          return { outcome: 1 };
        }),
      );
      expect(await repo.respondOtp('m1', 'CONFIRMED', 'jwt-1')).toBe('accepted');
      expect(seen[0]).toMatchObject({ method: 'RespondOtp', auth: 'jwt-1', timeoutMs: 10_000 });
      expect(seen[0].request).toMatchObject({ messageId: 'm1', result: 'CONFIRMED' });
    });

    it.each([
      [1, 'accepted'],
      [2, 'already_answered'],
      [3, 'expired'],
      [0, 'unspecified'],
      [99, 'unspecified'],
    ])('maps outcome %s to %s', async (outcome, expected) => {
      const repo = new DefaultPushRepository(fakeTransport(() => ({ outcome })));
      expect(await repo.respondOtp('m', 'CANCELLED', 'jwt-1')).toBe(expected);
    });

    it('surfaces the Connect error with its code', async () => {
      const repo = new DefaultPushRepository(
        fakeTransport(() => {
          throw new ConnectError('bad', Code.InvalidArgument);
        }),
      );
      await expect(repo.respondOtp('m', 'APPROVED', 'jwt-1')).rejects.toMatchObject({
        code: Code.InvalidArgument,
      });
    });
  });

  it('reportEvents stays DELIVERED-only', async () => {
    let request: any;
    const repo = new DefaultPushRepository(
      fakeTransport((_m, r) => {
        request = r;
        return undefined;
      }),
    );
    await repo.reportEvents([{ messageId: 'm1', subscriberId: 's1' }], 'jwt-1');
    expect(request.events[0].eventType).toBe(PushEventType.DELIVERED);
  });
});
