-- ============================================================================
-- health-platform · the patient form on a public page
--
-- A clinic can put a QR code at the door. It opens a page in the patient app
-- where anyone fills in the patient information form, no account needed, and
-- can make an account at the end.
--
-- Nothing sent this way touches the clinic's records by itself. It lands in
-- `intake_submissions`, where the front desk reads it, is shown who it might
-- already be, and adds it as a new patient, puts it on an existing chart, or
-- discards it. Unreviewed forms are deleted after 30 days, and a reviewed
-- one keeps no answers: they are on the chart, or gone.
--
--   intake_form_links     one a clinic: whether the page is on, and the code
--                         in its address. Replacing the code ends every copy
--                         of the old poster.
--   submit_intake_form    anyone, with the code
--   accept_intake_submission, discard_intake_submission    staff
--
-- Accounts. A form can belong to an account two ways: it was sent while
-- signed in, or the sender signed up right after (the form's one-time claim
-- goes along with the sign-up, see private.claim_intake_submission). When
-- the desk adds the form as a NEW patient, the new chart opens in that
-- account. When it goes on an EXISTING chart it does not: the page cannot
-- know the sender is who they say, and someone else's name and birthday must
-- never be enough to read their records. guard_person_account_link stands.
--
-- Abuse: the code, size limits, and at most 60 forms a clinic an hour and
-- 300 waiting.
--
-- 2. patient_intakes.signature: the consent signature, drawn with a finger,
--    beside the typed name. SVG path data on a 600 × 200 canvas; the check
--    allows nothing but path letters and numbers, so it is safe to draw.
-- ============================================================================

-- ── 1. The signature, and where a form came from ────────────────────────────

alter table public.patient_intakes
  add column signature text
    constraint patient_intakes_signature_valid
      check (length(signature) <= 30000 and signature ~ '^[ML0-9 .]+$'),
  drop constraint patient_intakes_source_valid,
  add constraint patient_intakes_source_valid
    check (source in ('patient_app', 'front_desk_tablet', 'staff', 'import', 'qr_form'));

-- The log says the form was signed again; it does not keep the drawing.
create or replace function private.audit_skip_keys()
returns text[]
language sql
immutable
set search_path = ''
as $$
  select array['created_at', 'updated_at', 'reminded_at',
               -- staff_invites.code: a live single-use code
               'code',
               -- patient_intakes.signature: a drawing, thousands of numbers
               'signature'];
$$;

-- As in 20261001120000, with the signature and the time of consent.
-- private.valid_intake_source still refuses 'qr_form', as it does 'import':
-- only accept_intake_submission writes it.
drop function private.write_intake(uuid, uuid, jsonb, text);
create or replace function private.write_intake(
  p_patient_id uuid,
  p_clinic_id  uuid,
  p_intake     jsonb,
  p_source     text,
  -- When they agreed, for a form filled in earlier than it is saved.
  p_consent_at timestamptz default null
)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  r          public.patient_intakes;
  v_guardian boolean := coalesce((p_intake ->> 'filled_by_guardian')::boolean, false);
begin
  if coalesce((p_intake ->> 'consent')::boolean, false) is not true then
    raise exception 'the patient must agree to the privacy consent';
  end if;

  r := jsonb_populate_record(null::public.patient_intakes, p_intake);

  if r.under_treatment is null or r.takes_medications is null then
    raise exception 'answer whether the patient is under treatment and takes medications';
  end if;

  if v_guardian then
    r.guardian_name  := nullif(btrim(r.guardian_name), '');
    r.guardian_phone := nullif(btrim(r.guardian_phone), '');
    r.guardian_email := nullif(btrim(r.guardian_email), '');
    if r.guardian_name is null or r.guardian_relationship is null
       or r.guardian_phone is null then
      raise exception 'give the parent or guardian''s name, relationship and phone';
    end if;
  else
    r.guardian_name := null;
    r.guardian_relationship := null;
    r.guardian_phone := null;
    r.guardian_email := null;
  end if;

  insert into public.patient_intakes as i (
    patient_id, clinic_id, reason_for_visit, last_dental_visit, physician_name,
    under_treatment, treatment_details, takes_medications, medications,
    allergies, allergies_other, conditions, conditions_other,
    pregnant, nursing, birth_control,
    guardian_name, guardian_relationship, guardian_phone, guardian_email,
    consent_at, signed_name, signature, source, updated_by)
  values (
    p_patient_id, p_clinic_id,
    nullif(btrim(r.reason_for_visit), ''),
    nullif(btrim(r.last_dental_visit), ''),
    nullif(btrim(r.physician_name), ''),
    r.under_treatment,
    case when r.under_treatment then nullif(btrim(r.treatment_details), '') end,
    r.takes_medications,
    case when r.takes_medications then nullif(btrim(r.medications), '') end,
    coalesce(r.allergies, '{}'),
    nullif(btrim(r.allergies_other), ''),
    coalesce(r.conditions, '{}'),
    nullif(btrim(r.conditions_other), ''),
    r.pregnant, r.nursing, r.birth_control,
    r.guardian_name, r.guardian_relationship, r.guardian_phone, r.guardian_email,
    coalesce(p_consent_at, now()), btrim(coalesce(r.signed_name, '')),
    nullif(btrim(r.signature), ''), p_source, auth.uid())
  on conflict (patient_id) do update set
    reason_for_visit      = excluded.reason_for_visit,
    last_dental_visit     = excluded.last_dental_visit,
    physician_name        = excluded.physician_name,
    under_treatment       = excluded.under_treatment,
    treatment_details     = excluded.treatment_details,
    takes_medications     = excluded.takes_medications,
    medications           = excluded.medications,
    allergies             = excluded.allergies,
    allergies_other       = excluded.allergies_other,
    conditions            = excluded.conditions,
    conditions_other      = excluded.conditions_other,
    pregnant              = excluded.pregnant,
    nursing               = excluded.nursing,
    birth_control         = excluded.birth_control,
    guardian_name         = excluded.guardian_name,
    guardian_relationship = excluded.guardian_relationship,
    guardian_phone        = excluded.guardian_phone,
    guardian_email        = excluded.guardian_email,
    consent_at            = excluded.consent_at,
    signed_name           = excluded.signed_name,
    signature             = excluded.signature,
    source                = excluded.source,
    updated_by            = excluded.updated_by;
end;
$$;
revoke all on function private.write_intake(uuid, uuid, jsonb, text, timestamptz) from public, anon;
grant execute on function private.write_intake(uuid, uuid, jsonb, text, timestamptz) to authenticated;

-- ── 2. The link ─────────────────────────────────────────────────────────────

create table public.intake_form_links (
  clinic_id   uuid primary key references public.clinics (id) on delete cascade,
  code        text not null default (private.new_join_code() || private.new_join_code()),
  enabled     boolean not null default true,
  replaced_at timestamptz not null default now()
);

alter table public.intake_form_links enable row level security;
create policy intake_form_links_select_staff on public.intake_form_links
  for select to authenticated using (private.is_clinic_staff(clinic_id));
create policy mfa_required on public.intake_form_links
  as restrictive for all to authenticated
  using ((select private.mfa_satisfied())) with check ((select private.mfa_satisfied()));
revoke all on public.intake_form_links from public, anon, authenticated;
grant select on public.intake_form_links to authenticated;

-- Admins: 'on', 'off', or 'replace' (a new code; the old address stops).
create or replace function public.set_intake_form_link(p_clinic_id uuid, p_action text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not private.is_clinic_admin(p_clinic_id) then
    raise exception 'Only an admin can change the form''s QR code.' using errcode = '42501';
  end if;
  if p_action = 'on' then
    insert into public.intake_form_links (clinic_id) values (p_clinic_id)
    on conflict (clinic_id) do update set enabled = true;
  elsif p_action = 'off' then
    update public.intake_form_links set enabled = false where clinic_id = p_clinic_id;
  elsif p_action = 'replace' then
    update public.intake_form_links
       set code = private.new_join_code() || private.new_join_code(), replaced_at = now()
     where clinic_id = p_clinic_id;
  else
    raise exception 'unknown action %', coalesce(p_action, 'null') using errcode = '22023';
  end if;
end;
$$;

revoke all on function public.set_intake_form_link(uuid, text) from public, anon;
grant execute on function public.set_intake_form_link(uuid, text) to authenticated;

-- The clinic a working link belongs to; null for a wrong, replaced or
-- switched-off one.
create or replace function private.intake_form_clinic(p_slug text, p_code text)
returns uuid
language sql
stable
security definer
set search_path = ''
as $$
  select c.id
    from public.clinics c
    join public.intake_form_links l on l.clinic_id = c.id
   where c.slug = lower(btrim(p_slug)) and c.is_active
     and l.enabled and l.code = upper(btrim(p_code));
$$;

revoke all on function private.intake_form_clinic(text, text) from public, anon, authenticated;

-- What the page needs before it shows the form (the clinic's name and colours
-- come from clinic_by_slug). Null: the link no longer works.
create or replace function public.intake_form_info(p_slug text, p_code text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object('clinic_name', c.name, 'is_dental', coalesce(t.chart_kind = 'dental', false))
    from public.clinics c
    join public.clinic_types t on t.slug = c.type
   where c.id = private.intake_form_clinic(p_slug, p_code);
$$;

-- ── 3. The forms sent ───────────────────────────────────────────────────────

create table public.intake_submissions (
  id           uuid primary key default gen_random_uuid(),
  clinic_id    uuid not null references public.clinics (id) on delete cascade,
  person       jsonb,
  intake       jsonb,
  status       text not null default 'pending'
    constraint intake_submissions_status_valid
      check (status in ('pending', 'added', 'matched', 'discarded')),
  submitted_at timestamptz not null default now(),
  -- The sender's account, if they have one: see the note at the top.
  profile_id   uuid references public.profiles (id) on delete set null,
  claim_hash   text not null,
  reviewed_at  timestamptz,
  reviewed_by  uuid references public.profiles (id) on delete set null,
  patient_id   uuid references public.patients (id) on delete set null,
  constraint intake_submissions_answers_until_reviewed
    check ((status = 'pending') = (person is not null and intake is not null))
);

create index intake_submissions_clinic_idx   on public.intake_submissions (clinic_id, status, submitted_at desc);
create index intake_submissions_profile_idx  on public.intake_submissions (profile_id);
create index intake_submissions_reviewer_idx on public.intake_submissions (reviewed_by);
create index intake_submissions_patient_idx  on public.intake_submissions (patient_id);

alter table public.intake_submissions enable row level security;
create policy intake_submissions_select_staff on public.intake_submissions
  for select to authenticated using (private.is_clinic_staff(clinic_id));
create policy mfa_required on public.intake_submissions
  as restrictive for all to authenticated
  using ((select private.mfa_satisfied())) with check ((select private.mfa_satisfied()));
revoke all on public.intake_submissions from public, anon, authenticated;
-- Not claim_hash.
grant select (id, clinic_id, person, intake, status, submitted_at, profile_id,
              reviewed_at, reviewed_by, patient_id)
  on public.intake_submissions to authenticated;

alter table public.notification_mutes drop constraint notification_mutes_kind_check;
alter table public.notification_mutes add constraint notification_mutes_kind_check check (kind in (
  'booking_requested', 'visit_confirmed', 'visit_moved', 'visit_cancelled',
  'visit_reminder', 'patient_arrived', 'patient_note', 'invoice_issued',
  'prescription_written', 'estimate_sent', 'estimate_decided', 'recall_due',
  'form_received', 'form_accepted'
));

-- Only the fields a form has, each held to a sensible length.
create or replace function private.clean_answers(p jsonb, p_keys text[])
returns jsonb
language sql
immutable
set search_path = ''
as $$
  select coalesce(jsonb_object_agg(e.key, case when jsonb_typeof(e.value) = 'string' and e.key <> 'signature'
                                               then to_jsonb(left(e.value #>> '{}', 2000)) else e.value end), '{}'::jsonb)
    from jsonb_each(case when jsonb_typeof(p) = 'object' then p else '{}'::jsonb end) e
   where e.key = any (p_keys) and e.value <> 'null'::jsonb;
$$;

revoke all on function private.clean_answers(jsonb, text[]) from public, anon, authenticated;

-- Sends a form in. Returns its one-time claim, for signing up with.
create or replace function public.submit_intake_form(
  p_slug   text,
  p_code   text,
  p_person jsonb,
  p_intake jsonb
)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_clinic uuid := private.intake_form_clinic(p_slug, p_code);
  v_slug   text;
  v_person jsonb;
  v_intake jsonb;
  v_id     uuid := gen_random_uuid();
  v_secret text := replace(gen_random_uuid()::text, '-', '');
  r        record;
begin
  if v_clinic is null then
    raise exception 'This form is no longer open. Ask the clinic for their current QR code.' using errcode = 'P0001';
  end if;
  if length(coalesce(p_person::text, '')) > 10000 or length(coalesce(p_intake::text, '')) > 60000 then
    raise exception 'That form is too long to send.' using errcode = 'P0001';
  end if;

  v_person := private.clean_answers(p_person, array[
    'full_name', 'phone', 'email', 'date_of_birth', 'sex', 'address', 'occupation',
    'emergency_contact_name', 'emergency_contact_phone']);
  v_intake := private.clean_answers(p_intake, array[
    'consent', 'signed_name', 'signature', 'filled_by_guardian',
    'guardian_name', 'guardian_relationship', 'guardian_phone', 'guardian_email',
    'reason_for_visit', 'last_dental_visit', 'physician_name',
    'under_treatment', 'treatment_details', 'takes_medications', 'medications',
    'allergies', 'allergies_other', 'conditions', 'conditions_other',
    'pregnant', 'nursing', 'birth_control']);

  if btrim(coalesce(v_person ->> 'full_name', '')) = '' or length(v_person ->> 'full_name') > 120 then
    raise exception 'Enter the patient''s full name.' using errcode = 'P0001';
  end if;
  if length(private.local_digits(v_person ->> 'phone')) not between 7 and 15 then
    raise exception 'Enter a phone number the clinic can reach.' using errcode = 'P0001';
  end if;
  if (v_intake -> 'consent') is distinct from 'true'::jsonb
     or btrim(coalesce(v_intake ->> 'signed_name', '')) = '' then
    raise exception 'Agree to the privacy consent and sign the form first.' using errcode = 'P0001';
  end if;
  if v_intake ->> 'signature' !~ '^[ML0-9 .]+$' or length(v_intake ->> 'signature') > 30000 then
    v_intake := v_intake - 'signature';
  end if;
  -- Refuse now what the chart would refuse later: a bad date or answer.
  begin
    perform jsonb_populate_record(null::public.persons, v_person);
    perform jsonb_populate_record(null::public.patient_intakes, v_intake);
  exception when others then
    raise exception 'Some answers could not be read. Check the form and send it again.' using errcode = 'P0001';
  end;

  -- One at a time per clinic, so the limits hold.
  perform 1 from public.intake_form_links where clinic_id = v_clinic for update;
  if (select count(*) from public.intake_submissions
       where clinic_id = v_clinic and submitted_at > now() - interval '1 hour') >= 60
     or (select count(*) from public.intake_submissions
          where clinic_id = v_clinic and status = 'pending') >= 300 then
    raise exception 'The clinic is getting too many forms right now. Please ask at the front desk.' using errcode = 'P0001';
  end if;

  insert into public.intake_submissions (id, clinic_id, person, intake, profile_id, claim_hash)
  values (v_id, v_clinic, v_person, v_intake, auth.uid(), private.hash_pin(v_id::text, v_secret));

  select c.slug into v_slug from public.clinics c where c.id = v_clinic;
  for r in select m.profile_id, m.role from public.clinic_memberships m
            where m.clinic_id = v_clinic and m.role in ('assistant', 'admin')
  loop
    perform private.notify(r.profile_id, r.role, v_clinic, 'form_received', 'New patient form',
      btrim(v_person ->> 'full_name') || ' filled in the patient form. Review it to add them.',
      '/' || v_slug || '/patient-forms');
  end loop;

  return v_id::text || ':' || v_secret;
end;
$$;

revoke all on function public.intake_form_info(text, text) from public;
revoke all on function public.submit_intake_form(text, text, jsonb, jsonb) from public;
grant execute on function public.intake_form_info(text, text) to anon, authenticated;
grant execute on function public.submit_intake_form(text, text, jsonb, jsonb) to anon, authenticated;

-- ── 4. Signing up after sending a form ──────────────────────────────────────

-- Ties a form to the account just made with its claim, within a day. If the
-- desk was quicker and already added it as a new patient, the chart is
-- linked here instead. Anything wrong with the claim is ignored: it must
-- never stop a sign-up.
create or replace function private.claim_intake_submission(p_profile_id uuid, p_claim text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sub public.intake_submissions;
begin
  if p_claim is null or p_claim !~ '^[0-9a-f-]{36}:[0-9a-f]{32}$' then
    return;
  end if;
  select * into v_sub from public.intake_submissions
   where id = split_part(p_claim, ':', 1)::uuid
     and profile_id is null
     and submitted_at > now() - interval '1 day'
     for update;
  if not found or v_sub.claim_hash <> private.hash_pin(v_sub.id::text, split_part(p_claim, ':', 2)) then
    return;
  end if;
  update public.intake_submissions set profile_id = p_profile_id where id = v_sub.id;
  if v_sub.status = 'added' then
    update public.persons pe set profile_id = p_profile_id
      from public.patients pt
     where pt.id = v_sub.patient_id and pe.id = pt.person_id and pe.profile_id is null
       and not exists (select 1 from public.persons o where o.profile_id = p_profile_id);
  end if;
exception when others then
  return;
end;
$$;

revoke all on function private.claim_intake_submission(uuid, text) from public, anon, authenticated;

-- As in 20261006120000, and picks up a form sent just before signing up.
create or replace function public.handle_new_user()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_meta jsonb := coalesce(new.raw_user_meta_data, '{}'::jsonb);
begin
  insert into public.profiles (id, full_name, email)
  values (
    new.id,
    coalesce(
      nullif(v_meta ->> 'full_name', ''),
      split_part(coalesce(new.email, 'user'), '@', 1)
    ),
    new.email
  );

  insert into public.policy_acknowledgements (profile_id, document, version, source)
  select new.id, d.document, d.version, 'sign_up'
    from (values ('privacy', v_meta ->> 'privacy_policy_version'),
                 ('terms',   v_meta ->> 'terms_version')) as d (document, version)
   where d.version ~ '^\d{4}-\d{2}-\d{2}$';

  perform private.claim_intake_submission(new.id, v_meta ->> 'intake_claim');
  return new;
end;
$$;
revoke all on function public.handle_new_user() from public, anon, authenticated;

-- The clinics still to review a form this account sent, for the screen that
-- otherwise asks a new patient for a clinic code.
create or replace function public.my_waiting_forms()
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(jsonb_agg(jsonb_build_object('clinic_name', c.name, 'submitted_at', s.submitted_at)
                            order by s.submitted_at desc), '[]'::jsonb)
    from public.intake_submissions s
    join public.clinics c on c.id = s.clinic_id
   where s.profile_id = auth.uid() and s.status = 'pending';
$$;

revoke all on function public.my_waiting_forms() from public, anon;
grant execute on function public.my_waiting_forms() to authenticated;

-- ── 5. Review ───────────────────────────────────────────────────────────────

-- Adds a form to the records. With no p_patient_id it becomes a new patient;
-- with one, it goes on that chart: the answers replace the form there, and
-- the contact details given fill in or replace those on file, while the name
-- and birthday on file stay. Returns the chart.
create or replace function public.accept_intake_submission(p_id uuid, p_patient_id uuid default null)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sub     public.intake_submissions;
  v_person  uuid;
  v_patient uuid;
  v_slug    text;
  v_name    text;
  pe        public.persons;
begin
  select * into v_sub from public.intake_submissions where id = p_id for update;
  if not found or not private.can_add_patients(v_sub.clinic_id) then
    raise exception 'Form not found.' using errcode = 'P0002';
  end if;
  if v_sub.status <> 'pending' then
    raise exception 'Someone already reviewed this form.' using errcode = 'P0001';
  end if;
  pe := jsonb_populate_record(null::public.persons, v_sub.person);

  if p_patient_id is not null then
    select pt.id, pt.person_id into v_patient, v_person
      from public.patients pt where pt.id = p_patient_id and pt.clinic_id = v_sub.clinic_id;
    if v_patient is null then
      raise exception 'Patient not found.' using errcode = 'P0002';
    end if;
  elsif v_sub.profile_id is not null then
    -- Their account may already be a patient, here or at another clinic: one
    -- person a human, one chart a clinic.
    select o.id into v_person from public.persons o where o.profile_id = v_sub.profile_id;
    select pt.id into v_patient from public.patients pt
     where pt.person_id = v_person and pt.clinic_id = v_sub.clinic_id;
  end if;

  if v_person is null then
    insert into public.persons (
      profile_id, full_name, phone, email, date_of_birth, sex, address, occupation,
      emergency_contact_name, emergency_contact_phone)
    values (
      v_sub.profile_id, btrim(pe.full_name), btrim(pe.phone), nullif(btrim(pe.email), ''),
      pe.date_of_birth, pe.sex, nullif(btrim(pe.address), ''), nullif(btrim(pe.occupation), ''),
      nullif(btrim(pe.emergency_contact_name), ''), nullif(btrim(pe.emergency_contact_phone), ''))
    returning id into v_person;
  else
    update public.persons o set
      phone         = coalesce(nullif(btrim(pe.phone), ''), o.phone),
      email         = coalesce(nullif(btrim(pe.email), ''), o.email),
      date_of_birth = coalesce(o.date_of_birth, pe.date_of_birth),
      sex           = coalesce(o.sex, pe.sex),
      address       = coalesce(nullif(btrim(pe.address), ''), o.address),
      occupation    = coalesce(nullif(btrim(pe.occupation), ''), o.occupation),
      emergency_contact_name  = coalesce(nullif(btrim(pe.emergency_contact_name), ''), o.emergency_contact_name),
      emergency_contact_phone = coalesce(nullif(btrim(pe.emergency_contact_phone), ''), o.emergency_contact_phone)
     where o.id = v_person;
  end if;

  if v_patient is null then
    insert into public.patients (person_id, clinic_id, created_by)
    values (v_person, v_sub.clinic_id, auth.uid())
    returning id into v_patient;
  else
    update public.patients set archived_at = null, archived_by = null
     where id = v_patient and archived_at is not null;
  end if;

  perform private.write_intake(v_patient, v_sub.clinic_id, v_sub.intake, 'qr_form', v_sub.submitted_at);

  update public.intake_submissions
     set status = case when p_patient_id is null then 'added' else 'matched' end,
         person = null, intake = null,
         reviewed_at = now(), reviewed_by = auth.uid(), patient_id = v_patient
   where id = p_id;

  if p_patient_id is null and v_sub.profile_id is not null then
    select c.slug, c.name into v_slug, v_name from public.clinics c where c.id = v_sub.clinic_id;
    perform private.notify(v_sub.profile_id, 'patient', v_sub.clinic_id, 'form_accepted',
      'You''re all set at ' || v_name,
      'The clinic has your form. You can book visits and see your records in the app.',
      '/' || v_slug || '/home');
  end if;
  return v_patient;
end;
$$;

create or replace function public.discard_intake_submission(p_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_sub public.intake_submissions;
begin
  select * into v_sub from public.intake_submissions where id = p_id for update;
  if not found or not private.can_add_patients(v_sub.clinic_id) then
    raise exception 'Form not found.' using errcode = 'P0002';
  end if;
  if v_sub.status <> 'pending' then
    raise exception 'Someone already reviewed this form.' using errcode = 'P0001';
  end if;
  update public.intake_submissions
     set status = 'discarded', person = null, intake = null,
         reviewed_at = now(), reviewed_by = auth.uid()
   where id = p_id;
end;
$$;

revoke all on function public.accept_intake_submission(uuid, uuid) from public, anon;
revoke all on function public.discard_intake_submission(uuid)      from public, anon;
grant execute on function public.accept_intake_submission(uuid, uuid) to authenticated;
grant execute on function public.discard_intake_submission(uuid)      to authenticated;

-- ── 6. Forms nobody reviewed ────────────────────────────────────────────────

create or replace function private.prune_intake_submissions()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_n int;
begin
  delete from public.intake_submissions
   where status = 'pending' and submitted_at < now() - interval '30 days';
  get diagnostics v_n = row_count;
  return v_n;
end;
$$;

revoke all on function private.prune_intake_submissions() from public, anon, authenticated;

do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    perform cron.schedule('prune-intake-forms', '47 3 * * *', $q$select private.prune_intake_submissions()$q$);
  end if;
end;
$$;
