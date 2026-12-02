-- notification_targets(): pushes follow each user's local time.
-- Berlin is UTC+1 in December. Everything rolls back.
begin;
create extension if not exists pgtap with schema extensions;
select plan(10);

insert into auth.users (id, email) values
  ('aaaaaaaa-0000-0000-0000-00000000000a', 'berlin@test.local'),
  ('bbbbbbbb-0000-0000-0000-00000000000b', 'newyork@test.local'),
  ('cccccccc-0000-0000-0000-00000000000c', 'nopush@test.local');
insert into profiles (id) values
  ('aaaaaaaa-0000-0000-0000-00000000000a'),
  ('bbbbbbbb-0000-0000-0000-00000000000b'),
  ('cccccccc-0000-0000-0000-00000000000c')
on conflict (id) do nothing;

insert into push_subscriptions (user_id, endpoint, p256dh, auth) values
  ('aaaaaaaa-0000-0000-0000-00000000000a', 'https://push.example/a', 'k', 'a'),
  ('bbbbbbbb-0000-0000-0000-00000000000b', 'https://push.example/b', 'k', 'b');

insert into notification_preferences (user_id, reminder_enabled, reminder_time, timezone) values
  ('aaaaaaaa-0000-0000-0000-00000000000a', true, '18:00', 'Europe/Berlin'),
  ('bbbbbbbb-0000-0000-0000-00000000000b', true, '18:00', 'America/New_York'),
  ('cccccccc-0000-0000-0000-00000000000c', true, '18:00', 'Europe/Berlin');

create function pg_temp.targets(kind text, at timestamptz) returns setof uuid language sql as $$
  select user_id from notification_targets(kind, at) order by 1
$$;

-- Reminders
select results_eq(
  $$ select * from pg_temp.targets('reminder', '2026-12-01 17:05+00') $$,
  $$ values ('aaaaaaaa-0000-0000-0000-00000000000a'::uuid) $$,
  '18:00 reminder fires at 18:05 Berlin time (17:05 UTC)');
select is_empty(
  $$ select * from pg_temp.targets('reminder', '2026-12-01 18:05+00') $$,
  'and not at 18:05 UTC');
select results_eq(
  $$ select * from pg_temp.targets('reminder', '2026-12-01 23:10+00') $$,
  $$ values ('bbbbbbbb-0000-0000-0000-00000000000b'::uuid) $$,
  'New York user gets theirs at 18:10 local');

-- Trained shortly after local midnight (still the previous day in UTC)
insert into sessions (user_id, started_at, finished_at, duration_sec, rounds, station_count)
values ('aaaaaaaa-0000-0000-0000-00000000000a', '2026-11-30 23:30+00', '2026-12-01 00:00+00', 1800, 3, 1);
select is_empty(
  $$ select * from pg_temp.targets('reminder', '2026-12-01 17:05+00') $$,
  'no reminder after training at 00:30 local');
delete from sessions where user_id = 'aaaaaaaa-0000-0000-0000-00000000000a';

-- Weekly recap: Sunday 6 Dec 2026, 20:xx local
select results_eq(
  $$ select * from pg_temp.targets('recap', '2026-12-06 19:00+00') $$,
  $$ values ('aaaaaaaa-0000-0000-0000-00000000000a'::uuid) $$,
  'recap goes out Sunday 20:00 Berlin time');
select is_empty(
  $$ select * from pg_temp.targets('recap', '2026-12-05 19:00+00') $$,
  'no recap on Saturday');

-- Comeback: 10:xx local, nothing in 3 days
select results_eq(
  $$ select * from pg_temp.targets('comeback', '2026-12-01 09:00+00') $$,
  $$ values ('aaaaaaaa-0000-0000-0000-00000000000a'::uuid) $$,
  'comeback nudge at 10:00 Berlin time');
insert into sessions (user_id, started_at, finished_at, duration_sec, rounds, station_count)
values ('aaaaaaaa-0000-0000-0000-00000000000a', '2026-11-29 12:00+00', '2026-11-29 12:30+00', 1800, 3, 1);
select is_empty(
  $$ select * from pg_temp.targets('comeback', '2026-12-01 09:00+00') $$,
  'no comeback nudge after a recent session');

-- Timezone validation
update notification_preferences set timezone = 'Mars/Olympus' where user_id = 'aaaaaaaa-0000-0000-0000-00000000000a';
select is((select timezone from notification_preferences where user_id = 'aaaaaaaa-0000-0000-0000-00000000000a'),
  'Europe/Berlin', 'unknown timezone keeps the previous value');
update notification_preferences set timezone = 'Asia/Tokyo' where user_id = 'aaaaaaaa-0000-0000-0000-00000000000a';
select is((select timezone from notification_preferences where user_id = 'aaaaaaaa-0000-0000-0000-00000000000a'),
  'Asia/Tokyo', 'valid timezone is saved');

select * from finish();
rollback;
