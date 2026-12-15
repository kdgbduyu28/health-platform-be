-- ============================================================================
-- health-platform · a clinic can require two-step sign-in of its staff; and
-- patients' privacy requests (RA 10173)
--
-- 1. clinics.require_staff_mfa. Switched on by the clinic's admin, it makes
--    two-step sign-in compulsory for everyone on the clinic's staff: until
--    they have set up an authenticator and used it, the database refuses
--    them (private.mfa_satisfied, through the pre-request hook and the
--    restrictive policies of 20261213120000). Setting up the authenticator
--    goes through Supabase Auth, which the hook does not touch, and the apps
--    learn what is asked of them from my_mfa_requirement(), which the hook
--    lets through.
--
-- 2. Privacy requests. The Data Privacy Act gives patients the right to a
--    copy of their data and to ask for it to be erased. From Settings a
--    patient can:
--      - download everything the platform holds that they can already see
--        (export_my_data, run under their own row-level security, so it
--        never reveals more than the apps do), and
--      - ask for their account and data to be deleted, which files a
--        request the clinic's admins see and resolve. The clinic decides:
--        medical records may have to be kept by law, so this is a request,
--        not a button that erases.
--    Every request, downloads included, is kept as a record that it was
--    handled.
-- ============================================================================

-- ── 1. Two-step sign-in, by clinic ──────────────────────────────────────────

alter table public.clinics
  add column require_staff_mfa boolean not null default false;

grant update (require_staff_mfa) on public.clinics to authenticated;

-- Whether this account's clinics oblige it to use two-step sign-in.
create or replace function private.mfa_required_by_clinic()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select exists (
    select 1
      from public.clinic_memberships m
      join public.clinics c on c.id = m.clinic_id
     where m.profile_id = auth.uid() and c.require_staff_mfa);
$$;

-- Now also false for staff of a clinic that requires two-step sign-in, until
-- their session has passed it — even with no authenticator yet.
create or replace function private.mfa_satisfied()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select auth.uid() is null
      or coalesce(auth.jwt() ->> 'aal', 'aal1') = 'aal2'
      or (not exists (select 1 from auth.mfa_factors f
                       where f.user_id = auth.uid() and f.status::text = 'verified')
          and not private.mfa_required_by_clinic());
$$;

-- What the apps need to know to send someone to the right screen.
create or replace function public.my_mfa_requirement()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'required_by_clinic', private.mfa_required_by_clinic(),
    'satisfied',          private.mfa_satisfied());
$$;

revoke all on function public.my_mfa_requirement() from public, anon;
grant execute on function public.my_mfa_requirement() to authenticated;
revoke all on function private.mfa_required_by_clinic() from public;
grant execute on function private.mfa_required_by_clinic() to authenticated;

-- As before, now letting my_mfa_requirement through too.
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
  if coalesce(current_setting('request.path', true), '') in
       ('/rpc/report_client_error', '/rpc/my_mfa_requirement') then
    return;
  end if;
  raise sqlstate 'PT401' using
    message = 'Two-step sign-in needed',
    detail  = 'Enter the code from your authenticator app to continue.';
end;
$$;

-- ── 2. Privacy requests ─────────────────────────────────────────────────────

create table public.privacy_requests (
  id               uuid primary key default gen_random_uuid(),
  profile_id       uuid references public.profiles (id) on delete set null,
  person_id        uuid references public.persons (id) on delete set null,
  -- Who asked, as they were then: the account may be gone by the time the
  -- request is looked back on.
  requester_name   text not null,
  requester_email  text,
  kind             text not null check (kind in ('export', 'delete')),
  details          text check (length(details) <= 2000),
  status           text not null default 'open' check (status in ('open', 'done', 'declined')),
  resolution_note  text check (length(resolution_note) <= 2000),
  resolved_by      uuid references public.profiles (id) on delete set null,
  created_at       timestamptz not null default now(),
  resolved_at      timestamptz
);

create index privacy_requests_person_idx on public.privacy_requests (person_id, created_at desc);

alter table public.privacy_requests enable row level security;

-- The patient sees their own; a clinic's admins see requests from anyone
-- with a chart at their clinic.
create or replace function private.privacy_request_visible(p_person uuid, p_profile uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select p_profile = auth.uid()
      or exists (select 1 from public.patients pt
                  where pt.person_id = p_person and private.is_clinic_admin(pt.clinic_id));
$$;

grant execute on function private.privacy_request_visible(uuid, uuid) to authenticated;

create policy privacy_requests_select on public.privacy_requests
  for select to authenticated
  using (private.privacy_request_visible(person_id, profile_id));

create policy mfa_required on public.privacy_requests
  as restrictive for all to authenticated
  using ((select private.mfa_satisfied())) with check ((select private.mfa_satisfied()));

revoke insert, update, delete on public.privacy_requests from anon, authenticated;

-- Files a request from the signed-in patient; tells the admins of every
-- clinic holding their chart when it is a deletion. Returns the request.
create or replace function public.file_privacy_request(p_kind text, p_details text default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_person public.persons;
  v_email  text;
  v_id     uuid;
  r        record;
begin
  if auth.uid() is null then
    raise exception 'Sign in first.' using errcode = '42501';
  end if;
  if p_kind not in ('export', 'delete') then
    raise exception 'Unknown request.' using errcode = 'P0001';
  end if;
  select * into v_person from public.persons where profile_id = auth.uid();
  select email into v_email from auth.users where id = auth.uid();
  if p_kind = 'delete' and exists (
    select 1 from public.privacy_requests
     where profile_id = auth.uid() and kind = 'delete' and status = 'open') then
    raise exception 'Your request to delete your account is already with the clinic.' using errcode = 'P0001';
  end if;

  insert into public.privacy_requests
    (profile_id, person_id, requester_name, requester_email, kind, details, status, resolved_at)
  values
    (auth.uid(), v_person.id, coalesce(v_person.full_name, v_email, 'Unknown'), v_email, p_kind,
     nullif(btrim(coalesce(p_details, '')), ''),
     -- A download is done the moment it is made; this row is its record.
     case when p_kind = 'export' then 'done' else 'open' end,
     case when p_kind = 'export' then now() end)
  returning id into v_id;

  if p_kind = 'delete' and v_person.id is not null then
    for r in
      select distinct m.profile_id, c.id as clinic_id, c.slug
        from public.patients pt
        join public.clinics c on c.id = pt.clinic_id
        join public.clinic_memberships m on m.clinic_id = c.id and m.role = 'admin'
       where pt.person_id = v_person.id
    loop
      perform private.notify(r.profile_id, 'admin', r.clinic_id, 'privacy_request',
        'Request to delete an account',
        coalesce(v_person.full_name, 'A patient') || ' asked for their account and data to be deleted.',
        '/' || r.slug || '/settings');
    end loop;
  end if;
  return v_id;
end;
$$;

-- An admin closes a request: done or declined, with a note the patient sees.
create or replace function public.resolve_privacy_request(p_id uuid, p_status text, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_req public.privacy_requests;
begin
  select * into v_req from public.privacy_requests where id = p_id for update;
  if not found or not exists (
    select 1 from public.patients pt
     where pt.person_id = v_req.person_id and private.is_clinic_admin(pt.clinic_id)) then
    raise exception 'Only an admin of the patient''s clinic can resolve this.' using errcode = '42501';
  end if;
  if p_status not in ('done', 'declined') then
    raise exception 'Mark it done or declined.' using errcode = 'P0001';
  end if;
  if p_status = 'declined' and coalesce(btrim(p_note), '') = '' then
    raise exception 'Say why it is declined: the patient is entitled to know.' using errcode = 'P0001';
  end if;
  update public.privacy_requests
     set status = p_status, resolution_note = nullif(btrim(coalesce(p_note, '')), ''),
         resolved_by = auth.uid(), resolved_at = now()
   where id = p_id;
end;
$$;

-- Everything the platform holds about the signed-in person, as one JSON
-- document: their own rows only — a doctor who is also a patient gets their
-- own charts, not their clinic's. Security invoker on top of that, so each
-- table is also read under the caller's own row-level security.
create or replace function public.export_my_data()
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_out    jsonb := jsonb_build_object('exported_at', now());
  v_rows   jsonb;
  v_filter text;
  t        text;
  mine     constant text := '(select private.my_patient_ids())';
begin
  if auth.uid() is null then
    raise exception 'Sign in first.' using errcode = '42501';
  end if;
  foreach t in array array[
    'profiles', 'persons', 'patients', 'patient_intakes', 'appointments', 'visit_notes',
    'dental_chart_entries', 'prescriptions', 'treatment_estimates', 'estimate_items',
    'invoices', 'invoice_items', 'payments', 'chart_attachments', 'recall_reminders',
    'policy_acknowledgements', 'notifications', 'privacy_requests'
  ] loop
    if to_regclass('public.' || t) is null then
      continue;
    end if;
    v_filter := case
      when t = 'profiles' then 'x.id = auth.uid()'
      when t = 'persons'  then 'x.profile_id = auth.uid()'
      when t = 'patients' then 'x.id in ' || mine
      when private.has_column(t, 'patient_id')  then 'x.patient_id in ' || mine
      when private.has_column(t, 'invoice_id')  then
        'x.invoice_id in (select i.id from public.invoices i where i.patient_id in ' || mine || ')'
      when private.has_column(t, 'estimate_id') then
        'x.estimate_id in (select e.id from public.treatment_estimates e where e.patient_id in ' || mine || ')'
      when private.has_column(t, 'profile_id')  then 'x.profile_id = auth.uid()'
    end;
    -- A table that cannot be tied to this person is left out, not dumped.
    if v_filter is null then
      continue;
    end if;
    execute format('select coalesce(jsonb_agg(to_jsonb(x)), ''[]''::jsonb) from public.%I x where %s', t, v_filter)
       into v_rows;
    v_out := v_out || jsonb_build_object(t, v_rows);
  end loop;
  perform public.file_privacy_request('export');
  return v_out;
end;
$$;

create or replace function private.has_column(p_table text, p_column text)
returns boolean
language sql
stable
set search_path = ''
as $$
  select exists (select 1 from information_schema.columns
                  where table_schema = 'public' and table_name = p_table and column_name = p_column);
$$;

grant execute on function private.has_column(text, text) to authenticated;

revoke all on function public.file_privacy_request(text, text)          from public, anon;
revoke all on function public.resolve_privacy_request(uuid, text, text) from public, anon;
revoke all on function public.export_my_data()                          from public, anon;
grant execute on function public.file_privacy_request(text, text)          to authenticated;
grant execute on function public.resolve_privacy_request(uuid, text, text) to authenticated;
grant execute on function public.export_my_data()                          to authenticated;
