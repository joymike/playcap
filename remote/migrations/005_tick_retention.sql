begin;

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
