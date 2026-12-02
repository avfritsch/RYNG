/**
 * Edge Function: send-notification
 *
 * Sends push notifications. Called by pg_cron via pg_net (see migrations
 * 021 and 024): reminders every 30 minutes, recap and comeback hourly.
 *
 * Who is due is decided in SQL by notification_targets(), which works in each
 * user's own timezone (notification_preferences.timezone).
 *
 * Request body: { "type": "reminder" | "recap" | "comeback" }
 */

// deno-lint-ignore-file no-explicit-any

import { sendToUser, type PushPayload } from '../_shared/web-push.ts';
import { adminClient, isServiceCall } from '../_shared/auth.ts';

type Kind = 'reminder' | 'recap' | 'comeback';

const KINDS: readonly Kind[] = ['reminder', 'recap', 'comeback'];

function payloadFor(kind: Kind, sessionCount: number): PushPayload {
  switch (kind) {
    case 'reminder':
      return {
        title: '\u{1F4AA} Zeit f\u00FCr dein Training!',
        body: 'Dein Trainingsplan wartet auf dich.',
        url: '/',
      };
    case 'recap':
      return {
        title: '\u{1F4CA} Dein Wochen-Recap',
        body:
          sessionCount === 0
            ? 'Diese Woche kein Training. N\u00E4chste Woche packst du es!'
            : `Diese Woche: ${sessionCount} Training${sessionCount > 1 ? 's' : ''} absolviert. Weiter so!`,
        url: '/history',
      };
    case 'comeback':
      return {
        title: '\u{1F525} Dein Streak wartet!',
        body: 'Schon 3 Tage ohne Training. Komm zur\u00FCck und bleib dran!',
        url: '/',
      };
  }
}

Deno.serve(async (req) => {
  // Only pg_cron (which sends the service-role key) may trigger broadcasts.
  if (!isServiceCall(req)) {
    return jsonResponse({ error: 'Forbidden' }, 403);
  }

  let body: { type?: string };
  try {
    body = await req.json();
  } catch {
    return jsonResponse({ error: 'Invalid JSON body' }, 400);
  }

  const kind = body.type as Kind;
  if (!KINDS.includes(kind)) {
    return jsonResponse({ error: `Unknown notification type: ${body.type}` }, 400);
  }

  const supabase = adminClient();

  try {
    const { data: targets, error } = await supabase.rpc('notification_targets', { p_kind: kind });
    if (error) throw error;

    let sent = 0;
    for (const t of (targets ?? []) as { user_id: string; session_count: number }[]) {
      if (await sendToUser(supabase, t.user_id, payloadFor(kind, t.session_count))) sent++;
    }
    return jsonResponse({ type: kind, due: targets?.length ?? 0, sent });
  } catch (err: any) {
    console.error('send-notification error:', err);
    return jsonResponse({ error: err?.message || 'Internal error' }, 500);
  }
});

function jsonResponse(data: unknown, status = 200) {
  return new Response(JSON.stringify(data), {
    status,
    headers: { 'Content-Type': 'application/json' },
  });
}
