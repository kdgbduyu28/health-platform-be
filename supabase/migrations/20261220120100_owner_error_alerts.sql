-- ============================================================================
-- health-platform · error alerts that reach the owner outside the apps
--
-- Crash reports (20261209120000) reach the operator as a daily notice in the
-- admin app, which is no help when the admin app is what broke. The workflow
-- .github/workflows/app-alerts.yml reads the two functions below and opens a
-- GitHub issue, which GitHub emails to the owner.
--
-- That repository is PUBLIC, so only counts per app leave the database: a
-- message can quote a patient's name.
--
-- Reading and marking are separate so that nothing is lost: reports are
-- marked as alerted only once the issue exists. If marking then fails, the
-- worst case is the same alert twice.
-- ============================================================================

create table private.owner_alert_state (
  only_row         boolean primary key default true check (only_row),
  alerted_through  bigint not null default 0,
  alerted_at       timestamptz
);

-- Start from today: old reports are not news.
insert into private.owner_alert_state (alerted_through)
select coalesce(max(id), 0) from private.client_errors;

revoke all on private.owner_alert_state from public, anon, authenticated;

-- {"through": 123, "total": 4, "apps": {"admin": 3, "patient": 1}}
create or replace function private.pending_error_alert()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  with fresh as (
    select e.id, e.app from private.client_errors e
     where e.id > (select s.alerted_through from private.owner_alert_state s)
  )
  select jsonb_build_object(
    'through', coalesce((select max(id) from fresh), 0),
    'total', (select count(*) from fresh),
    'apps', coalesce((select jsonb_object_agg(a.app, a.n)
                        from (select app, count(*) as n from fresh group by app) a), '{}'::jsonb));
$$;

create or replace function private.mark_error_alert(p_through bigint)
returns void
language sql
security definer
set search_path = ''
as $$
  update private.owner_alert_state
     set alerted_through = greatest(alerted_through, coalesce(p_through, 0)),
         alerted_at = now();
$$;

-- The workflow connects as the database owner; no app account may call these.
revoke all on function private.pending_error_alert()     from public, anon, authenticated;
revoke all on function private.mark_error_alert(bigint)  from public, anon, authenticated;
