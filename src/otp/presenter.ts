// The process-wide OtpPresenter `<SinchOtpModal />` talks to.
//
// The modal may mount before `initialize` built the manager (or the manager may
// be rebuilt by a second `initialize`), so the modal gets a stable proxy: its
// subscriptions are kept here and attached to whichever manager is current.

import { OtpErrorCode, type OtpAction, type OtpPresentation, type OtpPresenter } from './types';

type Listener = (presentation: OtpPresentation | null) => void;

interface Attached {
  listener: Listener;
  detach: (() => void) | null;
}

let current: OtpPresenter | null = null;
let generation = 0;
const subscriptions = new Set<Attached>();

function attach(s: Attached, presenter: OtpPresenter | null, gen: number): void {
  if (!presenter) {
    s.listener(null);
    return;
  }
  const isCurrent = () => generation === gen && subscriptions.has(s);
  // subscribe() can synchronously notify a listener that replaces the presenter.
  const detach = presenter.subscribe((presentation) => {
    if (isCurrent()) s.listener(presentation);
  });
  if (isCurrent()) s.detach = detach;
  else detach();
}

/** Called by the manager when it is built (and with `null` when it is torn down). */
export function setOtpPresenter(presenter: OtpPresenter | null): void {
  const gen = ++generation;
  for (const s of subscriptions) {
    s.detach?.();
    s.detach = null;
  }
  current = presenter;
  for (const s of [...subscriptions]) {
    if (gen !== generation) return;
    if (subscriptions.has(s)) attach(s, presenter, gen);
  }
}

const proxy: OtpPresenter = {
  subscribe(listener: Listener): () => void {
    const s: Attached = { listener, detach: null };
    subscriptions.add(s);
    attach(s, current, generation);
    return () => {
      s.detach?.();
      s.detach = null;
      subscriptions.delete(s);
    };
  },
  answer(requestId: string, action: OtpAction): Promise<void> {
    if (!current) {
      return Promise.reject(
        Object.assign(new Error('OTP request unknown: SinchPush not initialized'), {
          code: OtpErrorCode.unknownRequest,
        }),
      );
    }
    return current.answer(requestId, action);
  },
};

/** The stable presenter the modal uses. */
export function getOtpPresenter(): OtpPresenter {
  return proxy;
}

/** Number of mounted subscribers; the manager's delivery gate is open while > 0. */
export function presenterSubscriberCount(): number {
  return subscriptions.size;
}
