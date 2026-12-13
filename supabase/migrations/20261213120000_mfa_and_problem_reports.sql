-- ============================================================================
-- health-platform · two-step sign-in, enforced; and problem reports for the
-- platform owner
--
-- 1. Two-step sign-in (TOTP, an authenticator app). Anyone may turn it on in
--    Settings; staff are urged to, since they see every patient's record.
--    Once an account has a verified authenticator, a password alone is not
--    enough: a session that has not also passed the code check (`aal1`) is
--    refused everything except reporting a crash. That holds for
--      - every API call (tables and RPCs), through PostgREST's pre-request
--        hook, which runs before each request;
--      - realtime and anything that reads a table directly, through a
--        restrictive policy on every public table;
--      - chart files in Storage, through a restrictive policy on its bucket.
--    An account with no authenticator is unaffected, as before.
--
--    Lost phone: the platform owner removes the factor with SQL, after
--    checking who is asking (see docs/onboarding.md):
--      delete from auth.mfa_factors
--       where user_id = (select id from auth.users where email = '…');
--
-- 2. Problem reports. The apps' crash reports (private.client_errors) could
--    only be read with SQL. Accounts listed in private.platform_operators can
--    now read the last weeks' reports in Settings → Reported problems, and
--    get a daily notice in the admin app when there are new ones. Who is an
--    operator is set with SQL only:
--      insert into private.platform_operators (profile_id)
--      select id from auth.users where email = '…';
-- ============================================================================

-- ── 1. Two-step sign-in ─────────────────────────────────────────────────────

-- True when this request's session is good enough for its account: either
-- it passed the authenticator check (aal2), or the account has no verified
-- authenticator to check against. Anonymous requests pass: they are
-- governed by the ordinary policies.
create or replace function private.mfa_satisfied()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select auth.uid() is null
      or coalesce(auth.jwt() ->> 'aal', 'aal1') = 'aal2'
      or not exists (select 1 from auth.mfa_factors f
                      where f.user_id = auth.uid() and f.status::text = 'verified');
$$;

revoke all on function private.mfa_satisfied() from public;
grant execute on function private.mfa_satisfied() to authenticated;

-- PostgREST's pre-request hook: runs before every API request. A raise
-- here refuses the request with the given HTTP status (PTxxx). In public
-- because anonymous requests run it too, and anon has no use of `private`;
-- calling it as an RPC does nothing more than this check.
create or replace function public.check_request()
returns void
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if private.mfa_satisfied() then
    return;
  end if;
  -- A crash on the code screen itself must still be reportable.
  if coalesce(current_setting('request.path', true), '') = '/rpc/report_client_error' then
    return;
  end if;
  raise sqlstate 'PT401' using
    message = 'Two-step sign-in needed',
    detail  = 'Enter the code from your authenticator app to continue.';
end;
$$;

revoke all on function public.check_request() from public;
grant execute on function public.check_request() to anon, authenticated;

-- The test cluster has no PostgREST and so no authenticator role.
do $$
begin
  if exists (select 1 from pg_roles where rolname = 'authenticator') then
    alter role authenticator set pgrst.db_pre_request = 'public.check_request';
    notify pgrst, 'reload config';
  end if;
end;
$$;

-- Every public table with RLS on: realtime reads through these policies
-- without passing PostgREST, so the pre-request hook alone would miss it.
-- A table added later is still covered for the API by the hook; add the
-- policy there too if realtime will read it.
do $$
declare
  t record;
begin
  for t in
    select c.relname
      from pg_class c
      join pg_namespace n on n.oid = c.relnamespace
     where n.nspname = 'public' and c.relkind in ('r', 'p') and c.relrowsecurity
  loop
    execute format(
      'create policy mfa_required on public.%I as restrictive for all to authenticated
         using ((select private.mfa_satisfied())) with check ((select private.mfa_satisfied()))',
      t.relname);
  end loop;
end;
$$;

create policy chart_files_mfa_required on storage.objects
  as restrictive for all to authenticated
  using (bucket_id <> 'chart-files' or (select private.mfa_satisfied()))
  with check (bucket_id <> 'chart-files' or (select private.mfa_satisfied()));

-- ── 2. Problem reports ──────────────────────────────────────────────────────

create table private.platform_operators (
  profile_id    uuid primary key references public.profiles (id) on delete cascade,
  -- The newest report this operator has looked at; newer ones count as new.
  seen_through  bigint not null default 0,
  added_at      timestamptz not null default now()
);

revoke all on private.platform_operators from public, anon, authenticated;

create or replace function public.is_platform_operator()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (select 1 from private.platform_operators where profile_id = auth.uid());
$$;

-- The last [p_days] days of crash reports (1–30, newest first, at most
-- 500), with the email of whoever was signed in. Operators only.
create or replace function public.recent_client_errors(p_days int default 7)
returns table (
  id          bigint,
  created_at  timestamptz,
  app         text,
  message     text,
  stack       text,
  path        text,
  release     text,
  user_agent  text,
  user_email  text,
  is_new      boolean
)
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_seen bigint;
begin
  select o.seen_through into v_seen from private.platform_operators o where o.profile_id = auth.uid();
  if not found then
    raise exception 'Only the platform operator can read problem reports' using errcode = '42501';
  end if;
  return query
    select e.id, e.created_at, e.app, e.message, e.stack, e.path, e.release, e.user_agent,
           u.email::text, e.id > v_seen
      from private.client_errors e
      left join auth.users u on u.id = e.user_id
     where e.created_at > now() - make_interval(days => greatest(1, least(coalesce(p_days, 7), 30)))
     order by e.id desc
     limit 500;
end;
$$;

-- How many reports are newer than the last one this operator saw. Zero for
-- everyone else, so any app may ask.
create or replace function public.new_client_error_count()
returns int
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select count(*)::int from private.client_errors e, private.platform_operators o
     where o.profile_id = auth.uid() and e.id > o.seen_through), 0);
$$;

-- Marks every report up to [p_through] as seen.
create or replace function public.mark_client_errors_seen(p_through bigint)
returns void
language sql
security definer
set search_path = ''
as $$
  update private.platform_operators
     set seen_through = greatest(seen_through, coalesce(p_through, 0))
   where profile_id = auth.uid();
$$;

revoke all on function public.is_platform_operator()          from public, anon;
revoke all on function public.recent_client_errors(int)       from public, anon;
revoke all on function public.new_client_error_count()        from public, anon;
revoke all on function public.mark_client_errors_seen(bigint) from public, anon;
grant execute on function public.is_platform_operator()          to authenticated;
grant execute on function public.recent_client_errors(int)       to authenticated;
grant execute on function public.new_client_error_count()        to authenticated;
grant execute on function public.mark_client_errors_seen(bigint) to authenticated;

-- Once a day: tells each operator, in the admin app, how many new reports
-- came in over the last day. Nothing when there are none.
create or replace function private.notify_problem_reports()
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  o record;
  n int;
begin
  for o in select profile_id, seen_through from private.platform_operators loop
    select count(*) into n from private.client_errors e
     where e.id > o.seen_through and e.created_at > now() - interval '1 day';
    if n > 0 then
      perform private.notify(
        o.profile_id, 'admin', null, 'problem_reports',
        'Problems reported in the apps',
        format('%s new in the last day. See Settings → Reported problems.', n),
        null);
    end if;
  end loop;
end;
$$;

do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    -- 00:00 UTC is 8 in the morning in Manila.
    perform cron.schedule('problem-report-digest', '0 0 * * *',
                          $q$select private.notify_problem_reports()$q$);
  end if;
end;
$$;
