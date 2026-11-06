-- ============================================================================
-- health-platform · X-rays, photos and documents on a chart
--
-- Files live in Supabase Storage, in the private bucket `chart-files`, at
--
--   <clinic_id>/<patient_id>/<random>.<ext>
--
-- and each has a row in `chart_attachments` saying what it is: an x-ray, a
-- clinical photo or a document, when it was taken, a caption, which visit.
-- The row decides who may read the file: storage.objects' select policy
-- asks whether the caller can see a row for that path, so the two can never
-- disagree.
--
-- Who:
--   upload, edit, delete   the clinic's doctors and admins (clinicians).
--                          X-rays and clinical photos are health information
--                          under RA 10173 §3(l); the front desk does not see
--                          them.
--   read                   clinicians; and the patient, only the files a
--                          clinician has shared with them.
--
-- Limits: 15 MB a file; JPEG, PNG, WebP, HEIC and PDF only. The free tier has
-- 1 GB of storage across the platform — the admin app should show usage
-- before a real clinic relies on this. Nothing here is for real patient
-- data on the free tier (see README).
--
-- A row is deleted with its file (the app deletes both). Deleting a chart
-- deletes the rows; the files are then orphaned and need a sweep — noted,
-- not automated here.
-- ============================================================================

-- ── 1. The bucket ──────────────────────────────────────────────────────────

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values ('chart-files', 'chart-files', false, 15728640,
        array['image/jpeg', 'image/png', 'image/webp', 'image/heic', 'application/pdf'])
on conflict (id) do nothing;

-- ── 2. The table ───────────────────────────────────────────────────────────

create table public.chart_attachments (
  id                  uuid primary key default gen_random_uuid(),
  clinic_id           uuid not null references public.clinics (id) on delete cascade,
  patient_id          uuid not null,
  appointment_id      uuid,
  kind                text not null default 'photo'
    constraint chart_attachments_kind_known check (kind in ('xray', 'photo', 'document')),
  storage_path        text not null unique,
  file_name           text not null
    constraint chart_attachments_file_name_length check (length(file_name) between 1 and 255),
  mime_type           text not null
    constraint chart_attachments_mime_known
      check (mime_type in ('image/jpeg', 'image/png', 'image/webp', 'image/heic', 'application/pdf')),
  size_bytes          bigint not null
    constraint chart_attachments_size_valid check (size_bytes between 1 and 15728640),
  caption             text
    constraint chart_attachments_caption_length check (length(caption) <= 500),
  taken_on            date,
  shared_with_patient boolean not null default false,
  created_by          uuid default auth.uid() references public.profiles (id) on delete set null,
  created_at          timestamptz not null default now(),
  updated_at          timestamptz not null default now(),
  constraint chart_attachments_patient_in_clinic
    foreign key (patient_id, clinic_id) references public.patients (id, clinic_id) on delete cascade,
  constraint chart_attachments_appointment_in_clinic
    foreign key (appointment_id, clinic_id) references public.appointments (id, clinic_id) on delete set null (appointment_id),
  -- The path names the clinic and the chart, so the storage policies can
  -- check the clinic from the path alone.
  constraint chart_attachments_path_matches
    check (storage_path like clinic_id::text || '/' || patient_id::text || '/%')
);

create index chart_attachments_patient_idx on public.chart_attachments (patient_id, created_at desc);

create trigger chart_attachments_set_updated_at
  before update on public.chart_attachments
  for each row execute function public.set_updated_at();

-- From a client: the author is the session's, and only the description of
-- the file may change afterwards — never where it is or whose it is.
create or replace function private.guard_chart_attachment()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if auth.uid() is null then
    return new;
  end if;
  if tg_op = 'INSERT' then
    new.created_by := auth.uid();
    new.created_at := now();
    if new.appointment_id is not null and not exists (
      select 1 from public.appointments a where a.id = new.appointment_id and a.patient_id = new.patient_id
    ) then
      raise exception 'That visit is not this patient''s.';
    end if;
  elsif (new.clinic_id, new.patient_id, new.storage_path, new.file_name, new.mime_type,
         new.size_bytes, new.created_by, new.created_at)
        is distinct from
        (old.clinic_id, old.patient_id, old.storage_path, old.file_name, old.mime_type,
         old.size_bytes, old.created_by, old.created_at) then
    raise exception 'Only the caption, kind, date, visit and sharing of a file can change.';
  end if;
  return new;
end;
$$;

revoke all on function private.guard_chart_attachment() from public, anon, authenticated;

create trigger chart_attachments_guard
  before insert or update on public.chart_attachments
  for each row execute function private.guard_chart_attachment();

-- ── 3. Row Level Security on the rows ──────────────────────────────────────

alter table public.chart_attachments enable row level security;

create policy chart_attachments_select_clinician on public.chart_attachments
  for select to authenticated using (private.is_clinician(clinic_id));
create policy chart_attachments_select_own on public.chart_attachments
  for select to authenticated
  using (shared_with_patient and patient_id in (select private.my_patient_ids()));
create policy chart_attachments_insert_clinician on public.chart_attachments
  for insert to authenticated with check (private.is_clinician(clinic_id));
create policy chart_attachments_update_clinician on public.chart_attachments
  for update to authenticated
  using (private.is_clinician(clinic_id)) with check (private.is_clinician(clinic_id));
create policy chart_attachments_delete_clinician on public.chart_attachments
  for delete to authenticated using (private.is_clinician(clinic_id));

-- ── 4. Row Level Security on the files ─────────────────────────────────────
-- Read: whoever can see the row. Write and delete: a clinician of the clinic
-- the path starts with. A file uploaded without a row is readable by nobody
-- and is removed by the app if the row fails.

create or replace function private.path_clinic(p_name text)
returns uuid
language plpgsql
immutable
set search_path = ''
as $$
begin
  return split_part(p_name, '/', 1)::uuid;
exception when invalid_text_representation then
  return null;
end;
$$;

grant execute on function private.path_clinic(text) to authenticated;

create policy chart_files_select on storage.objects
  for select to authenticated
  using (bucket_id = 'chart-files'
         and exists (select 1 from public.chart_attachments a where a.storage_path = name));

create policy chart_files_insert on storage.objects
  for insert to authenticated
  with check (bucket_id = 'chart-files' and private.is_clinician(private.path_clinic(name)));

create policy chart_files_delete on storage.objects
  for delete to authenticated
  using (bucket_id = 'chart-files' and private.is_clinician(private.path_clinic(name)));

-- ── 5. Audit ───────────────────────────────────────────────────────────────

create trigger audit_chart_attachments after insert or update or delete on public.chart_attachments
  for each row execute function private.audit_row('id');
