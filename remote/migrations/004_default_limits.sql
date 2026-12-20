begin;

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

commit;
