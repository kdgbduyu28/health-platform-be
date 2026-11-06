-- ============================================================================
-- health-platform · Recall reminders
--
-- The patient list already flags charts "for recall": the last completed
-- visit is more than the clinic's recall interval ago (clinics.recall_months)
-- and nothing is booked. This lets the front desk remind all of them at
-- once, in the app (and by push), instead of phoning down the list.
--
--   send_recall_reminders(clinic, dry_run)
--     dry_run true   how many would be reminded now — for the confirm
--     dry_run false  reminds them; answers how many
--
-- Who is reminded: charts flagged for recall that have an account to tell
-- (a walk-in without one is skipped — call them) and were not reminded in
-- the last 30 days. They can mute it (kind `recall_due`).
--
-- Who may: the front desk and admins (private.can_bill).
--
-- `recall_reminders` remembers when each chart was last reminded. It is
-- plumbing, like the reminder stamp on appointments: not in the audit log,
-- not readable by clients.
-- ============================================================================

create table public.recall_reminders (
  patient_id uuid primary key references public.patients (id) on delete cascade,
  clinic_id  uuid not null references public.clinics (id) on delete cascade,
  sent_at    timestamptz not null default now()
);

alter table public.recall_reminders enable row level security;
revoke all on public.recall_reminders from anon, authenticated;

alter table public.notification_mutes drop constraint notification_mutes_kind_check;
alter table public.notification_mutes add constraint notification_mutes_kind_check check (kind in (
  'booking_requested', 'visit_confirmed', 'visit_moved', 'visit_cancelled',
  'visit_reminder', 'patient_arrived', 'patient_note', 'invoice_issued',
  'prescription_written', 'estimate_sent', 'estimate_decided', 'recall_due'
));

create or replace function public.send_recall_reminders(p_clinic_id uuid, p_dry_run boolean default false)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_months int;
  v_slug   text;
  v_name   text;
  v_n      int := 0;
  r        record;
begin
  if not private.can_bill(p_clinic_id) then
    raise exception 'Only the front desk and admins can send recall reminders.' using errcode = '42501';
  end if;
  select c.recall_months, c.slug, c.name into v_months, v_slug, v_name
    from public.clinics c where c.id = p_clinic_id;

  for r in
    select pt.id as patient_id, pe.profile_id, v.last_visit_at
      from public.patients pt
      join public.persons pe on pe.id = pt.person_id
      cross join lateral (
        select max(a.scheduled_at) filter (where a.status = 'completed') as last_visit_at,
               count(*) filter (where a.scheduled_at > now()
                                  and a.status not in ('cancelled', 'no_show')) as upcoming
          from public.appointments a
         where a.patient_id = pt.id
      ) v
     where pt.clinic_id = p_clinic_id
       and pe.profile_id is not null
       and v.last_visit_at < now() - make_interval(months => v_months)
       and v.upcoming = 0
       and not exists (
         select 1 from public.recall_reminders rr
          where rr.patient_id = pt.id and rr.sent_at > now() - interval '30 days')
  loop
    v_n := v_n + 1;
    if not p_dry_run then
      perform private.notify(r.profile_id, 'patient', p_clinic_id, 'recall_due',
        'Time for your check-up',
        'Your last visit to ' || v_name || ' was '
          || to_char(r.last_visit_at, 'FMMonth YYYY') || '. Book your next one in the app.',
        '/' || v_slug || '/book');
      insert into public.recall_reminders (patient_id, clinic_id, sent_at)
      values (r.patient_id, p_clinic_id, now())
      on conflict (patient_id) do update set sent_at = excluded.sent_at;
    end if;
  end loop;
  return v_n;
end;
$$;

revoke all on function public.send_recall_reminders(uuid, boolean) from public, anon;
grant execute on function public.send_recall_reminders(uuid, boolean) to authenticated;
