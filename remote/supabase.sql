begin;

create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;

create table public.devices (
  id uuid primary key default gen_random_uuid(),
  owner_id uuid not null references auth.users(id) on delete cascade,
  name text not null,
  secret_hash text not null unique,
  installed_version bigint,
  last_update_check timestamptz,
  settings jsonb
);

create table public.device_ticks (
  device_id uuid not null references public.devices(id) on delete cascade,
  source_id text not null check (source_id ~ '^[0-9-]{1,100}$'),
  sampled_at timestamptz not null,
  local_day date not null,
  utc_offset_min integer not null check (utc_offset_min between -840 and 840),
  front_app text not null check (length(front_app) <= 255),
  idle_sec integer check (idle_sec >= 0),
  charged_sec integer not null check (charged_sec between 0 and 300),
  rule text not null check (rule ~ '^[a-z-]{1,40}$'),
  ended text not null check (ended in ('none', 'daily-limit', 'curfew')),
  used_sec integer not null check (used_sec >= 0),
  limit_sec integer not null check (limit_sec >= 0),
  limit_off boolean not null,
  status text not null check (status in ('idle','playing','blocked','curfew','limit-off','disabled')),
  primary key (device_id, source_id)
);
create index device_ticks_timeline on public.device_ticks(device_id, local_day, sampled_at desc, source_id desc);

create table public.daily_summaries (
  device_id uuid not null references public.devices(id) on delete cascade,
  local_day date not null,
  sampled_at timestamptz not null,
  utc_offset_min integer not null,
  used_sec integer not null,
  limit_sec integer not null,
  limit_off boolean not null,
  status text not null,
  primary key (device_id, local_day)
);

create table public.commands (
  id uuid primary key default gen_random_uuid(),
  sequence bigint generated always as identity unique,
  device_id uuid not null references public.devices(id) on delete cascade,
  local_day date not null,
  action text not null constraint commands_action_check
    check (action in ('bonus_minutes','disable_limit_today','restore_limit','reset_today')),
  minutes integer not null default 0,
  created_at timestamptz not null default now(),
  acked_at timestamptz,
  result text check (result in ('applied','expired','invalid')),
  check ((action = 'bonus_minutes' and minutes in (15, 30, 60)) or
         (action <> 'bonus_minutes' and minutes = 0))
);
create index commands_pending on public.commands(device_id, sequence) where acked_at is null;

alter table public.devices enable row level security;
alter table public.device_ticks enable row level security;
alter table public.daily_summaries enable row level security;
alter table public.commands enable row level security;

revoke all on public.devices, public.device_ticks, public.daily_summaries, public.commands
  from public, anon, authenticated;
grant select (id, name, owner_id) on public.devices to authenticated;
grant select (installed_version, last_update_check) on public.devices to authenticated;
grant select (settings) on public.devices to authenticated;
grant select on public.device_ticks, public.daily_summaries, public.commands to authenticated;
grant insert (device_id, local_day, action, minutes) on public.commands to authenticated;
create policy own_devices on public.devices for select to authenticated
  using (owner_id = (select auth.uid()));
create policy own_ticks on public.device_ticks for select to authenticated
  using (exists (select 1 from public.devices d where d.id = device_id));
create policy own_summaries on public.daily_summaries for select to authenticated
  using (exists (select 1 from public.devices d where d.id = device_id));
create policy own_commands on public.commands for select to authenticated
  using (exists (select 1 from public.devices d where d.id = device_id));
create policy queue_own_commands on public.commands for insert to authenticated
  with check (local_day = (select s.local_day from public.daily_summaries s
                           where s.device_id = commands.device_id
                           order by s.sampled_at desc, s.local_day desc limit 1));

create function public.playcap_device(p_secret text) returns uuid
language plpgsql security definer set search_path = '' as $$
declare
  device uuid;
begin
  if p_secret is not null and p_secret ~ '^[0-9a-f]{64}$' then
    select d.id into device from public.devices d
      where d.secret_hash = encode(extensions.digest(p_secret, 'sha256'), 'hex');
  end if;
  if device is null then
    raise insufficient_privilege using message = 'Invalid PlayCap device credentials';
  end if;
  return device;
end;
$$;
revoke all on function public.playcap_device(text) from public, anon, authenticated;

create or replace function public.device_report_update_status(
  device_secret text, installed_version bigint, last_update_check_epoch bigint
) returns void
language sql security definer set search_path = '' as $$
  update public.devices d
  set installed_version = $2, last_update_check = coalesce(to_timestamp($3), d.last_update_check)
  where d.id = public.playcap_device($1)
    and (d.installed_version is distinct from $2
      or ($3 is not null and d.last_update_check is distinct from to_timestamp($3)));
$$;
revoke all on function public.device_report_update_status(text,bigint,bigint) from public, anon, authenticated;
grant execute on function public.device_report_update_status(text,bigint,bigint) to anon;

create or replace function public.device_report_settings(
  device_secret text, enabled boolean, weekday_limit_min bigint, weekend_limit_min bigint,
  allowed_start text, allowed_end text, targets text, target_user text, input_idle_sec integer
) returns void
language sql security definer set search_path = '' as $$
  with report as (
    select public.playcap_device($1) as id, jsonb_build_object(
      'enabled', $2, 'weekday_limit_min', $3, 'weekend_limit_min', $4,
      'allowed_start', $5, 'allowed_end', $6, 'targets', $7,
      'target_user', $8, 'input_idle_sec', $9
    ) as settings
  )
  update public.devices d set settings = report.settings
  from report where d.id = report.id and d.settings is distinct from report.settings;
$$;
revoke all on function public.device_report_settings(text,boolean,bigint,bigint,text,text,text,text,integer)
  from public, anon, authenticated;
grant execute on function public.device_report_settings(text,boolean,bigint,bigint,text,text,text,text,integer)
  to anon;

create function public.device_push_ticks(device_secret text, rows jsonb) returns void
language plpgsql security definer set search_path = '' as $$
declare
  device uuid := public.playcap_device(device_secret);
begin
  if jsonb_array_length(rows) not between 1 and 250 then
    raise invalid_parameter_value using message = 'Invalid PlayCap batch size';
  end if;
  with inserted as (
    insert into public.device_ticks
      select device, t.* from jsonb_to_recordset(rows) as t(
        source_id text, sampled_at timestamptz, local_day date, utc_offset_min integer, front_app text,
        idle_sec integer, charged_sec integer, rule text, ended text,
        used_sec integer, limit_sec integer, limit_off boolean, status text)
      on conflict (device_id, source_id) do nothing
      returning *
  )
  insert into public.daily_summaries as s
    (device_id, local_day, sampled_at, utc_offset_min, used_sec, limit_sec, limit_off, status)
    select distinct on (local_day)
      device_id, local_day, sampled_at, utc_offset_min, used_sec, limit_sec, limit_off, status
      from inserted order by local_day, sampled_at desc, source_id desc
  on conflict (device_id, local_day) do update
    set sampled_at = excluded.sampled_at, utc_offset_min = excluded.utc_offset_min,
        used_sec = excluded.used_sec, limit_sec = excluded.limit_sec, limit_off = excluded.limit_off,
        status = excluded.status
    where s.sampled_at <= excluded.sampled_at;
end;
$$;

create function public.device_fetch_commands(device_secret text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare
  device uuid := public.playcap_device(device_secret);
begin
  return coalesce((
    select jsonb_build_array(jsonb_build_object('id', id, 'local_day', local_day,
      'action', action, 'minutes', minutes))
    from public.commands where device_id = device and acked_at is null
    order by sequence limit 1
  ), '[]'::jsonb);
end;
$$;

create function public.device_ack_command(device_secret text, command_id uuid, outcome text) returns void
language plpgsql security definer set search_path = '' as $$
declare
  device uuid := public.playcap_device(device_secret);
begin
  if outcome is null or outcome not in ('applied','expired','invalid') then
    raise invalid_parameter_value using message = 'Invalid PlayCap command outcome';
  end if;
  update public.commands set acked_at = now(), result = outcome
    where id = command_id and device_id = device and acked_at is null;
end;
$$;

revoke all on function public.device_push_ticks(text,jsonb), public.device_fetch_commands(text),
  public.device_ack_command(text,uuid,text) from public, anon, authenticated;
grant execute on function public.device_push_ticks(text,jsonb), public.device_fetch_commands(text),
  public.device_ack_command(text,uuid,text) to anon;

alter table public.devices add column if not exists pending_default_limits jsonb;
grant select (pending_default_limits) on public.devices to authenticated;

create or replace function public.parent_set_default_limits(
  device_id uuid, weekday_limit_min integer, weekend_limit_min integer
) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare request jsonb;
begin
  if $2 is null or $3 is null or $2 not between 0 and 1440 or $3 not between 0 and 1440 then
    raise invalid_parameter_value using message = 'Default limits must be between 0 and 1440 minutes';
  end if;
  update public.devices set pending_default_limits = jsonb_build_object(
    'id', gen_random_uuid(), 'weekday_limit_min', $2, 'weekend_limit_min', $3
  ) where id = $1 and owner_id = (select auth.uid())
  returning pending_default_limits into request;
  if not found then
    raise insufficient_privilege using message = 'Device not owned by this parent';
  end if;
  return request;
end;
$$;

create or replace function public.device_fetch_default_limits(device_secret text) returns jsonb
language sql security definer set search_path = '' as $$
  select pending_default_limits from public.devices where id = public.playcap_device($1);
$$;

create or replace function public.device_ack_default_limits(device_secret text, request_id uuid) returns void
language sql security definer set search_path = '' as $$
  update public.devices set pending_default_limits = null
    where id = public.playcap_device($1) and pending_default_limits->>'id' = $2::text;
$$;

revoke all on function public.parent_set_default_limits(uuid,integer,integer),
  public.device_fetch_default_limits(text), public.device_ack_default_limits(text,uuid)
  from public, anon, authenticated;
grant execute on function public.parent_set_default_limits(uuid,integer,integer) to authenticated;
grant execute on function public.device_fetch_default_limits(text), public.device_ack_default_limits(text,uuid) to anon;

create extension if not exists pg_cron;

create index if not exists device_ticks_sampled_at on public.device_ticks(sampled_at);

create or replace function public.prune_device_ticks(retain interval default interval '30 days')
returns bigint
language plpgsql security definer set search_path = '' as $$
declare
  deleted bigint;
begin
  delete from public.device_ticks where sampled_at < now() - retain;
  get diagnostics deleted = row_count;
  return deleted;
end;
$$;
revoke all on function public.prune_device_ticks(interval) from public, anon, authenticated;

select cron.schedule('playcap-prune-device-ticks', '17 3 * * *', 'select public.prune_device_ticks();');

commit;
