-- ============================================
-- 024: Review fixes (Dec 2026)
--
-- 1. AI planner removed: drop its rate-limit table
-- 2. Notifications run on the user's local time (timezone per user)
-- 3. Cron jobs read the project URL and service-role key from Vault
-- 4. Exercise usage is counted by library id (normalized name as fallback)
-- 5. Copy counts are counted once per user and plan
--
-- BEFORE running this migration, create the two Vault secrets once
-- (Supabase SQL editor):
--
--   select vault.create_secret('https://<ref>.supabase.co', 'project_url');
--   select vault.create_secret('<service-role-key>', 'service_role_key');
--
-- AFTER it ran, remove the old, readable database settings:
--
--   ALTER DATABASE postgres RESET app.settings.supabase_url;
--   ALTER DATABASE postgres RESET app.settings.service_role_key;
-- ============================================

-- ── 1. AI planner ──────────────────────────────────────────────

DROP TABLE IF EXISTS ai_usage;

-- ── 2. Timezone-aware notifications ────────────────────────────

ALTER TABLE notification_preferences
  ADD COLUMN IF NOT EXISTS timezone text NOT NULL DEFAULT 'Europe/Berlin';

-- Unknown zone names (old browsers, typos) keep the previous value instead
-- of breaking the scheduler with an "unrecognized time zone" error.
CREATE OR REPLACE FUNCTION public.validate_notification_timezone()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = public
AS $$
BEGIN
  IF NEW.timezone IS NULL
     OR NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = NEW.timezone) THEN
    NEW.timezone := CASE WHEN TG_OP = 'UPDATE' THEN OLD.timezone ELSE 'Europe/Berlin' END;
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS validate_notification_timezone ON notification_preferences;
CREATE TRIGGER validate_notification_timezone
  BEFORE INSERT OR UPDATE OF timezone ON notification_preferences
  FOR EACH ROW EXECUTE FUNCTION validate_notification_timezone();

CREATE INDEX IF NOT EXISTS idx_sessions_user_started
  ON sessions(user_id, started_at DESC);

-- Who gets which push right now. Called by the send-notification edge
-- function (service role) on every cron run; p_now exists for tests.
--   reminder: reminder_time falls in the current local 30-minute window
--             and the user hasn't trained today (local day)
--   recap:    Sunday, 20:xx local time; session_count = last 7 days
--   comeback: 10:xx local time, no session in the last 3 days
CREATE OR REPLACE FUNCTION public.notification_targets(p_kind text, p_now timestamptz DEFAULT now())
RETURNS TABLE(user_id uuid, session_count int)
LANGUAGE sql
STABLE
SET search_path = public
AS $$
  WITH prefs AS (
    SELECT
      np.user_id,
      np.reminder_enabled,
      np.recap_enabled,
      np.comeback_enabled,
      np.reminder_time,
      np.timezone,
      (p_now AT TIME ZONE np.timezone) AS local_now
    FROM notification_preferences np
    WHERE EXISTS (SELECT 1 FROM push_subscriptions ps WHERE ps.user_id = np.user_id)
  )
  SELECT p.user_id, 0
  FROM prefs p
  WHERE p_kind = 'reminder'
    AND p.reminder_enabled
    AND (extract(hour FROM p.reminder_time) * 60 + extract(minute FROM p.reminder_time))
        - floor((extract(hour FROM p.local_now) * 60 + extract(minute FROM p.local_now)) / 30) * 30
        BETWEEN 0 AND 29
    AND NOT EXISTS (
      SELECT 1 FROM sessions s
      WHERE s.user_id = p.user_id
        AND s.started_at >= (date_trunc('day', p.local_now) AT TIME ZONE p.timezone)
    )

  UNION ALL

  SELECT p.user_id,
    (SELECT count(*)::int FROM sessions s
     WHERE s.user_id = p.user_id AND s.started_at >= p_now - interval '7 days')
  FROM prefs p
  WHERE p_kind = 'recap'
    AND p.recap_enabled
    AND extract(dow FROM p.local_now) = 0
    AND extract(hour FROM p.local_now) = 20

  UNION ALL

  SELECT p.user_id, 0
  FROM prefs p
  WHERE p_kind = 'comeback'
    AND p.comeback_enabled
    AND extract(hour FROM p.local_now) = 10
    AND NOT EXISTS (
      SELECT 1 FROM sessions s
      WHERE s.user_id = p.user_id AND s.started_at >= p_now - interval '3 days'
    );
$$;

REVOKE EXECUTE ON FUNCTION public.notification_targets(text, timestamptz) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.notification_targets(text, timestamptz) TO service_role;

-- ── 3. Cron jobs: Vault secrets, local-time scheduling ─────────
-- Recap and comeback now run hourly; notification_targets() decides whose
-- local time matches. Same job names, so these replace the jobs from 021.

SELECT cron.schedule(
  'training-reminders',
  '*/30 * * * *',
  $$
  SELECT net.http_post(
    url     := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'project_url') || '/functions/v1/send-notification',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'service_role_key'),
      'Content-Type',  'application/json'
    ),
    body    := '{"type":"reminder"}'::jsonb
  );
  $$
);

SELECT cron.schedule(
  'weekly-recap',
  '0 * * * *',
  $$
  SELECT net.http_post(
    url     := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'project_url') || '/functions/v1/send-notification',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'service_role_key'),
      'Content-Type',  'application/json'
    ),
    body    := '{"type":"recap"}'::jsonb
  );
  $$
);

SELECT cron.schedule(
  'comeback-check',
  '0 * * * *',
  $$
  SELECT net.http_post(
    url     := (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'project_url') || '/functions/v1/send-notification',
    headers := jsonb_build_object(
      'Authorization', 'Bearer ' || (SELECT decrypted_secret FROM vault.decrypted_secrets WHERE name = 'service_role_key'),
      'Content-Type',  'application/json'
    ),
    body    := '{"type":"comeback"}'::jsonb
  );
  $$
);

-- ── 4. Usage counting by library id ────────────────────────────

CREATE OR REPLACE FUNCTION public.increment_exercise_usage_for_session(p_session_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  UPDATE sessions
  SET usage_counted = true
  WHERE id = p_session_id
    AND user_id = auth.uid()
    AND usage_counted = false;
  IF NOT FOUND THEN
    RETURN;
  END IF;

  UPDATE exercise_library e
  SET usage_count = usage_count + 1
  WHERE e.id IN (
      SELECT DISTINCT coalesce(
        se.library_exercise_id,
        (
          SELECT x.id
          FROM exercise_library x
          WHERE normalize_exercise_name(x.name) = normalize_exercise_name(se.station_name)
            AND (x.created_by = auth.uid() OR x.created_by IS NULL OR x.is_public)
          ORDER BY (x.created_by = auth.uid()) DESC NULLS LAST, (x.created_by IS NULL) DESC
          LIMIT 1
        )
      )
      FROM session_entries se
      WHERE se.session_id = p_session_id
    )
    AND (e.is_public = true OR e.created_by IS NULL OR e.created_by = auth.uid());
END;
$$;

REVOKE EXECUTE ON FUNCTION public.increment_exercise_usage_for_session(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.increment_exercise_usage_for_session(uuid) TO authenticated;

-- ── 5. Copy counts: once per user and plan ─────────────────────

CREATE TABLE IF NOT EXISTS plan_copies (
  user_id   uuid NOT NULL REFERENCES profiles(id) ON DELETE CASCADE,
  plan_id   uuid NOT NULL REFERENCES plans(id) ON DELETE CASCADE,
  copied_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (user_id, plan_id)
);

ALTER TABLE plan_copies ENABLE ROW LEVEL SECURITY;
-- No policies: only increment_plan_copy_count() writes here.
REVOKE ALL ON plan_copies FROM anon, authenticated;

CREATE OR REPLACE FUNCTION public.increment_plan_copy_count(p_plan_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RETURN;
  END IF;

  -- Only public/system plans count, and copying your own plan doesn't.
  IF NOT EXISTS (
    SELECT 1 FROM plans
    WHERE id = p_plan_id
      AND (is_public = true OR is_system = true)
      AND user_id IS DISTINCT FROM auth.uid()
  ) THEN
    RETURN;
  END IF;

  INSERT INTO plan_copies (user_id, plan_id)
  VALUES (auth.uid(), p_plan_id)
  ON CONFLICT DO NOTHING;

  IF FOUND THEN
    UPDATE plans SET copy_count = copy_count + 1 WHERE id = p_plan_id;
  END IF;
END;
$$;

REVOKE EXECUTE ON FUNCTION public.increment_plan_copy_count(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.increment_plan_copy_count(uuid) TO authenticated;
