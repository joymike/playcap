begin;

alter table public.devices add column if not exists settings jsonb;
grant select (settings) on public.devices to authenticated;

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

commit;
