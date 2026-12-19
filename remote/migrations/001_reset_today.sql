begin;

alter table public.commands
  drop constraint if exists commands_action_check,
  add constraint commands_action_check
    check (action in ('bonus_minutes','disable_limit_today','restore_limit','reset_today'));

commit;
