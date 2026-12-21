-- psql -X -d <empty disposable database> -f tests/test_remote.sql
-- Install pg_cron, preload it, and set cron.database_name to the test database.
\set ON_ERROR_STOP on
create role anon nologin;
create role authenticated nologin;
create schema auth;
create table auth.users (id uuid primary key);
create function auth.uid() returns uuid language sql stable as $$
  select current_setting('request.jwt.claim.sub', true)::uuid
$$;
grant usage on schema auth to authenticated;

\ir ../remote/supabase.sql
\ir ../remote/migrations/001_reset_today.sql
\ir ../remote/migrations/001_reset_today.sql
\ir ../remote/migrations/002_device_update_status.sql
\ir ../remote/migrations/002_device_update_status.sql
\ir ../remote/migrations/003_device_settings.sql
\ir ../remote/migrations/003_device_settings.sql
\ir ../remote/migrations/004_default_limits.sql
\ir ../remote/migrations/004_default_limits.sql
\ir ../remote/migrations/005_tick_retention.sql
\ir ../remote/migrations/005_tick_retention.sql
begin;
insert into auth.users values
  ('00000000-0000-0000-0000-000000000001'),
  ('00000000-0000-0000-0000-000000000002');
insert into public.devices values
  ('00000000-0000-0000-0000-000000000101', '00000000-0000-0000-0000-000000000001',
   'Test Mac', encode(extensions.digest(repeat('a',64),'sha256'),'hex')),
  ('00000000-0000-0000-0000-000000000102', '00000000-0000-0000-0000-000000000002',
   'Other Mac', encode(extensions.digest(repeat('b',64),'sha256'),'hex'));

set local role anon;
do $$
begin
  begin
    perform public.device_report_settings(repeat('c',64), true, 45, 90, '08:00', '20:30', 'roblox', 'player', 75);
    raise exception 'wrong device secret can report settings';
  exception when insufficient_privilege then null; end;
  begin
    perform settings from public.devices;
    raise exception 'anon can read settings';
  exception when insufficient_privilege then null; end;
  begin
    perform public.parent_set_default_limits('00000000-0000-0000-0000-000000000101', 0, 105);
    raise exception 'anon can set default limits';
  exception when insufficient_privilege then null; end;
  begin
    perform public.device_fetch_default_limits(repeat('c',64));
    raise exception 'wrong device secret can fetch default limits';
  exception when insufficient_privilege then null; end;
  begin
    perform * from public.device_ticks;
    raise exception 'anon can read ticks';
  exception when insufficient_privilege then null; end;
  begin
    perform public.device_fetch_commands(repeat('c',64));
    raise exception 'wrong device secret was accepted';
  exception when insufficient_privilege then null; end;
  begin
    perform public.device_report_update_status(repeat('c',64), 5, 1800000000);
    raise exception 'wrong device secret can report update status';
  exception when insufficient_privilege then null; end;
  begin
    perform installed_version from public.devices;
    raise exception 'anon can read installed versions';
  exception when insufficient_privilege then null; end;
  begin
    perform public.playcap_device(repeat('a',64));
    raise exception 'private auth helper is publicly callable';
  exception when insufficient_privilege then null; end;
  begin
    insert into public.commands (device_id,local_day,action,minutes)
      values ('00000000-0000-0000-0000-000000000101','2026-04-02','reset_today',0);
    raise exception 'anon can queue a reset';
  exception when insufficient_privilege then null; end;
end;
$$;

select public.device_report_settings(repeat('a',64), false, 45, 90, '08:00', '20:30', 'roblox,Chess', 'player', 75);
select public.device_report_update_status(repeat('a',64), 5, null);
select public.device_report_update_status(repeat('a',64), 5, 1800000000);
select public.device_report_update_status(repeat('a',64), 6, null);
select public.device_push_ticks(repeat('a',64), '[
  {"source_id":"1-1-0","sampled_at":"2026-04-02T11:01:00-07:00","local_day":"2026-04-02",
   "utc_offset_min":-420,"front_app":"Roblox","idle_sec":9,"charged_sec":30,
   "rule":"recent-input","ended":"none","used_sec":60,"limit_sec":3600,"limit_off":false,"status":"playing"}]');
select public.device_push_ticks(repeat('a',64), '[
  {"source_id":"1-1-0","sampled_at":"2026-04-02T11:01:00-07:00","local_day":"2026-04-02",
   "utc_offset_min":-420,"front_app":"Roblox","idle_sec":9,"charged_sec":30,
   "rule":"recent-input","ended":"none","used_sec":900,"limit_sec":3600,"limit_off":false,"status":"playing"},
  {"source_id":"1-1-1","sampled_at":"2026-04-02T11:00:30-07:00","local_day":"2026-04-02",
   "utc_offset_min":-420,"front_app":"Roblox","idle_sec":9,"charged_sec":30,
   "rule":"recent-input","ended":"none","used_sec":30,"limit_sec":3600,"limit_off":false,"status":"playing"}]');

set local role authenticated;
set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000002';
do $$
begin
  if (select count(id) from public.devices) <> 1 or exists (select from public.device_ticks)
    or exists (select from public.daily_summaries) then raise exception 'cross-parent data leak'; end if;
  if exists (select from public.devices where installed_version is not null or last_update_check is not null)
    then raise exception 'update status leaked to another parent or updated another device'; end if;
  if exists (select from public.devices where settings is not null)
    then raise exception 'settings leaked to another parent or updated another device'; end if;
  begin
    perform public.parent_set_default_limits('00000000-0000-0000-0000-000000000101', 0, 105);
    raise exception 'cross-parent default limits allowed';
  exception when insufficient_privilege then null; end;
  begin
    insert into public.commands (device_id,local_day,action,minutes)
      values ('00000000-0000-0000-0000-000000000101','2026-04-02','bonus_minutes',30);
    raise exception 'cross-parent command allowed';
  exception when insufficient_privilege then null; end;
end;
$$;

set local request.jwt.claim.sub = '00000000-0000-0000-0000-000000000001';
do $$
begin
  if (select count(*) from public.device_ticks) <> 2
    or (select used_sec from public.daily_summaries) is distinct from 60
    then raise exception 'tick deduplication or daily summary failed'; end if;
  if not exists (select from public.devices where installed_version = 6 and last_update_check = to_timestamp(1800000000))
    then raise exception 'reporting a new version without a stamp did not preserve check history'; end if;
  if not exists (select from public.devices where settings =
      '{"enabled":false,"weekday_limit_min":45,"weekend_limit_min":90,"allowed_start":"08:00",
        "allowed_end":"20:30","targets":"roblox,Chess","target_user":"player","input_idle_sec":75}'::jsonb)
    then raise exception 'owner cannot read reported settings'; end if;
  begin
    perform public.parent_set_default_limits('00000000-0000-0000-0000-000000000101', 0, 1441);
    raise exception 'invalid default limits accepted';
  exception when invalid_parameter_value then null; end;
  begin
    perform secret_hash from public.devices;
    raise exception 'parent can read secret hash';
  exception when insufficient_privilege then null; end;
  begin
    insert into public.commands (device_id,local_day,action,minutes)
      values ('00000000-0000-0000-0000-000000000101','2026-04-02','bonus_minutes',900);
    raise exception 'invalid amount allowed';
  exception when check_violation then null; end;
end;
$$;

select public.parent_set_default_limits('00000000-0000-0000-0000-000000000101', 5, 100)->>'id' as old_limits_id \gset
select public.parent_set_default_limits('00000000-0000-0000-0000-000000000101', 0, 105)->>'id' as new_limits_id \gset
set local role anon;
select public.device_ack_default_limits(repeat('a',64), :'old_limits_id');
select public.device_ack_default_limits(repeat('b',64), :'new_limits_id');
do $$
begin
  if public.device_fetch_default_limits(repeat('a',64)) - 'id'
      is distinct from '{"weekday_limit_min":0,"weekend_limit_min":105}'::jsonb
    or public.device_fetch_default_limits(repeat('b',64)) is not null
    then raise exception 'default limits lost, misrouted or ignored'; end if;
end;
$$;
set local role authenticated;
do $$
begin
  if (select pending_default_limits from public.devices) - 'id'
      is distinct from '{"weekday_limit_min":0,"weekend_limit_min":105}'::jsonb
    then raise exception 'parent cannot see pending defaults'; end if;
end;
$$;
set local role anon;
select public.device_ack_default_limits(repeat('a',64), :'new_limits_id');
do $$
begin
  if public.device_fetch_default_limits(repeat('a',64)) is not null
    then raise exception 'acknowledged defaults are still pending'; end if;
end;
$$;
set local role authenticated;

insert into public.commands (device_id,local_day,action,minutes)
  values ('00000000-0000-0000-0000-000000000101','2026-04-02','bonus_minutes',30) returning id \gset
set local role anon;
select public.device_ack_command(repeat('b',64), :'id', 'applied');
do $$
begin
  if public.device_fetch_commands(repeat('a',64))->0->>'action' is distinct from 'bonus_minutes'
    or public.device_fetch_commands(repeat('b',64)) <> '[]'::jsonb
    then raise exception 'device isolation or command fetch failed'; end if;
end;
$$;
select public.device_ack_command(repeat('a',64), :'id', 'applied');

set local role authenticated;
do $$
begin
  if (select result from public.commands) is distinct from 'applied' then raise exception 'missing receipt'; end if;
  begin
    update public.commands set result = 'invalid';
    raise exception 'parent can forge command receipts';
  exception when insufficient_privilege then null; end;
end;
$$;

-- A later UTC sample can have an earlier local date after moving west.
set local role anon;
select public.device_push_ticks(repeat('a',64), '[
  {"source_id":"1-1-2","sampled_at":"2026-04-03T00:05:00+02:00","local_day":"2026-04-03",
   "utc_offset_min":120,"front_app":"Roblox","idle_sec":9,"charged_sec":30,
   "rule":"recent-input","ended":"none","used_sec":30,"limit_sec":3600,"limit_off":false,"status":"playing"},
  {"source_id":"1-1-3","sampled_at":"2026-04-02T15:10:00-07:00","local_day":"2026-04-02",
   "utc_offset_min":-420,"front_app":"Roblox","idle_sec":9,"charged_sec":30,
   "rule":"recent-input","ended":"none","used_sec":90,"limit_sec":3600,"limit_off":false,"status":"playing"}]');
set local role authenticated;
insert into public.commands (device_id,local_day,action,minutes)
  values ('00000000-0000-0000-0000-000000000101','2026-04-02','bonus_minutes',30);
insert into public.commands (device_id,local_day,action,minutes)
  values ('00000000-0000-0000-0000-000000000101','2026-04-02','reset_today',0);
do $$
begin
  begin
    insert into public.commands (device_id,local_day,action,minutes)
      values ('00000000-0000-0000-0000-000000000101','2026-04-03','bonus_minutes',30);
    raise exception 'old time zone date still accepts commands';
  exception when insufficient_privilege then null; end;
  begin
    insert into public.commands (device_id,local_day,action,minutes)
      values ('00000000-0000-0000-0000-000000000101','2026-04-03','reset_today',0);
    raise exception 'old local day still accepts reset';
  exception when insufficient_privilege then null; end;
end;
$$;
reset role;
insert into public.device_ticks
  (device_id, source_id, sampled_at, local_day, utc_offset_min, front_app,
   charged_sec, rule, ended, used_sec, limit_sec, limit_off, status)
select '00000000-0000-0000-0000-000000000102', source_id, now() - age,
  (now() - age)::date, 0, 'Roblox', 0, 'recent-input', 'none', 0, 3600, false, 'idle'
from (values ('2-1-1', interval '30 days 1 second'), ('2-1-2', interval '30 days'),
  ('2-1-3', interval '29 days')) as ticks(source_id, age);

do $$
declare
  expired bigint;
  deleted bigint;
  summaries jsonb;
begin
  if (select count(*) from cron.job where jobname = 'playcap-prune-device-ticks') <> 1
    or not exists (select from cron.job where jobname = 'playcap-prune-device-ticks'
      and active and schedule = '17 3 * * *' and command = 'select public.prune_device_ticks();')
    then raise exception 'tick retention job missing, incorrect, or duplicated'; end if;
  if has_function_privilege('anon', 'public.prune_device_ticks(interval)', 'execute')
    or has_function_privilege('authenticated', 'public.prune_device_ticks(interval)', 'execute')
    then raise exception 'client can execute tick retention'; end if;
  select count(*) into expired from public.device_ticks where sampled_at < now() - interval '30 days';
  select jsonb_agg(s order by device_id, local_day) into summaries from public.daily_summaries s;
  deleted := public.prune_device_ticks();
  if deleted <> expired
    or exists (select from public.device_ticks where sampled_at < now() - interval '30 days')
    then raise exception 'expired ticks were not pruned'; end if;
  if (select count(*) from public.device_ticks
      where device_id = '00000000-0000-0000-0000-000000000102'
        and source_id in ('2-1-2', '2-1-3')) <> 2
    then raise exception 'tick retention removed unexpired ticks'; end if;
  if (select jsonb_agg(s order by device_id, local_day) from public.daily_summaries s)
      is distinct from summaries
    then raise exception 'tick retention changed daily summaries'; end if;
end;
$$;
rollback;
\echo PASS: Supabase schema, tick replay, parent RLS, device RPC isolation, timezone rollback, reset authorization and update status
\echo PASS: scheduled, idempotent tick retention preserves recent ticks and daily summaries
