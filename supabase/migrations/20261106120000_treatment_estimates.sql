-- ============================================================================
-- health-platform · Treatment estimates
--
-- Before a long treatment (root canals, crowns, a bridge) a patient wants to
-- know what it will cost, and the clinic wants a yes before it starts. An
-- estimate is that quote: priced lines, usually drawn from the chart's
-- planned work, that the patient accepts or declines in their app. An
-- accepted one becomes a draft bill with the same lines.
--
--   treatment_estimates   one per quote
--   estimate_items        its lines: a service, a tooth, a description, a
--                         quantity and a price — the shape of invoice_items,
--                         so the lines carry over to a bill unchanged
--
--   draft ──send──→ sent ──accept──→ accepted ──to_invoice──→ (billed)
--     │               └──decline─→ declined
--     └───────── void (any time before it is void, with a reason) ─────────
--
-- Who:
--   write     the clinic's doctors, admins and front desk
--             (private.can_estimate). Lines change only while a draft.
--   send      the same; the patient is told (estimate_sent).
--   decide    the patient, on their own chart — or staff on their behalf,
--             when the patient says yes at the desk. Not after valid_until.
--             The front desk is told (estimate_decided).
--   to bill   whoever bills (private.can_bill): an accepted estimate becomes
--             a draft bill, once.
--   read      every staff member at the clinic; the patient, their own
--             once sent (never a draft, never a voided one).
--
-- Status, totals and stamps change only through the functions below; a
-- client may edit a draft's title, notes and validity, and its lines.
-- Everything is in the audit log, under billing.
-- ============================================================================

-- ── 1. Who writes them ─────────────────────────────────────────────────────

create or replace function private.can_estimate(p_clinic uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select private.is_clinician(p_clinic) or private.can_bill(p_clinic);
$$;

grant execute on function private.can_estimate(uuid) to authenticated;

-- ── 2. Tables ──────────────────────────────────────────────────────────────

create table public.treatment_estimates (
  id           uuid primary key default gen_random_uuid(),
  clinic_id    uuid not null references public.clinics (id) on delete cascade,
  patient_id   uuid not null,
  status       text not null default 'draft'
    constraint treatment_estimates_status_known
      check (status in ('draft', 'sent', 'accepted', 'declined', 'void')),
  -- "Upper right root canal and crown"
  title        text
    constraint treatment_estimates_title_length check (length(title) <= 200),
  notes        text
    constraint treatment_estimates_notes_length check (length(notes) <= 2000),
  -- The price holds until this day; after it the patient cannot accept.
  valid_until  date,
  total        numeric(12, 2) not null default 0,
  created_by   uuid default auth.uid() references public.profiles (id) on delete set null,
  created_at   timestamptz not null default now(),
  updated_at   timestamptz not null default now(),
  sent_at      timestamptz,
  sent_by      uuid references public.profiles (id) on delete set null,
  decided_at   timestamptz,
  decided_by   uuid references public.profiles (id) on delete set null,
  voided_at    timestamptz,
  voided_by    uuid references public.profiles (id) on delete set null,
  void_reason  text,
  invoice_id   uuid,
  constraint treatment_estimates_id_clinic_key unique (id, clinic_id),
  constraint treatment_estimates_patient_in_clinic
    foreign key (patient_id, clinic_id) references public.patients (id, clinic_id) on delete cascade,
  constraint treatment_estimates_invoice_in_clinic
    foreign key (invoice_id, clinic_id) references public.invoices (id, clinic_id)
);

create index treatment_estimates_patient_idx on public.treatment_estimates (patient_id, created_at desc);
create index treatment_estimates_clinic_idx on public.treatment_estimates (clinic_id, status);

create trigger treatment_estimates_set_updated_at
  before update on public.treatment_estimates
  for each row execute function public.set_updated_at();

create table public.estimate_items (
  id              uuid primary key default gen_random_uuid(),
  estimate_id     uuid not null,
  clinic_id       uuid not null,
  service_id      uuid,
  -- The planned chart entry this line prices, if any. Set null if the
  -- entry goes: the line keeps its words and price.
  dental_entry_id uuid references public.dental_chart_entries (id) on delete set null,
  tooth           smallint
    constraint estimate_items_tooth_fdi check (tooth is null or private.is_fdi_tooth(tooth)),
  description     text not null
    constraint estimate_items_description_present check (length(trim(description)) between 1 and 200),
  quantity        int not null default 1
    constraint estimate_items_quantity_valid check (quantity between 1 and 999),
  unit_price      numeric(12, 2) not null default 0
    constraint estimate_items_price_valid check (unit_price >= 0),
  amount          numeric(12, 2) generated always as (quantity * unit_price) stored,
  position        int not null default 0,
  created_at      timestamptz not null default now(),
  constraint estimate_items_estimate_in_clinic
    foreign key (estimate_id, clinic_id) references public.treatment_estimates (id, clinic_id) on delete cascade,
  constraint estimate_items_service_in_clinic
    foreign key (service_id, clinic_id) references public.services (id, clinic_id)
);

create index estimate_items_estimate_idx on public.estimate_items (estimate_id, position);

-- ── 3. Guards and the total ────────────────────────────────────────────────
-- `current_user = 'authenticated'`: a client. The functions below run as
-- their owner and move the status themselves.

create or replace function private.guard_estimate()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if current_user = 'authenticated' then
    if tg_op = 'INSERT' then
      new.status      := 'draft';
      new.total       := 0;
      new.created_by  := auth.uid();
      new.created_at  := now();
      new.sent_at     := null;  new.sent_by    := null;
      new.decided_at  := null;  new.decided_by := null;
      new.voided_at   := null;  new.voided_by  := null;  new.void_reason := null;
      new.invoice_id  := null;
    else
      if (new.clinic_id, new.patient_id, new.status, new.total, new.created_by, new.created_at,
          new.sent_at, new.sent_by, new.decided_at, new.decided_by,
          new.voided_at, new.voided_by, new.void_reason, new.invoice_id)
         is distinct from
         (old.clinic_id, old.patient_id, old.status, old.total, old.created_by, old.created_at,
          old.sent_at, old.sent_by, old.decided_at, old.decided_by,
          old.voided_at, old.voided_by, old.void_reason, old.invoice_id)
      then
        raise exception 'Send, decide or void an estimate with its buttons; its total is worked out for you.';
      end if;
      if old.status <> 'draft' then
        raise exception 'This estimate has been sent and can no longer be changed. Void it and write another.';
      end if;
    end if;
  end if;
  return new;
end;
$$;

revoke all on function private.guard_estimate() from public, anon, authenticated;

create trigger treatment_estimates_guard
  before insert or update on public.treatment_estimates
  for each row execute function private.guard_estimate();

create or replace function private.guard_estimate_item()
returns trigger
language plpgsql
set search_path = ''
as $$
declare
  v_status text;
begin
  select e.status into v_status from public.treatment_estimates e
   where e.id = case when tg_op = 'DELETE' then old.estimate_id else new.estimate_id end;
  -- Null: the estimate itself is being deleted, and its lines with it.
  if v_status is not null and v_status <> 'draft' then
    raise exception 'This estimate has been sent and can no longer be changed. Void it and write another.';
  end if;
  if tg_op = 'UPDATE' and new.estimate_id is distinct from old.estimate_id then
    raise exception 'A line cannot move to another estimate.';
  end if;
  if tg_op <> 'DELETE' and new.dental_entry_id is not null and not exists (
    select 1 from public.dental_chart_entries d
      join public.treatment_estimates e on e.id = new.estimate_id
     where d.id = new.dental_entry_id and d.patient_id = e.patient_id
  ) then
    raise exception 'That chart entry is not this patient''s.';
  end if;
  return case when tg_op = 'DELETE' then old else new end;
end;
$$;

revoke all on function private.guard_estimate_item() from public, anon, authenticated;

create trigger estimate_items_guard
  before insert or update or delete on public.estimate_items
  for each row execute function private.guard_estimate_item();

create or replace function private.estimate_items_changed()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_id uuid := case when tg_op = 'DELETE' then old.estimate_id else new.estimate_id end;
begin
  update public.treatment_estimates e
     set total = (select coalesce(sum(i.amount), 0) from public.estimate_items i where i.estimate_id = v_id)
   where e.id = v_id;
  return null;
end;
$$;

revoke all on function private.estimate_items_changed() from public, anon, authenticated;

create trigger estimate_items_refresh_total
  after insert or update or delete on public.estimate_items
  for each row execute function private.estimate_items_changed();

-- ── 4. Row Level Security ──────────────────────────────────────────────────

create or replace function private.my_estimate_ids()
returns setof uuid
language sql
stable
security definer
set search_path = ''
as $$
  select e.id from public.treatment_estimates e
   where e.patient_id in (select private.my_patient_ids())
     and e.status in ('sent', 'accepted', 'declined');
$$;

grant execute on function private.my_estimate_ids() to authenticated;

alter table public.treatment_estimates enable row level security;
alter table public.estimate_items enable row level security;

create policy treatment_estimates_select_staff on public.treatment_estimates
  for select to authenticated using (private.is_clinic_staff(clinic_id));
create policy treatment_estimates_select_own on public.treatment_estimates
  for select to authenticated using (id in (select private.my_estimate_ids()));
create policy treatment_estimates_insert_staff on public.treatment_estimates
  for insert to authenticated with check (private.can_estimate(clinic_id));
create policy treatment_estimates_update_staff on public.treatment_estimates
  for update to authenticated
  using (private.can_estimate(clinic_id)) with check (private.can_estimate(clinic_id));
create policy treatment_estimates_delete_draft on public.treatment_estimates
  for delete to authenticated using (private.can_estimate(clinic_id) and status = 'draft');

create policy estimate_items_select_staff on public.estimate_items
  for select to authenticated using (private.is_clinic_staff(clinic_id));
create policy estimate_items_select_own on public.estimate_items
  for select to authenticated using (estimate_id in (select private.my_estimate_ids()));
create policy estimate_items_write_staff on public.estimate_items
  for all to authenticated
  using (private.can_estimate(clinic_id)) with check (private.can_estimate(clinic_id));

-- ── 5. Moving it along ─────────────────────────────────────────────────────

alter table public.notification_mutes drop constraint notification_mutes_kind_check;
alter table public.notification_mutes add constraint notification_mutes_kind_check check (kind in (
  'booking_requested', 'visit_confirmed', 'visit_moved', 'visit_cancelled',
  'visit_reminder', 'patient_arrived', 'patient_note', 'invoice_issued',
  'prescription_written', 'estimate_sent', 'estimate_decided'
));

-- The estimate, if the caller may act on it as staff. Refuses otherwise.
create or replace function private.staff_estimate(p_id uuid)
returns public.treatment_estimates
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_e public.treatment_estimates;
begin
  select * into v_e from public.treatment_estimates where id = p_id;
  if v_e.id is null or not private.can_estimate(v_e.clinic_id) then
    raise exception 'Estimate not found.' using errcode = 'P0002';
  end if;
  return v_e;
end;
$$;

revoke all on function private.staff_estimate(uuid) from public, anon, authenticated;

create or replace function public.send_estimate(p_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_e       public.treatment_estimates := private.staff_estimate(p_id);
  v_slug    text;
  v_patient uuid;
begin
  if v_e.status <> 'draft' then
    raise exception 'Only a draft can be sent.';
  end if;
  if not exists (select 1 from public.estimate_items i where i.estimate_id = p_id) then
    raise exception 'Add at least one line before sending.';
  end if;
  if v_e.valid_until is not null and v_e.valid_until < current_date then
    raise exception 'The estimate''s validity has already passed.';
  end if;
  update public.treatment_estimates
     set status = 'sent', sent_at = now(), sent_by = auth.uid()
   where id = p_id;

  select c.slug into v_slug from public.clinics c where c.id = v_e.clinic_id;
  select pe.profile_id into v_patient
    from public.patients pt join public.persons pe on pe.id = pt.person_id
   where pt.id = v_e.patient_id;
  perform private.notify(v_patient, 'patient', v_e.clinic_id, 'estimate_sent',
    'You have a treatment estimate',
    coalesce(nullif(trim(v_e.title), '') || ' · ', '') || '₱' || to_char(v_e.total, 'FM999,999,990.00'),
    '/' || v_slug || '/estimates/' || p_id);
end;
$$;

create or replace function public.decide_estimate(p_id uuid, p_accept boolean)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_e    public.treatment_estimates;
  v_who  text;
  v_slug text;
  r      record;
begin
  select * into v_e from public.treatment_estimates where id = p_id;
  if v_e.id is null
     or not (private.can_estimate(v_e.clinic_id)
             or (v_e.status <> 'draft' and v_e.patient_id in (select private.my_patient_ids()))) then
    raise exception 'Estimate not found.' using errcode = 'P0002';
  end if;
  if v_e.status <> 'sent' then
    raise exception 'This estimate has already been %.', v_e.status;
  end if;
  if v_e.valid_until is not null and v_e.valid_until < current_date then
    raise exception 'This estimate is no longer valid. Ask the clinic for a new one.';
  end if;
  update public.treatment_estimates
     set status = case when p_accept then 'accepted' else 'declined' end,
         decided_at = now(), decided_by = auth.uid()
   where id = p_id;

  -- Tell the front desk when the patient decided it themself.
  if not private.can_estimate(v_e.clinic_id) then
    select pe.full_name into v_who
      from public.patients pt join public.persons pe on pe.id = pt.person_id
     where pt.id = v_e.patient_id;
    select c.slug into v_slug from public.clinics c where c.id = v_e.clinic_id;
    for r in
      select m.profile_id, m.role from public.clinic_memberships m
       where m.clinic_id = v_e.clinic_id and m.role in ('assistant', 'admin')
    loop
      perform private.notify(r.profile_id, r.role, v_e.clinic_id, 'estimate_decided',
        v_who || case when p_accept then ' accepted an estimate' else ' declined an estimate' end,
        coalesce(nullif(trim(v_e.title), '') || ' · ', '') || '₱' || to_char(v_e.total, 'FM999,999,990.00'),
        '/' || v_slug || '/patients/' || v_e.patient_id);
    end loop;
  end if;
end;
$$;

create or replace function public.void_estimate(p_id uuid, p_reason text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_e public.treatment_estimates := private.staff_estimate(p_id);
begin
  if v_e.status = 'void' then
    raise exception 'That estimate is already void.';
  end if;
  if p_reason is null or length(trim(p_reason)) = 0 then
    raise exception 'Say why it is being voided.';
  end if;
  update public.treatment_estimates
     set status = 'void', voided_at = now(), voided_by = auth.uid(), void_reason = trim(p_reason)
   where id = p_id;
end;
$$;

-- An accepted estimate as a draft bill with the same lines. Returns the
-- bill. Once per estimate.
create or replace function public.estimate_to_invoice(p_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_e       public.treatment_estimates;
  v_invoice uuid;
begin
  select * into v_e from public.treatment_estimates where id = p_id;
  if v_e.id is null or not private.can_bill(v_e.clinic_id) then
    raise exception 'Estimate not found.' using errcode = 'P0002';
  end if;
  if v_e.status <> 'accepted' then
    raise exception 'Only an accepted estimate can be billed.';
  end if;
  if v_e.invoice_id is not null then
    raise exception 'This estimate has already been billed.';
  end if;

  insert into public.invoices (clinic_id, patient_id, notes, created_by)
  values (v_e.clinic_id, v_e.patient_id,
          'From treatment estimate' || coalesce(': ' || nullif(trim(v_e.title), ''), ''),
          auth.uid())
  returning id into v_invoice;

  insert into public.invoice_items (invoice_id, clinic_id, service_id, description, quantity, unit_price)
  select v_invoice, i.clinic_id, i.service_id,
         i.description || case when i.tooth is not null and i.description not like '%' || i.tooth || '%'
                               then ' (tooth ' || i.tooth || ')' else '' end,
         i.quantity, i.unit_price
    from public.estimate_items i
   where i.estimate_id = p_id
   order by i.position, i.created_at;

  update public.treatment_estimates set invoice_id = v_invoice where id = p_id;
  return v_invoice;
end;
$$;

revoke all on function public.send_estimate(uuid) from public, anon;
revoke all on function public.decide_estimate(uuid, boolean) from public, anon;
revoke all on function public.void_estimate(uuid, text) from public, anon;
revoke all on function public.estimate_to_invoice(uuid) from public, anon;
grant execute on function public.send_estimate(uuid) to authenticated;
grant execute on function public.decide_estimate(uuid, boolean) to authenticated;
grant execute on function public.void_estimate(uuid, text) to authenticated;
grant execute on function public.estimate_to_invoice(uuid) to authenticated;

-- ── 6. Audit ───────────────────────────────────────────────────────────────

create trigger audit_treatment_estimates after insert or update or delete on public.treatment_estimates
  for each row execute function private.audit_row('id');
create trigger audit_estimate_items after insert or update or delete on public.estimate_items
  for each row execute function private.audit_row('id');
