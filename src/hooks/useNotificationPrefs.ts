import { useQuery, useMutation, useQueryClient } from '@tanstack/react-query';
import { supabase } from '../lib/supabase.ts';
import { logger } from '../lib/logger.ts';
import { toast } from '../stores/toast-store.ts';

export interface NotificationPrefs {
  reminder_enabled: boolean;
  reminder_time: string; // HH:MM, in the user's local time
  recap_enabled: boolean;
  comeback_enabled: boolean;
  timezone?: string; // IANA name, e.g. "Europe/Berlin"
}

const defaults: NotificationPrefs = {
  reminder_enabled: false,
  reminder_time: '18:00',
  recap_enabled: true,
  comeback_enabled: true,
};

/** The device's IANA timezone. The server schedules pushes in this zone. */
export function deviceTimezone(): string {
  try {
    return Intl.DateTimeFormat().resolvedOptions().timeZone || 'Europe/Berlin';
  } catch {
    return 'Europe/Berlin';
  }
}

export function useNotificationPrefs() {
  return useQuery({
    queryKey: ['notification_prefs'],
    queryFn: async (): Promise<NotificationPrefs> => {
      const {
        data: { user },
      } = await supabase.auth.getUser();
      if (!user) return defaults;

      const { data } = await supabase.from('notification_preferences').select('*').eq('user_id', user.id).maybeSingle();
      if (!data) return defaults;

      // Travelled or moved: follow the device so reminders keep their local time.
      const tz = deviceTimezone();
      if (data.timezone !== tz) {
        supabase
          .from('notification_preferences')
          .update({ timezone: tz, updated_at: new Date().toISOString() })
          .eq('user_id', user.id)
          .then(({ error }) => {
            if (error) logger.warn('Timezone sync failed', { error: error.message });
          });
      }
      return data;
    },
  });
}

export function useUpdateNotificationPrefs() {
  const qc = useQueryClient();
  return useMutation({
    mutationFn: async (prefs: Partial<NotificationPrefs>) => {
      const {
        data: { user },
      } = await supabase.auth.getUser();
      if (!user) throw new Error('Not authenticated');

      const { error } = await supabase.from('notification_preferences').upsert({
        user_id: user.id,
        ...prefs,
        timezone: deviceTimezone(),
        updated_at: new Date().toISOString(),
      });
      if (error) throw error;
    },
    onSuccess: () => qc.invalidateQueries({ queryKey: ['notification_prefs'] }),
    onError: () => toast.error('Einstellung konnte nicht gespeichert werden'),
  });
}
