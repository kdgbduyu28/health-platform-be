-- ============================================================================
-- health-platform · record views: who opened which patient's record, and when
--
-- The audit log (20261005120100) says who CHANGED a record. This says who
-- LOOKED: RA 10173 asks a clinic to be able to answer "who has seen my
-- records?", and browsing charts with no reason to leaves no change behind.
--
-- What is logged: a member of staff opening a patient's page, or a visit
-- that shows the patient's chart. One row per person per chart per 15
-- minutes, so moving between a patient's tabs is one view, not twenty.
-- Patients opening their own record are not logged. Exports are already on
-- record in data_exports.
--
-- Its limit: Postgres has no trigger on SELECT, so the apps report the view
-- by calling log_record_view. It covers everyone using the apps as they are;
-- a member of staff calling the API by hand could read without reporting.
--
-- A table of its own rather than a 'view' action in audit_log: views far
-- outnumber changes and would bury them, and an app loaded before this
-- shipped would show an action it does not know as "removed".
--
-- Who reads it: the clinic's admins, as for the audit log. Nobody writes it
-- except through the function, and nobody can edit or delete it.
-- ============================================================================

create table public.record_views (
  id          bigint generated always as identity primary key,
  -- No foreign keys, like audit_log: the log outlives what it describes.
  clinic_id   uuid not null,
  patient_id  uuid not null,
  actor_id    uuid not null,
  -- As they were at the time; a later rename or removal does not rewrite it.
  actor_name  text,
  actor_role  text,
  -- Where it was opened: the patient's page, or one of their visits.
  source      text not null
    constraint record_views_source_valid check (source in ('chart', 'visit')),
  created_at  timestamptz not null default now()
);

create index record_views_clinic_idx  on public.record_views (clinic_id, id desc);
create index record_views_patient_idx on public.record_views (patient_id, id desc);
-- For the 15-minute check on every call.
create index record_views_recent_idx  on public.record_views (actor_id, patient_id, created_at desc);

alter table public.record_views enable row level security;

create policy record_views_select_admin on public.record_views
  for select to authenticated
  using (private.is_clinic_admin(clinic_id));

create policy mfa_required on public.record_views
  as restrictive for all to authenticated
  using ((select private.mfa_satisfied()))
  with check ((select private.mfa_satisfied()));

revoke all on public.record_views from public, anon, authenticated;
grant select on public.record_views to authenticated;

-- What the apps read: the view with the patient's name beside it, null once
-- the chart is gone. security_invoker, so the policies above still decide.
create view public.record_view_entries
with (security_invoker = true) as
  select v.*, pe.full_name as patient_name
    from public.record_views v
    left join public.patients pt on pt.id = v.patient_id
    left join public.persons pe on pe.id = pt.person_id;

revoke all on public.record_view_entries from public, anon, authenticated;
grant select on public.record_view_entries to authenticated;

-- Called by the apps when a record is opened. Says nothing back and never
-- raises for a chart the caller does not work with: a failed log line must
-- not stop a doctor reading a chart, and must not confirm a chart exists.
create or replace function public.log_record_view(p_patient_id uuid, p_source text default 'chart')
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_actor  uuid := auth.uid();
  v_clinic uuid;
begin
  if v_actor is null or p_source is null or p_source not in ('chart', 'visit') then
    return;
  end if;
  select pt.clinic_id into v_clinic from public.patients pt where pt.id = p_patient_id;
  if v_clinic is null or not private.is_clinic_staff(v_clinic) then
    return;
  end if;

  if exists (select 1 from public.record_views v
              where v.actor_id = v_actor and v.patient_id = p_patient_id
                and v.created_at > now() - interval '15 minutes') then
    return;
  end if;

  insert into public.record_views (clinic_id, patient_id, actor_id, actor_name, actor_role, source)
  values (
    v_clinic, p_patient_id, v_actor,
    (select pr.full_name from public.profiles pr where pr.id = v_actor),
    (select m.role::text from public.clinic_memberships m
      where m.profile_id = v_actor and m.clinic_id = v_clinic),
    p_source);
end;
$$;

revoke all on function public.log_record_view(uuid, text) from public, anon;
grant execute on function public.log_record_view(uuid, text) to authenticated;
