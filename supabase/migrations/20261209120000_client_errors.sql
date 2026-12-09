-- ============================================================================
-- health-platform · client errors: what broke in the apps, and where
--
-- When a screen crashes or a promise fails nobody caught, the apps send a
-- short report here through `report_client_error`. Kept in our own database
-- rather than sent to an error-tracking service, because a message can carry
-- a patient's name (a constraint error quotes the row) and the clinics'
-- patients never agreed to a third party seeing that.
--
-- What is stored: which app, the message and stack (trimmed), the page path
-- (no query string: it can hold sign-in codes), the build, the browser, and
-- who was signed in. Nothing else about the screen.
--
-- Who reads it: nobody through the API. The table lives in `private`, which
-- the API does not expose; the platform owner reads it with SQL:
--
--   select created_at, app, message, path, user_id
--   from private.client_errors order by id desc limit 50;
--
-- Anyone may report, signed in or not — the sign-in screen can break too —
-- so the function caps what one call can store and how much all callers
-- together can store in an hour, and a nightly job keeps 30 days.
-- ============================================================================

create table private.client_errors (
  id          bigint generated always as identity primary key,
  app         text not null,
  message     text not null,
  stack       text,
  path        text,
  release     text,
  user_agent  text,
  -- Null when nobody was signed in. No foreign key: a deleted account's
  -- reports still say something happened.
  user_id     uuid,
  created_at  timestamptz not null default now()
);

create index client_errors_created_idx on private.client_errors (created_at desc);

revoke all on private.client_errors from public, anon, authenticated;

create or replace function public.report_client_error(
  p_app      text,
  p_message  text,
  p_stack    text default null,
  p_path     text default null,
  p_release  text default null,
  p_user_agent text default null
) returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if p_app is null or p_app not in ('patient', 'doctor', 'assistant', 'admin') then
    return;
  end if;
  if coalesce(btrim(p_message), '') = '' then
    return;
  end if;
  -- A flood (a crash loop, or someone scripting this) stops being stored
  -- rather than filling the database. Errors past the cap are lost; the
  -- first few hundred in the hour say what is wrong.
  if (select count(*) from private.client_errors
      where created_at > now() - interval '1 hour') >= 500 then
    return;
  end if;
  insert into private.client_errors (app, message, stack, path, release, user_agent, user_id)
  values (
    p_app,
    left(p_message, 1000),
    left(p_stack, 4000),
    -- The path only: drop any query string or fragment a caller left on.
    left(split_part(split_part(p_path, '?', 1), '#', 1), 300),
    left(p_release, 60),
    left(p_user_agent, 300),
    auth.uid()
  );
end;
$$;

revoke all on function public.report_client_error(text, text, text, text, text, text) from public;
grant execute on function public.report_client_error(text, text, text, text, text, text) to anon, authenticated;

do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    perform cron.schedule('prune-client-errors', '23 3 * * *',
                          $q$delete from private.client_errors
                              where created_at < now() - interval '30 days'$q$);
  end if;
end;
$$;
