-- ============================================================================
-- health-platform · closing the day, and two numbers the books need
--
-- 1. invoices.discount_id_number. The senior citizen (RA 9994) and PWD
--    (RA 10754) discounts are given against an ID, and the clinic has to be
--    able to show whose. It locks with the rest of the bill when the bill is
--    issued.
--
-- 2. payments.receipt_number. The number on the BIR-registered receipt the
--    clinic wrote for the payment. This system does not issue official
--    receipts; it remembers which one goes with which payment. The desk may
--    write the receipt after taking the money, so the number can be added or
--    corrected later through set_payment_receipt — the only thing about a
--    payment that can. Not unique: one receipt can cover a payment split
--    between cash and GCash.
--
-- 3. day_close(clinic, date): what the front desk checks before going home.
--    Money received by method, against what should be in the drawer; and the
--    loose ends — visits nobody closed, visits seen but not billed, bills
--    left unpaid, payments voided.
-- ============================================================================

-- ── 1. The ID behind a discount ─────────────────────────────────────────────

alter table public.invoices
  add column discount_id_number text
    constraint invoices_discount_id_length check (length(discount_id_number) <= 60);

-- As before, and the ID number locks with the discount.
create or replace function private.guard_invoice()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if current_user = 'authenticated' then
    if tg_op = 'INSERT' then
      new.status      := 'draft';
      new.number      := null;
      new.subtotal    := 0;
      new.amount_paid := 0;
      new.issued_at   := null;  new.issued_by := null;
      new.voided_at   := null;  new.voided_by := null;  new.void_reason := null;
      new.created_by  := auth.uid();
      new.created_at  := now();
    else
      if (new.clinic_id, new.patient_id, new.appointment_id, new.number, new.status,
          new.subtotal, new.amount_paid, new.issued_at, new.issued_by,
          new.voided_at, new.voided_by, new.void_reason, new.created_by, new.created_at)
         is distinct from
         (old.clinic_id, old.patient_id, old.appointment_id, old.number, old.status,
          old.subtotal, old.amount_paid, old.issued_at, old.issued_by,
          old.voided_at, old.voided_by, old.void_reason, old.created_by, old.created_at)
      then
        raise exception 'Issue, pay or void a bill with its buttons; its totals are worked out for you.';
      end if;
      if old.status <> 'draft'
         and (new.discount_amount, new.discount_reason, new.discount_id_number)
             is distinct from (old.discount_amount, old.discount_reason, old.discount_id_number) then
        raise exception 'This bill has been issued and can no longer be changed. Void it and bill again.';
      end if;
    end if;
  end if;

  new.total := new.subtotal - new.discount_amount;
  if new.total < 0 then
    raise exception 'The discount is more than the bill.' using errcode = '23514';
  end if;
  return new;
end;
$$;

revoke all on function private.guard_invoice() from public, anon, authenticated;

-- ── 2. The receipt behind a payment ─────────────────────────────────────────

alter table public.payments
  add column receipt_number text
    constraint payments_receipt_number_length check (length(receipt_number) <= 40);

create or replace function public.set_payment_receipt(p_payment_id uuid, p_number text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_pay public.payments;
begin
  select * into v_pay from public.payments where id = p_payment_id for update;
  if not found or not private.can_bill(v_pay.clinic_id) then
    raise exception 'Payment not found.' using errcode = 'P0002';
  end if;
  if v_pay.voided_at is not null then
    raise exception 'This payment was voided.' using errcode = 'P0001';
  end if;
  if length(btrim(p_number)) > 40 then
    raise exception 'That receipt number is too long.' using errcode = 'P0001';
  end if;
  update public.payments set receipt_number = nullif(btrim(p_number), '')
   where id = p_payment_id;
end;
$$;

revoke all on function public.set_payment_receipt(uuid, text) from public, anon;
grant execute on function public.set_payment_receipt(uuid, text) to authenticated;

-- ── 3. The day ──────────────────────────────────────────────────────────────
-- Security definer so it can name who voided a payment (profiles are not
-- readable across accounts); the check below is what decides who may ask.
-- Every query is held to p_clinic_id.

create or replace function public.day_close(p_clinic_id uuid, p_date date)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_tz     text;
  v_from   timestamptz;
  v_to     timestamptz;
  v_result jsonb;
begin
  if not private.can_bill(p_clinic_id) then
    raise exception 'Only the front desk and admins can close the day.' using errcode = '42501';
  end if;
  if p_date is null then
    raise exception 'Pick a day.' using errcode = 'P0001';
  end if;
  select c.timezone into v_tz from public.clinics c where c.id = p_clinic_id;
  v_from := p_date::timestamp at time zone v_tz;
  v_to   := (p_date + 1)::timestamp at time zone v_tz;

  with paid as (
    select p.method, p.amount, p.receipt_number
      from public.payments p
     where p.clinic_id = p_clinic_id and p.voided_at is null
       and p.received_at >= v_from and p.received_at < v_to
  ),
  spent as (
    select e.method, e.amount
      from public.expenses e
     where e.clinic_id = p_clinic_id and e.voided_at is null and e.spent_on = p_date
  ),
  visits as (
    select a.id, a.status, a.scheduled_at, a.service_name, pe.full_name as patient_name,
           d.full_name as doctor_name, a.imported,
           (select i.status from public.invoices i
             where i.appointment_id = a.id and i.status <> 'void') as bill_status
      from public.appointments a
      join public.patients pt on pt.id = a.patient_id
      join public.persons  pe on pe.id = pt.person_id
      join public.doctors  d  on d.id = a.doctor_id
     where a.clinic_id = p_clinic_id and a.scheduled_at >= v_from and a.scheduled_at < v_to
  )
  select jsonb_build_object(
    'date', p_date,
    'collected',      (select coalesce(sum(amount), 0) from paid),
    'payment_count',  (select count(*) from paid),
    'by_method',      coalesce((select jsonb_object_agg(m.method::text,
                                         jsonb_build_object('total', m.total, 'count', m.n))
                                  from (select method, sum(amount) as total, count(*) as n
                                          from paid group by method) m), '{}'::jsonb),
    'no_receipt_count', (select count(*) from paid where receipt_number is null),
    'expenses',       (select coalesce(sum(amount), 0) from spent),
    'cash_expenses',  (select coalesce(sum(amount), 0) from spent where method = 'cash'),
    'visit_count',    (select count(*) from visits where status not in ('cancelled', 'no_show')),
    'completed_count', (select count(*) from visits where status = 'completed'),
    'no_show_count',  (select count(*) from visits where status = 'no_show'),
    'cancelled_count', (select count(*) from visits where status = 'cancelled'),
    'open_visits', coalesce((
      select jsonb_agg(jsonb_build_object('id', id, 'patient_name', patient_name, 'service_name', service_name,
                                          'doctor_name', doctor_name, 'scheduled_at', scheduled_at, 'status', status)
                       order by scheduled_at)
        from visits where status in ('pending', 'confirmed', 'arrived', 'in_consultation')), '[]'::jsonb),
    -- Seen, but no bill, or one still in draft. History brought in from a
    -- file is not the desk's to bill.
    'unbilled_visits', coalesce((
      select jsonb_agg(jsonb_build_object('id', id, 'patient_name', patient_name, 'service_name', service_name,
                                          'doctor_name', doctor_name, 'scheduled_at', scheduled_at, 'status', status,
                                          'has_draft', bill_status is not null)
                       order by scheduled_at)
        from visits
       where status = 'completed' and not imported
         and (bill_status is null or bill_status = 'draft')), '[]'::jsonb),
    'unpaid_bills', coalesce((
      select jsonb_agg(jsonb_build_object('id', i.id, 'number', i.number, 'patient_name', pe.full_name,
                                          'total', i.total, 'balance', i.balance)
                       order by i.issued_at)
        from public.invoices i
        join public.patients pt on pt.id = i.patient_id
        join public.persons  pe on pe.id = pt.person_id
       where i.clinic_id = p_clinic_id and i.status = 'issued'
         and i.issued_at >= v_from and i.issued_at < v_to), '[]'::jsonb),
    -- By the day it was voided, whichever day it was received: that is when
    -- the drawer changed.
    'voided_payments', coalesce((
      select jsonb_agg(jsonb_build_object('id', p.id, 'invoice_id', i.id, 'number', i.number,
                                          'patient_name', pe.full_name, 'amount', p.amount, 'method', p.method,
                                          'reason', p.void_reason, 'voided_by', pr.full_name,
                                          'received_at', p.received_at, 'voided_at', p.voided_at)
                       order by p.voided_at)
        from public.payments p
        join public.invoices i on i.id = p.invoice_id
        join public.patients pt on pt.id = i.patient_id
        join public.persons  pe on pe.id = pt.person_id
        left join public.profiles pr on pr.id = p.voided_by
       where p.clinic_id = p_clinic_id
         and p.voided_at >= v_from and p.voided_at < v_to), '[]'::jsonb),
    'new_patients', coalesce((
      select jsonb_agg(jsonb_build_object('id', pt.id, 'name', pe.full_name) order by pt.created_at)
        from public.patients pt
        join public.persons pe on pe.id = pt.person_id
       where pt.clinic_id = p_clinic_id
         and pt.created_at >= v_from and pt.created_at < v_to), '[]'::jsonb)
  ) into v_result;
  return v_result;
end;
$$;

revoke all on function public.day_close(uuid, date) from public, anon;
grant execute on function public.day_close(uuid, date) to authenticated;
