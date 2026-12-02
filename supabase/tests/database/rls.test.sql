-- RLS and RPC checks. Run with: npx supabase test db
-- Two users: A owns data, B tries to read or change it. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(24);

-- ── Helpers ────────────────────────────────────────────────────
create function pg_temp.login(uid uuid) returns void language sql as $$
  select set_config('request.jwt.claim.sub', uid::text, true),
         set_config('request.jwt.claims', json_build_object('sub', uid, 'role', 'authenticated')::text, true);
$$;
create function pg_temp.logout() returns void language sql as $$
  select set_config('request.jwt.claim.sub', '', true),
         set_config('request.jwt.claims', '', true);
$$;

-- ── Fixtures (as postgres) ─────────────────────────────────────
insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'a@test.local'),
  ('bbbbbbbb-0000-0000-0000-000000000002', 'b@test.local');
insert into profiles (id) values
  ('aaaaaaaa-0000-0000-0000-000000000001'),
  ('bbbbbbbb-0000-0000-0000-000000000002')
on conflict (id) do nothing;

insert into plans (id, user_id, name, is_public) values
  ('11111111-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'A private', false),
  ('11111111-0000-0000-0000-000000000002', 'aaaaaaaa-0000-0000-0000-000000000001', 'A public', true);
insert into plan_days (id, plan_id, label) values
  ('22222222-0000-0000-0000-000000000001', '11111111-0000-0000-0000-000000000001', 'Tag 1'),
  ('22222222-0000-0000-0000-000000000002', '11111111-0000-0000-0000-000000000002', 'Tag 1');
insert into plan_exercises (day_id, name, work_seconds, pause_seconds) values
  ('22222222-0000-0000-0000-000000000001', 'Liegestütz', 45, 30);

insert into exercise_library (id, created_by, name, is_public) values
  ('33333333-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', 'A Geheimübung', false),
  ('33333333-0000-0000-0000-000000000002', null, 'Test Kniebeuge', true);

insert into sessions (id, user_id, started_at, finished_at, duration_sec, rounds, station_count) values
  ('44444444-0000-0000-0000-000000000001', 'aaaaaaaa-0000-0000-0000-000000000001', now() - interval '1 hour', now(), 1800, 3, 1),
  ('44444444-0000-0000-0000-000000000002', 'bbbbbbbb-0000-0000-0000-000000000002', now() - interval '1 hour', now(), 1800, 3, 1);
insert into session_entries (session_id, station_index, station_name, work_seconds, weight_kg, library_exercise_id) values
  ('44444444-0000-0000-0000-000000000001', 0, 'A Geheimübung', 45, 80, '33333333-0000-0000-0000-000000000001'),
  ('44444444-0000-0000-0000-000000000002', 0, 'Test Kniebeuge', 45, 60, '33333333-0000-0000-0000-000000000002');

insert into presets (user_id, name, config, stations) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'A preset', '{}'::jsonb, '[]'::jsonb);
insert into push_subscriptions (user_id, endpoint, p256dh, auth) values
  ('aaaaaaaa-0000-0000-0000-000000000001', 'https://push.example/a', 'k', 'a');
insert into notification_preferences (user_id) values ('aaaaaaaa-0000-0000-0000-000000000001');

-- ── B reads A's data ───────────────────────────────────────────
set local role authenticated;
select pg_temp.login('bbbbbbbb-0000-0000-0000-000000000002');

select is_empty($$ select 1 from plans where id = '11111111-0000-0000-0000-000000000001' $$,
  'B cannot see A''s private plan');
select isnt_empty($$ select 1 from plans where id = '11111111-0000-0000-0000-000000000002' $$,
  'B can see A''s public plan');
select is_empty($$ select 1 from plan_exercises where day_id = '22222222-0000-0000-0000-000000000001' $$,
  'B cannot see exercises of A''s private plan');
select is_empty($$ select 1 from sessions where user_id = 'aaaaaaaa-0000-0000-0000-000000000001' $$,
  'B cannot see A''s sessions');
select is_empty($$ select 1 from session_entries where session_id = '44444444-0000-0000-0000-000000000001' $$,
  'B cannot see A''s session entries');
select is_empty($$ select 1 from presets where user_id = 'aaaaaaaa-0000-0000-0000-000000000001' $$,
  'B cannot see A''s presets');
select is_empty($$ select 1 from push_subscriptions where user_id = 'aaaaaaaa-0000-0000-0000-000000000001' $$,
  'B cannot see A''s push subscriptions');
select is_empty($$ select 1 from notification_preferences where user_id = 'aaaaaaaa-0000-0000-0000-000000000001' $$,
  'B cannot see A''s notification preferences');
select is_empty($$ select 1 from exercise_library where id = '33333333-0000-0000-0000-000000000001' $$,
  'B cannot see A''s private exercise');
select is_empty($$ select 1 from get_last_weights(array['A Geheimübung'], array['33333333-0000-0000-0000-000000000001']::uuid[]) $$,
  'get_last_weights never returns another user''s weights');

-- ── B writes A's data ──────────────────────────────────────────
update plans set name = 'hacked' where id = '11111111-0000-0000-0000-000000000002';
select is((select name from plans where id = '11111111-0000-0000-0000-000000000002'), 'A public',
  'B cannot rename A''s public plan');
delete from plans where id = '11111111-0000-0000-0000-000000000002';
select isnt_empty($$ select 1 from plans where id = '11111111-0000-0000-0000-000000000002' $$,
  'B cannot delete A''s public plan');
select throws_ok(
  $$ insert into plan_exercises (day_id, name, work_seconds, pause_seconds)
     values ('22222222-0000-0000-0000-000000000002', 'Spam', 45, 30) $$,
  '42501', null, 'B cannot add exercises to A''s public plan');
select throws_ok(
  $$ insert into sessions (user_id, started_at, finished_at, duration_sec, rounds, station_count)
     values ('aaaaaaaa-0000-0000-0000-000000000001', now(), now(), 1, 1, 1) $$,
  '42501', null, 'B cannot create sessions for A');
select throws_ok(
  $$ insert into plans (user_id, name, is_system) values ('bbbbbbbb-0000-0000-0000-000000000002', 'Fake system', true) $$,
  '42501', null, 'B cannot create a system plan');
select throws_ok(
  $$ insert into exercise_votes (user_id, exercise_id) values ('bbbbbbbb-0000-0000-0000-000000000002', '33333333-0000-0000-0000-000000000001') $$,
  '42501', null, 'B cannot vote on A''s private exercise');

-- Counters are server-owned
insert into plans (id, user_id, name) values ('11111111-0000-0000-0000-000000000003', 'bbbbbbbb-0000-0000-0000-000000000002', 'B plan');
update plans set copy_count = 999, vote_count = 999 where id = '11111111-0000-0000-0000-000000000003';
select is((select copy_count + vote_count from plans where id = '11111111-0000-0000-0000-000000000003'), 0,
  'B cannot set counters on own plan');

-- Server-only tables and functions
select throws_ok($$ select 1 from plan_copies $$, '42501', null, 'B cannot read plan_copies');
select throws_ok($$ select 1 from notification_targets('reminder') $$, '42501', null, 'B cannot call notification_targets');

-- ── Copy counts ────────────────────────────────────────────────
select increment_plan_copy_count('11111111-0000-0000-0000-000000000002');
select increment_plan_copy_count('11111111-0000-0000-0000-000000000002');
select pg_temp.login('aaaaaaaa-0000-0000-0000-000000000001');
select increment_plan_copy_count('11111111-0000-0000-0000-000000000002');
reset role;
select is((select copy_count from plans where id = '11111111-0000-0000-0000-000000000002'), 1,
  'copy_count counts once per user and ignores the owner');

-- ── Usage counting ─────────────────────────────────────────────
set local role authenticated;
select pg_temp.login('bbbbbbbb-0000-0000-0000-000000000002');
select increment_exercise_usage_for_session('44444444-0000-0000-0000-000000000002');
select increment_exercise_usage_for_session('44444444-0000-0000-0000-000000000002');
select increment_exercise_usage_for_session('44444444-0000-0000-0000-000000000001');
reset role;
select is((select usage_count from exercise_library where id = '33333333-0000-0000-0000-000000000002'), 1,
  'usage counts once per session, by library id');
select is((select usage_count from exercise_library where id = '33333333-0000-0000-0000-000000000001'), 0,
  'B cannot count usage on A''s session');

-- ── Anonymous ──────────────────────────────────────────────────
set local role anon;
select pg_temp.logout();
select is_empty($$ select 1 from sessions $$, 'anon sees no sessions');
select throws_ok($$ select increment_plan_copy_count('11111111-0000-0000-0000-000000000002') $$,
  '42501', null, 'anon cannot call increment_plan_copy_count');
reset role;

select * from finish();
rollback;
