begin;

alter table public.devices
  add column if not exists installed_version bigint,
  add column if not exists last_update_check timestamptz;

grant select (installed_version, last_update_check) on public.devices to authenticated;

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

commit;
