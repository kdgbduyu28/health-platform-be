-- ============================================================================
-- health-platform · signed visit notes
--
-- A visit note can be edited for as long as the visit exists, which is right
-- while it is being written and wrong once it is the record of what was
-- done. A clinician can now sign a note. From then on its text is fixed;
-- anything learned later goes in an addendum, which is dated, carries its
-- author's name, and cannot be edited or removed either.
--
-- Signing is a choice, not a step in closing a visit: notes that were never
-- signed work as before.
--
-- Same readers and writers as the note itself: private.is_clinician.
-- ============================================================================

alter table public.visit_notes
  add column signed_at      timestamptz,
  add column signed_by      uuid references public.profiles (id) on delete set null,
  -- As it was when they signed: a later rename, or a removed account, does
  -- not change who signed.
  add column signed_by_name text,
  add constraint visit_notes_appointment_clinic_key unique (appointment_id, clinic_id);

create index visit_notes_signed_by_idx on public.visit_notes (signed_by);

-- Before the stamps (triggers fire in name order), so a refused edit leaves
-- nothing behind. The operator's SQL editor has no auth.uid() and may still
-- correct a mistake.
create or replace function private.guard_signed_note()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if tg_op = 'UPDATE' and old.signed_at is not null and auth.uid() is not null then
    raise exception 'This note is signed and can no longer be changed. Add an addendum instead.'
      using errcode = 'P0001';
  end if;
  if current_user = 'authenticated' then
    if tg_op = 'INSERT' then
      new.signed_at := null;  new.signed_by := null;  new.signed_by_name := null;
    elsif (new.signed_at, new.signed_by, new.signed_by_name)
          is distinct from (old.signed_at, old.signed_by, old.signed_by_name) then
      raise exception 'Sign a note with its button.' using errcode = 'P0001';
    end if;
  end if;
  return new;
end;
$$;

revoke all on function private.guard_signed_note() from public, anon, authenticated;

create trigger visit_notes_guard_signed
  before insert or update on public.visit_notes
  for each row execute function private.guard_signed_note();

create or replace function public.sign_visit_note(p_appointment_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_note public.visit_notes;
begin
  select * into v_note from public.visit_notes where appointment_id = p_appointment_id for update;
  if not found or not private.is_clinician(v_note.clinic_id) then
    raise exception 'Note not found.' using errcode = 'P0002';
  end if;
  if v_note.signed_at is not null then
    raise exception 'This note is already signed.' using errcode = 'P0001';
  end if;
  if btrim(v_note.body) = '' then
    raise exception 'Write the note before signing it.' using errcode = 'P0001';
  end if;
  update public.visit_notes
     set signed_at      = now(),
         signed_by      = auth.uid(),
         signed_by_name = (select pr.full_name from public.profiles pr where pr.id = auth.uid())
   where appointment_id = p_appointment_id;
end;
$$;

revoke all on function public.sign_visit_note(uuid) from public, anon;
grant execute on function public.sign_visit_note(uuid) to authenticated;

-- ── Addenda ─────────────────────────────────────────────────────────────────

create table public.visit_note_addenda (
  id             uuid primary key default gen_random_uuid(),
  appointment_id uuid not null,
  clinic_id      uuid not null,
  -- Stamped from the visit, for the activity log.
  patient_id     uuid not null,
  body           text not null
    constraint visit_note_addenda_body_valid check (length(btrim(body)) between 1 and 10000),
  author_id      uuid references public.profiles (id) on delete set null,
  author_name    text,
  created_at     timestamptz not null default now(),
  constraint visit_note_addenda_note_in_clinic
    foreign key (appointment_id, clinic_id)
    references public.visit_notes (appointment_id, clinic_id) on delete cascade
);

create index visit_note_addenda_note_idx   on public.visit_note_addenda (appointment_id, clinic_id, created_at);
create index visit_note_addenda_author_idx on public.visit_note_addenda (author_id);

create or replace function private.stamp_note_addendum()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not exists (select 1 from public.visit_notes n
                  where n.appointment_id = new.appointment_id and n.signed_at is not null) then
    raise exception 'Sign the note first. Until then, edit the note itself.' using errcode = 'P0001';
  end if;
  select a.patient_id into new.patient_id
    from public.appointments a where a.id = new.appointment_id;
  new.body := btrim(new.body);
  if auth.uid() is not null then
    new.author_id   := auth.uid();
    new.author_name := (select pr.full_name from public.profiles pr where pr.id = auth.uid());
    new.created_at  := now();
  end if;
  return new;
end;
$$;

revoke all on function private.stamp_note_addendum() from public, anon, authenticated;

create trigger visit_note_addenda_stamp
  before insert on public.visit_note_addenda
  for each row execute function private.stamp_note_addendum();

alter table public.visit_note_addenda enable row level security;

create policy visit_note_addenda_select_clinician on public.visit_note_addenda
  for select to authenticated using (private.is_clinician(clinic_id));
create policy visit_note_addenda_insert_clinician on public.visit_note_addenda
  for insert to authenticated with check (private.is_clinician(clinic_id));
create policy mfa_required on public.visit_note_addenda
  as restrictive for all to authenticated
  using ((select private.mfa_satisfied())) with check ((select private.mfa_satisfied()));

-- No UPDATE or DELETE for anyone signed in.
revoke all on public.visit_note_addenda from public, anon, authenticated;
grant select on public.visit_note_addenda to authenticated;
grant insert (appointment_id, clinic_id, body) on public.visit_note_addenda to authenticated;

create trigger audit_visit_note_addenda after insert or update or delete on public.visit_note_addenda
  for each row execute function private.audit_row('id');
