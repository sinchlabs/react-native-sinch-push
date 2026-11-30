// The one seam to the native OTP screen security (CONTRACT D31): `<SinchOtpModal />` and its tests
// go through here. Never rejects: a failure is logged and reads as "not captured".

import { nativeSetOtpScreenSecure } from '../api/eventBus';

/**
 * Turns the secure screen on or off. `viewTag` is the react tag of a view inside the Modal (-1
 * when unknown). Resolves with "the screen is being captured right now" (iOS only, else false).
 */
export async function setOtpScreenSecure(secure: boolean, viewTag: number = -1): Promise<boolean> {
  try {
    return (await nativeSetOtpScreenSecure(secure, viewTag)) === true;
  } catch (e) {
    console.warn('[sinch] securing the OTP screen failed', e instanceof Error ? e.message : e);
    return false;
  }
}
