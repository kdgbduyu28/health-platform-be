-- ============================================================================
-- health-platform · Prescriptions
--
-- A doctor writes a prescription for a patient, usually at a visit; it prints
-- on the clinic's letterhead with the doctor's licence numbers, and the
-- patient reads it in their app.
--
--   doctors.prc_license_no   PRC licence — required on every Philippine
--   doctors.ptr_no           prescription, with the PTR (professional tax
--   doctors.s2_license_no    receipt); S2 only for dangerous drugs. Each
--                            doctor keeps their own (the self-update guard
--                            locks only name, specialty and the like), and
--                            admins may fill them in too.
--
--   prescriptions            one per prescription, its medicines in `items`
--
-- Items, a JSON array of 1–20:
--   { "drug": "Amoxicillin",          generic name — the Generics Act (RA
--                                     6675) wants it on every prescription
--     "brand": "Amoxil",              optional
--     "strength": "500 mg",           optional
--     "form": "capsule",              optional
--     "quantity": 21,                 optional, 1–9999 — the "#21"
--     "sig": "1 capsule 3× a day for 7 days" }   the instructions; required
--
-- Rules:
--   - Only a doctor writes one, in their own name: the prescriber is the
--     caller's own roster row at that clinic. An admin who is not on the
--     roster cannot; one who is, can, as themself.
--   - The patient's chart and the visit (if any) are at the same clinic, and
--     the visit is that patient's.
--   - Once written it never changes. A mistake is voided (with a reason) by
--     its doctor or an admin, and a new one written. Nobody deletes one.
--   - Who reads: the clinic's clinicians (doctors and admins), and the
--     patient — their own, not voided. The front desk does not: a
--     prescription is clinical.
--   - The patient is told when one is written for them (kind
--     `prescription_written`, which they can mute like the others).
--   - Logged in the audit log, under patients.
-- ============================================================================

-- ── 1. The doctor's licence numbers ────────────────────────────────────────

alter table public.doctors
  add column prc_license_no text
    constraint doctors_prc_length check (length(prc_license_no) <= 40),
  add column ptr_no text
    constraint doctors_ptr_length check (length(ptr_no) <= 40),
  add column s2_license_no text
    constraint doctors_s2_length check (length(s2_license_no) <= 40);

-- ── 2. Items ───────────────────────────────────────────────────────────────

create or replace function private.valid_rx_items(p_items jsonb)
returns boolean
language plpgsql
immutable
set search_path = ''
as $$
declare
  v_item jsonb;
  v_key  text;
begin
  if jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) not between 1 and 20 then
    return false;
  end if;
  for v_item in select * from jsonb_array_elements(p_items) loop
    if jsonb_typeof(v_item) <> 'object' then return false; end if;
    for v_key in select * from jsonb_object_keys(v_item) loop
      if v_key not in ('drug', 'brand', 'strength', 'form', 'quantity', 'sig') then return false; end if;
    end loop;
    -- coalesce: a missing key is NULL, and NULL would slip past an IF.
    if coalesce(jsonb_typeof(v_item -> 'drug'), 'null') <> 'string'
       or length(trim(v_item ->> 'drug')) not between 1 and 200
       or coalesce(jsonb_typeof(v_item -> 'sig'), 'null') <> 'string'
       or length(trim(v_item ->> 'sig')) not between 1 and 500 then
      return false;
    end if;
    -- The optional ones: absent, null, or a short string / a sane count.
    if coalesce(jsonb_typeof(v_item -> 'brand'), 'null') not in ('null', 'string')
       or coalesce(jsonb_typeof(v_item -> 'strength'), 'null') not in ('null', 'string')
       or coalesce(jsonb_typeof(v_item -> 'form'), 'null') not in ('null', 'string')
       or coalesce(length(v_item ->> 'brand'), 0) > 200
       or coalesce(length(v_item ->> 'strength'), 0) > 100
       or coalesce(length(v_item ->> 'form'), 0) > 100 then
      return false;
    end if;
    if v_item ? 'quantity' and jsonb_typeof(v_item -> 'quantity') <> 'null' then
      if jsonb_typeof(v_item -> 'quantity') <> 'number'
         or (v_item ->> 'quantity')::numeric <> trunc((v_item ->> 'quantity')::numeric)
         or (v_item ->> 'quantity')::numeric not between 1 and 9999 then
        return false;
      end if;
    end if;
  end loop;
  return true;
end;
$$;

grant execute on function private.valid_rx_items(jsonb) to authenticated;

-- ── 3. The table ───────────────────────────────────────────────────────────

create table public.prescriptions (
  id             uuid primary key default gen_random_uuid(),
  clinic_id      uuid not null references public.clinics (id) on delete cascade,
  patient_id     uuid not null,
  appointment_id uuid,
  doctor_id      uuid not null,
  items          jsonb not null
    constraint prescriptions_items_valid check (private.valid_rx_items(items)),
  -- To the patient or the pharmacist: "Take with food", "Follow up in 1 week".
  notes          text
    constraint prescriptions_notes_length check (length(notes) <= 1000),
  issued_at      timestamptz not null default now(),
  created_by     uuid default auth.uid() references public.profiles (id) on delete set null,
  voided_at      timestamptz,
  voided_by      uuid references public.profiles (id) on delete set null,
  void_reason    text,
  constraint prescriptions_patient_in_clinic
    foreign key (patient_id, clinic_id) references public.patients (id, clinic_id) on delete cascade,
  constraint prescriptions_appointment_in_clinic
    foreign key (appointment_id, clinic_id) references public.appointments (id, clinic_id),
  constraint prescriptions_doctor_in_clinic
    foreign key (doctor_id, clinic_id) references public.doctors (id, clinic_id),
  constraint prescriptions_void_has_reason
    check (voided_at is null or length(trim(void_reason)) > 0)
);

create index prescriptions_patient_idx on public.prescriptions (patient_id, issued_at desc);
create index prescriptions_appointment_idx on public.prescriptions (appointment_id) where appointment_id is not null;
create index prescriptions_clinic_idx on public.prescriptions (clinic_id);

-- On insert from the apps: the time and the author are the server's, it
-- starts live, and a visit is the same patient's.
create or replace function private.guard_prescription()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if new.appointment_id is not null and not exists (
    select 1 from public.appointments a
     where a.id = new.appointment_id and a.patient_id = new.patient_id
  ) then
    raise exception 'That visit is not this patient''s.';
  end if;
  if auth.uid() is not null then
    new.issued_at   := now();
    new.created_by  := auth.uid();
    new.voided_at   := null;
    new.voided_by   := null;
    new.void_reason := null;
  end if;
  return new;
end;
$$;

revoke all on function private.guard_prescription() from public, anon, authenticated;

create trigger prescriptions_guard
  before insert on public.prescriptions
  for each row execute function private.guard_prescription();

-- ── 4. Row Level Security ──────────────────────────────────────────────────
-- No update or delete policy: voiding goes through void_prescription.

alter table public.prescriptions enable row level security;

create policy prescriptions_select_clinician on public.prescriptions
  for select to authenticated using (private.is_clinician(clinic_id));

create policy prescriptions_select_own on public.prescriptions
  for select to authenticated
  using (voided_at is null and patient_id in (select private.my_patient_ids()));

create policy prescriptions_insert_prescriber on public.prescriptions
  for insert to authenticated
  with check (private.is_clinician(clinic_id) and doctor_id in (select private.my_doctor_ids()));

grant select, insert on public.prescriptions to authenticated;
revoke update, delete on public.prescriptions from authenticated, anon;

-- ── 5. Voiding ─────────────────────────────────────────────────────────────

create or replace function public.void_prescription(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_rx public.prescriptions;
begin
  select * into v_rx from public.prescriptions where id = p_id;
  if v_rx.id is null or not private.is_clinician(v_rx.clinic_id) then
    raise exception 'Prescription not found.' using errcode = 'P0002';
  end if;
  if not (private.is_clinic_admin(v_rx.clinic_id) or v_rx.doctor_id in (select private.my_doctor_ids())) then
    raise exception 'Only the doctor who wrote it, or an admin, can void a prescription.' using errcode = '42501';
  end if;
  if v_rx.voided_at is not null then
    raise exception 'That prescription is already void.';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'Say why it is being voided.';
  end if;
  update public.prescriptions
     set voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id;
end;
$$;

revoke all on function public.void_prescription(uuid, text) from public, anon;
grant execute on function public.void_prescription(uuid, text) to authenticated;

-- ── 6. Telling the patient ─────────────────────────────────────────────────

alter table public.notification_mutes drop constraint notification_mutes_kind_check;
alter table public.notification_mutes add constraint notification_mutes_kind_check check (kind in (
  'booking_requested', 'visit_confirmed', 'visit_moved', 'visit_cancelled',
  'visit_reminder', 'patient_arrived', 'patient_note', 'invoice_issued',
  'prescription_written'
));

create or replace function private.notify_prescription_written()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_slug    text;
  v_patient uuid;
  v_doctor  text;
begin
  select c.slug into v_slug from public.clinics c where c.id = new.clinic_id;
  select d.full_name into v_doctor from public.doctors d where d.id = new.doctor_id;
  select pe.profile_id into v_patient
    from public.patients pt join public.persons pe on pe.id = pt.person_id
   where pt.id = new.patient_id;
  perform private.notify(v_patient, 'patient', new.clinic_id, 'prescription_written',
    'You have a new prescription',
    'From Dr. ' || v_doctor || ' · '
      || jsonb_array_length(new.items) || case when jsonb_array_length(new.items) = 1 then ' medicine' else ' medicines' end,
    '/' || v_slug || '/prescriptions/' || new.id, new.appointment_id);
  return null;
end;
$$;

revoke all on function private.notify_prescription_written() from public, anon, authenticated;

create trigger prescriptions_notify_written
  after insert on public.prescriptions
  for each row execute function private.notify_prescription_written();

-- ── 7. Audit ───────────────────────────────────────────────────────────────

create trigger audit_prescriptions after insert or update or delete on public.prescriptions
  for each row execute function private.audit_row('id');
