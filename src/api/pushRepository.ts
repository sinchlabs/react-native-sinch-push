import { createClient, type Transport } from '@connectrpc/connect';
import {
  GetOtpTemplateRequestSchema,
  GetPublicKeyRequestSchema,
  ListPendingOtpRequestsRequestSchema,
  OtpMode as WireOtpMode,
  RespondOtpRequestSchema,
  RespondOtpResponse_Outcome,
  ReportEventsRequestSchema,
  SdkService,
  SubscribeRequestSchema,
  UnsubscribeRequestSchema,
} from '../generated/sinch/push/sdk/v1beta1/sdk_pb';
import { create } from '@bufbuild/protobuf';
import { PushEventType } from '../generated/sinch/push/events/v1beta1/events_pb';
import type { SubscribeDeviceInfo } from './deviceInfo';
import type { OtpRequest, OtpTemplate } from '../otp/types';

/** GetOtpTemplate timeout (CONTRACT D7: 3 s, like native). */
export const OTP_TEMPLATE_TIMEOUT_MS = 3000;
/** ListPendingOtpRequests / RespondOtp timeout. */
export const OTP_RPC_TIMEOUT_MS = 10_000;

export type OtpRespondOutcome = 'accepted' | 'already_answered' | 'expired' | 'unspecified';

const OTP_CODE_RE = /^[0-9]{4,10}$/;

/**
 * The event type of a queued report. Native queues 300 (DELIVERED, also what an entry without a
 * type means) and 700 (a sealed push the device could not open); anything else is not ours to send
 * and reads as DELIVERED, never as an unknown number on the wire.
 */
function reportedEventType(eventType: number | undefined): PushEventType {
  return eventType === PushEventType.E2EE_DECRYPT_FAILED
    ? PushEventType.E2EE_DECRYPT_FAILED
    : PushEventType.DELIVERED;
}

export interface PushRepository {
  sendDeviceToken(
    token: string,
    accessToken: string,
    configID: string,
    deviceInfo?: SubscribeDeviceInfo,
  ): Promise<void>;
  unsubscribe(currentDeviceToken: string, accessToken: string, configID: string): Promise<void>;
  getPublicKey(configID: string, accessToken: string): Promise<string>;
  /**
   * Reports each message with its event type (DELIVERED when none; `E2EE_DECRYPT_FAILED` for a
   * sealed push the device could not open); rejects with the transport's error, unhandled.
   */
  reportEvents(
    events: ReadonlyArray<{ messageId: string; subscriberId: string; eventType?: number }>,
    accessToken: string,
  ): Promise<void>;
  /**
   * OTP template (CONTRACT D4/D7), 3 s timeout. Not validated: the caller runs
   * `normalizeTemplate`. Rejects with the transport's (Connect) error.
   */
  getOtpTemplate(templateId: string | undefined, accessToken: string): Promise<OtpTemplate>;
  /**
   * The caller's pending OTP requests (CONTRACT P3), in server order, optionally
   * one message id. Rows with an unknown mode or a bad code are dropped. Rejects
   * with the transport's (Connect) error. Never logs a code.
   */
  listPendingOtpRequests(messageId: string | undefined, accessToken: string): Promise<OtpRequest[]>;
  /** `RespondOtp` (P4). Never logs `result` (D16). Rejects with the transport's error. */
  respondOtp(messageId: string, result: string, accessToken: string): Promise<OtpRespondOutcome>;
}

export class DefaultPushRepository implements PushRepository {
  constructor(private transport: Transport) {}

  async sendDeviceToken(
    token: string,
    accessToken: string,
    configID: string,
    deviceInfo?: SubscribeDeviceInfo,
  ): Promise<void> {
    const client = createClient(SdkService, this.transport);
    await client.subscribe(
      create(SubscribeRequestSchema, { token, config: configID, ...deviceInfo }),
      accessToken ? { headers: { authorization: accessToken } } : undefined,
    );
  }

  async unsubscribe(
    currentDeviceToken: string,
    accessToken: string,
    configID: string,
  ): Promise<void> {
    try {
      const client = createClient(SdkService, this.transport);
      await client.unsubscribe(
        create(UnsubscribeRequestSchema, { token: currentDeviceToken, config: configID }),
        accessToken ? { headers: { authorization: accessToken } } : undefined,
      );
    } catch (e) {
      // eslint-disable-next-line no-console
      console.warn('[sinch] unsubscribe error', e);
      // The caller keeps the logout for a retry: a swallowed failure left the server subscriber.
      throw e;
    }
  }

  async getPublicKey(configID: string, accessToken: string): Promise<string> {
    const client = createClient(SdkService, this.transport);
    const res = await client.getPublicKey(
      create(GetPublicKeyRequestSchema, { config: configID }),
      accessToken ? { headers: { authorization: accessToken } } : undefined,
    );
    return res.publicKey;
  }

  async reportEvents(
    events: ReadonlyArray<{ messageId: string; subscriberId: string; eventType?: number }>,
    accessToken: string,
  ): Promise<void> {
    const client = createClient(SdkService, this.transport);
    await client.reportEvents(
      create(ReportEventsRequestSchema, {
        events: events.map(({ messageId, subscriberId, eventType }) => ({
          messageId,
          subscriberId,
          eventType: reportedEventType(eventType),
        })),
      }),
      accessToken ? { headers: { authorization: accessToken } } : undefined,
    );
  }

  async getOtpTemplate(templateId: string | undefined, accessToken: string): Promise<OtpTemplate> {
    const client = createClient(SdkService, this.transport);
    const res = await client.getOtpTemplate(
      create(GetOtpTemplateRequestSchema, templateId ? { templateId } : {}),
      {
        timeoutMs: OTP_TEMPLATE_TIMEOUT_MS,
        ...(accessToken ? { headers: { authorization: accessToken } } : {}),
      },
    );
    return {
      templateId: res.templateId,
      version: res.version,
      backgroundColor: res.backgroundColor,
      title: res.title,
      subtitle: res.subtitle,
      imageUrl: res.imageUrl,
      primaryButton: {
        color: res.primaryButton?.color ?? '',
        text: res.primaryButton?.text ?? '',
        style: (res.primaryButton?.style ?? '') as OtpTemplate['primaryButton']['style'],
      },
      cancelButton: {
        color: res.cancelButton?.color ?? '',
        text: res.cancelButton?.text ?? '',
        style: (res.cancelButton?.style ?? '') as OtpTemplate['cancelButton']['style'],
      },
    };
  }

  async listPendingOtpRequests(
    messageId: string | undefined,
    accessToken: string,
  ): Promise<OtpRequest[]> {
    const client = createClient(SdkService, this.transport);
    const res = await client.listPendingOtpRequests(
      create(ListPendingOtpRequestsRequestSchema, messageId ? { messageId } : {}),
      {
        timeoutMs: OTP_RPC_TIMEOUT_MS,
        ...(accessToken ? { headers: { authorization: accessToken } } : {}),
      },
    );
    const out: OtpRequest[] = [];
    for (const r of res.requests) {
      if (!r.messageId) continue;
      let mode: OtpRequest['mode'];
      let code: string | undefined;
      if (r.mode === WireOtpMode.CODE) {
        if (!r.code || !OTP_CODE_RE.test(r.code)) continue;
        mode = 'code';
        code = r.code;
      } else if (r.mode === WireOtpMode.APPROVE) {
        mode = 'approve';
      } else {
        continue;
      }
      out.push({
        requestId: r.messageId,
        messageId: r.messageId,
        mode,
        ...(code !== undefined ? { code } : {}),
        // Field 5 is a hash on current servers. A positive field 6 marks the
        // legacy versioned template contract retained by the pinned descriptors.
        ...(r.templateVersion
          ? { templateVersion: r.templateVersion, ...(r.templateId ? { templateId: r.templateId } : {}) }
          : r.templateId ? { templateHash: r.templateId } : {}),
        expiresAt: Number(r.expiresAtUnixSeconds),
      });
    }
    return out;
  }

  async respondOtp(
    messageId: string,
    result: string,
    accessToken: string,
  ): Promise<OtpRespondOutcome> {
    const client = createClient(SdkService, this.transport);
    const res = await client.respondOtp(create(RespondOtpRequestSchema, { messageId, result }), {
      timeoutMs: OTP_RPC_TIMEOUT_MS,
      ...(accessToken ? { headers: { authorization: accessToken } } : {}),
    });
    switch (res.outcome) {
      case RespondOtpResponse_Outcome.ACCEPTED:
        return 'accepted';
      case RespondOtpResponse_Outcome.ALREADY_ANSWERED:
        return 'already_answered';
      case RespondOtpResponse_Outcome.EXPIRED:
        return 'expired';
      default:
        return 'unspecified';
    }
  }
}
