import { supabase } from './supabase.ts';
import { env } from './env.ts';
import { logger } from './logger.ts';

const VAPID_KEY = env.VITE_VAPID_PUBLIC_KEY;

export type PushFailure = 'not-installed' | 'unsupported' | 'not-configured' | 'denied' | 'not-signed-in' | 'error';

export type PushResult = { ok: true } | { ok: false; reason: PushFailure };

const isIos = () =>
  /iPad|iPhone|iPod/.test(navigator.userAgent) || (navigator.platform === 'MacIntel' && navigator.maxTouchPoints > 1);

const isStandalone = () =>
  window.matchMedia?.('(display-mode: standalone)').matches ||
  (navigator as Navigator & { standalone?: boolean }).standalone === true;

/** A user-facing explanation for a failed subscription. */
export function pushFailureMessage(reason: PushFailure): string {
  switch (reason) {
    case 'not-installed':
      return 'Auf dem iPhone gehen Benachrichtigungen nur, wenn Ryng zum Home-Bildschirm hinzugefügt ist (Teilen → Zum Home-Bildschirm).';
    case 'unsupported':
      return 'Dieser Browser unterstützt keine Push-Benachrichtigungen.';
    case 'not-configured':
      return 'Push ist auf dem Server noch nicht eingerichtet (VAPID-Schlüssel fehlt).';
    case 'denied':
      return 'Benachrichtigungen sind für Ryng blockiert. Erlaube sie in den Browser- oder Systemeinstellungen.';
    case 'not-signed-in':
      return 'Bitte melde dich an, um Benachrichtigungen zu aktivieren.';
    case 'error':
      return 'Push-Benachrichtigungen konnten nicht aktiviert werden. Versuch es später nochmal.';
  }
}

export async function subscribeToPush(): Promise<PushResult> {
  if (!('serviceWorker' in navigator) || !('PushManager' in window) || !('Notification' in window)) {
    return { ok: false, reason: isIos() && !isStandalone() ? 'not-installed' : 'unsupported' };
  }
  if (!VAPID_KEY) return { ok: false, reason: 'not-configured' };

  try {
    const permission = await Notification.requestPermission();
    if (permission !== 'granted') return { ok: false, reason: 'denied' };

    const registration = await navigator.serviceWorker.ready;

    // Check for existing subscription
    let subscription = await registration.pushManager.getSubscription();

    if (!subscription) {
      subscription = await registration.pushManager.subscribe({
        userVisibleOnly: true,
        applicationServerKey: urlBase64ToUint8Array(VAPID_KEY).buffer as ArrayBuffer,
      });
    }

    const {
      data: { user },
    } = await supabase.auth.getUser();
    if (!user) return { ok: false, reason: 'not-signed-in' };

    const key = subscription.toJSON();

    const { error } = await supabase.from('push_subscriptions').upsert(
      {
        user_id: user.id,
        endpoint: key.endpoint!,
        p256dh: key.keys!.p256dh,
        auth: key.keys!.auth,
      },
      { onConflict: 'user_id,endpoint' },
    );
    if (error) throw error;

    return { ok: true };
  } catch (e) {
    logger.warn('Push subscription failed', { error: String(e) });
    return { ok: false, reason: 'error' };
  }
}

export async function unsubscribeFromPush(): Promise<void> {
  const registration = await navigator.serviceWorker.ready;
  const subscription = await registration.pushManager.getSubscription();
  if (subscription) {
    const endpoint = subscription.endpoint;
    await subscription.unsubscribe();
    await supabase.from('push_subscriptions').delete().eq('endpoint', endpoint);
  }
}

export async function isPushSubscribed(): Promise<boolean> {
  if (!('serviceWorker' in navigator) || !('PushManager' in window)) return false;
  const registration = await navigator.serviceWorker.ready;
  const subscription = await registration.pushManager.getSubscription();
  return subscription !== null;
}

function urlBase64ToUint8Array(base64String: string): Uint8Array {
  const padding = '='.repeat((4 - (base64String.length % 4)) % 4);
  const base64 = (base64String + padding).replace(/-/g, '+').replace(/_/g, '/');
  const rawData = window.atob(base64);
  const outputArray = new Uint8Array(rawData.length);
  for (let i = 0; i < rawData.length; ++i) {
    outputArray[i] = rawData.charCodeAt(i);
  }
  return outputArray;
}
