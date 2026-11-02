-- ============================================================================
-- health-platform · Clinic reports
--
-- clinic_report(clinic, from, to): one admin-only read of how a run of days
-- went, for the admin app's Reports page. The ledger (ledger_summary,
-- 20260930120000) already answers "what money came in and went out"; this
-- answers "what work was done, by whom, and what it billed":
--
--   visits       every visit booked for those days, by status — so the page
--                can show completed, cancelled and the no-show rate
--   by_day       per day: visits (not cancelled), completed, no-shows, and
--                the money received that day
--   by_doctor    per doctor: visits, completed, no-shows, cancelled, and
--                what the bills issued in the range for their visits came to
--   by_service   per service: visits completed, the lines billed and their
--                amount. Line amounts are before the bill's discount, which
--                is per bill, not per line; `discounts` says how much that is.
--   new_patients charts opened at the clinic in the range (an imported chart
--                counts on the day it was imported)
--   billed / discounts / paid   the same figures as the ledger's gross,
--                discounts and paid, so the two pages agree
--
-- Days are the clinic's own (clinics.timezone), as in the ledger. Visits
-- count by the day they were booked for; bills by the day they were issued;
-- payments by the day they were received.
--
-- Security invoker, so RLS still decides what is read; the check up front
-- turns a non-admin's empty result into a plain refusal.
-- ============================================================================

create or replace function public.clinic_report(p_clinic_id uuid, p_from date, p_to date)
returns jsonb
language plpgsql
stable
security invoker
set search_path = ''
as $$
declare
  v_tz     text;
  v_result jsonb;
begin
  if not private.is_clinic_admin(p_clinic_id) then
    raise exception 'Only an admin can see reports.' using errcode = '42501';
  end if;
  if p_from > p_to then
    raise exception 'The report starts after it ends.' using errcode = '22023';
  end if;
  if p_to - p_from > 366 then
    raise exception 'A report covers at most a year.' using errcode = '22023';
  end if;
  select c.timezone into v_tz from public.clinics c where c.id = p_clinic_id;

  with visits as (
    select a.id, a.doctor_id, a.service_id, a.service_name, a.status::text as status,
           (a.scheduled_at at time zone v_tz)::date as day
      from public.appointments a
     where a.clinic_id = p_clinic_id
       and (a.scheduled_at at time zone v_tz)::date between p_from and p_to
  ),
  bills as (
    select v.id, v.appointment_id, v.total, v.discount_amount
      from public.invoices v
     where v.clinic_id = p_clinic_id
       and v.status in ('issued', 'paid')
       and (v.issued_at at time zone v_tz)::date between p_from and p_to
  ),
  lines as (
    select coalesce(s.name, i.description) as name, i.quantity, i.amount
      from bills b
      join public.invoice_items i on i.invoice_id = b.id
      left join public.services s on s.id = i.service_id
  ),
  paid as (
    select (p.received_at at time zone v_tz)::date as day, p.amount
      from public.payments p
     where p.clinic_id = p_clinic_id
       and p.voided_at is null
       and (p.received_at at time zone v_tz)::date between p_from and p_to
  ),
  days as (
    select d::date as day from generate_series(p_from, p_to, interval '1 day') d
  ),
  doctor_rows as (
    select d.id, d.full_name,
           count(vs.id) filter (where vs.status <> 'cancelled')  as visits,
           count(vs.id) filter (where vs.status = 'completed')   as completed,
           count(vs.id) filter (where vs.status = 'no_show')     as no_shows,
           count(vs.id) filter (where vs.status = 'cancelled')   as cancelled,
           (select coalesce(sum(b.total), 0)
              from bills b join public.appointments a on a.id = b.appointment_id
             where a.doctor_id = d.id)                          as billed
      from public.doctors d
      left join visits vs on vs.doctor_id = d.id
     where d.clinic_id = p_clinic_id
     group by d.id, d.full_name
  ),
  service_visits as (
    select coalesce(s.name, vs.service_name) as name, count(*) as completed
      from visits vs
      left join public.services s on s.id = vs.service_id
     where vs.status = 'completed'
     group by 1
  ),
  service_lines as (
    select name, sum(quantity) as quantity, sum(amount) as amount
      from lines group by name
  ),
  service_rows as (
    select coalesce(sv.name, sl.name) as name,
           coalesce(sv.completed, 0)  as completed,
           coalesce(sl.quantity, 0)   as quantity,
           coalesce(sl.amount, 0)     as amount
      from service_visits sv
      full join service_lines sl on sl.name = sv.name
  )
  select jsonb_build_object(
    'from',  p_from,
    'to',    p_to,
    'visits', jsonb_build_object(
      'total',     (select count(*) from visits),
      'by_status', (select coalesce(jsonb_object_agg(status, n), '{}'::jsonb)
                      from (select status, count(*) as n from visits group by status) x)
    ),
    'by_day', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'day',       dd.day,
               'visits',    (select count(*) from visits v where v.day = dd.day and v.status <> 'cancelled'),
               'completed', (select count(*) from visits v where v.day = dd.day and v.status = 'completed'),
               'no_shows',  (select count(*) from visits v where v.day = dd.day and v.status = 'no_show'),
               'paid',      (select coalesce(sum(p.amount), 0) from paid p where p.day = dd.day)
             ) order by dd.day), '[]'::jsonb)
        from days dd
    ),
    'by_doctor', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'doctor_id', r.id, 'name', r.full_name, 'visits', r.visits,
               'completed', r.completed, 'no_shows', r.no_shows,
               'cancelled', r.cancelled, 'billed', r.billed
             ) order by r.billed desc, r.visits desc, r.full_name), '[]'::jsonb)
        from doctor_rows r
       -- A doctor with nothing in the range is left out.
       where r.visits + r.cancelled > 0 or r.billed > 0
    ),
    'by_service', (
      select coalesce(jsonb_agg(jsonb_build_object(
               'name', r.name, 'completed', r.completed,
               'quantity', r.quantity, 'amount', r.amount
             ) order by r.amount desc, r.completed desc, r.name), '[]'::jsonb)
        from service_rows r
    ),
    'new_patients', (
      select count(*) from public.patients pt
       where pt.clinic_id = p_clinic_id
         and (pt.created_at at time zone v_tz)::date between p_from and p_to
    ),
    'billed',    (select coalesce(sum(total), 0) from bills),
    'discounts', (select coalesce(sum(discount_amount), 0) from bills),
    'bill_count',(select count(*) from bills),
    'paid',      (select coalesce(sum(amount), 0) from paid)
  ) into v_result;

  return v_result;
end;
$$;

revoke all on function public.clinic_report(uuid, date, date) from public, anon;
grant execute on function public.clinic_report(uuid, date, date) to authenticated;
