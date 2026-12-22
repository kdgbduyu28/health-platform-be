-- ============================================================================
-- health-platform · the recall list, archiving, and spotting duplicates
--
-- 1. Archiving. A patient who moved away, or was entered by mistake, stays
--    on the list and in every recall count for ever. Archiving hides a chart
--    from the patient list, its counts and recalls; nothing is deleted, and
--    the "Archived" filter brings it back. A new visit un-archives it by
--    itself: they came back.
--
-- 2. Recalls. "For recall" was one rule for everyone: the last visit is more
--    than clinics.recall_months ago. A service can now have its own interval
--    (services.recall_months), so braces come back monthly while cleaning is
--    every six. private.recall_due works out who is due and when, and the
--    patient list, the reminders and the new list all read it, so they never
--    disagree. recall_list is the front desk's call list; what was done
--    about each is kept in recall_followups.
--
-- 3. find_possible_duplicates. The front desk was only warned about a
--    duplicate in the walk-in booking. Now any form can ask before it saves.
-- ============================================================================

-- ── 1. Archiving ────────────────────────────────────────────────────────────

alter table public.patients
  add column archived_at timestamptz,
  add column archived_by uuid references public.profiles (id) on delete set null;

create index patients_archived_by_idx on public.patients (archived_by) where archived_by is not null;

-- Security invoker: patients_update_treating_staff decides whose chart it is.
create or replace function public.set_patient_archived(p_patient_id uuid, p_archived boolean)
returns void
language plpgsql
security invoker
set search_path = ''
as $$
declare
  v_clinic uuid;
begin
  select pt.clinic_id into v_clinic from public.patients pt where pt.id = p_patient_id;
  if v_clinic is null or not private.is_clinic_staff(v_clinic) then
    raise exception 'Patient not found.' using errcode = 'P0002';
  end if;
  if p_archived and exists (
    select 1 from public.appointments a
     where a.patient_id = p_patient_id and a.scheduled_at > now()
       and a.status not in ('cancelled', 'no_show', 'completed')) then
    raise exception 'This patient has an upcoming visit. Cancel it before archiving them.' using errcode = 'P0001';
  end if;
  update public.patients
     set archived_at = case when p_archived then coalesce(archived_at, now()) end,
         archived_by = case when p_archived then coalesce(archived_by, auth.uid()) end
   where id = p_patient_id;
end;
$$;

revoke all on function public.set_patient_archived(uuid, boolean) from public, anon;
grant execute on function public.set_patient_archived(uuid, boolean) to authenticated;

create or replace function private.unarchive_on_visit()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if not new.imported then
    update public.patients set archived_at = null, archived_by = null
     where id = new.patient_id and archived_at is not null;
  end if;
  return null;
end;
$$;

revoke all on function private.unarchive_on_visit() from public, anon, authenticated;

create trigger appointments_unarchive_patient
  after insert on public.appointments
  for each row execute function private.unarchive_on_visit();

-- ── 2. Recalls ──────────────────────────────────────────────────────────────

alter table public.services
  add column recall_months smallint
    constraint services_recall_months_valid check (recall_months between 1 and 60);

comment on column public.services.recall_months is
  'Months until a patient is due back after this service. Null: the clinic''s own interval (clinics.recall_months).';

-- One row a chart: the last thing the desk did about its recall. It counts
-- only until the patient's next visit, which starts a new round.
create table public.recall_followups (
  patient_id    uuid primary key,
  clinic_id     uuid not null,
  contacted_at  timestamptz,
  contacted_by  uuid references public.profiles (id) on delete set null,
  note          text constraint recall_followups_note_length check (length(note) <= 500),
  dismissed_at  timestamptz,
  dismissed_by  uuid references public.profiles (id) on delete set null,
  constraint recall_followups_chart_matches_clinic
    foreign key (patient_id, clinic_id) references public.patients (id, clinic_id) on delete cascade
);

create index recall_followups_clinic_idx    on public.recall_followups (clinic_id);
create index recall_followups_contacted_idx on public.recall_followups (contacted_by);
create index recall_followups_dismissed_idx on public.recall_followups (dismissed_by);

-- Read and written only through the functions below.
alter table public.recall_followups enable row level security;
create policy mfa_required on public.recall_followups
  as restrictive for all to authenticated
  using ((select private.mfa_satisfied())) with check ((select private.mfa_satisfied()));
revoke all on public.recall_followups from public, anon, authenticated;

-- Who is due back, and when: one row a chart, the soonest of
--   - each service with its own interval, counted from the last time they
--     had that service, and
--   - the clinic's interval, counted from their last visit, unless that
--     visit's service has its own.
-- So a filling in June does not push back the cleaning due in July.
-- Archived charts and dismissed recalls are left out. Empty for anyone who
-- is not on the clinic's staff.
create or replace function private.recall_due(p_clinic_id uuid)
returns table (patient_id uuid, due_at timestamptz, service_name text, last_visit_at timestamptz)
language sql
stable
security definer
set search_path = ''
as $$
  with visits as (
    select a.patient_id, a.service_id, a.service_name, a.scheduled_at, s.recall_months as own_months
      from public.appointments a
      join public.patients pt on pt.id = a.patient_id
      left join public.services s on s.id = a.service_id
     where a.clinic_id = p_clinic_id
       and a.status = 'completed'
       and pt.archived_at is null
       and private.is_clinic_staff(p_clinic_id)
  ),
  latest as (
    select distinct on (v.patient_id) v.*
      from visits v order by v.patient_id, v.scheduled_at desc
  ),
  by_service as (
    select distinct on (v.patient_id, v.service_id) v.*
      from visits v where v.own_months is not null
     order by v.patient_id, v.service_id, v.scheduled_at desc
  ),
  candidates as (
    select b.patient_id, b.service_name, b.scheduled_at,
           b.scheduled_at + make_interval(months => b.own_months::int) as due_at
      from by_service b
    union all
    select l.patient_id, l.service_name, l.scheduled_at,
           l.scheduled_at + make_interval(months => c.recall_months::int)
      from latest l
      join public.clinics c on c.id = p_clinic_id
     where l.own_months is null
  )
  select distinct on (c.patient_id) c.patient_id, c.due_at, c.service_name, l.scheduled_at
    from candidates c
    join latest l on l.patient_id = c.patient_id
    left join public.recall_followups f on f.patient_id = c.patient_id
   where f.dismissed_at is null or f.dismissed_at < l.scheduled_at
   order by c.patient_id, c.due_at;
$$;

revoke all on function private.recall_due(uuid) from public, anon;
grant execute on function private.recall_due(uuid) to authenticated;

-- The call list: everyone due by p_days from now, soonest first. With a visit
-- booked they stay on it (next_visit_at), so the desk sees the call worked;
-- if that visit is cancelled they are simply due again.
create or replace function public.recall_list(p_clinic_id uuid, p_days int default 30)
returns jsonb
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_out jsonb;
begin
  if not private.can_bill(p_clinic_id) then
    raise exception 'Only the front desk and admins can work the recall list.' using errcode = '42501';
  end if;

  select coalesce(jsonb_agg(x.row order by x.due_at, x.name), '[]'::jsonb) into v_out
    from (
      select r.due_at, lower(pe.full_name) as name,
             jsonb_build_object(
               'patient',       to_jsonb(pt) || jsonb_build_object('person', to_jsonb(pe)),
               'due_at',        r.due_at,
               'service_name',  r.service_name,
               'last_visit_at', r.last_visit_at,
               'next_visit_at', n.next_visit_at,
               'contacted_at',  case when f.contacted_at > r.last_visit_at then f.contacted_at end,
               'contacted_by',  case when f.contacted_at > r.last_visit_at then pr.full_name end,
               'note',          case when f.contacted_at > r.last_visit_at then f.note end,
               'reminded_at',   case when rr.sent_at > r.last_visit_at then rr.sent_at end,
               'has_account',   pe.profile_id is not null) as row
        from private.recall_due(p_clinic_id) r
        join public.patients pt on pt.id = r.patient_id
        join public.persons  pe on pe.id = pt.person_id
        left join public.recall_followups f  on f.patient_id = r.patient_id
        left join public.profiles         pr on pr.id = f.contacted_by
        left join public.recall_reminders rr on rr.patient_id = r.patient_id
        cross join lateral (
          select min(a.scheduled_at) as next_visit_at
            from public.appointments a
           where a.patient_id = r.patient_id and a.scheduled_at > now()
             and a.status not in ('cancelled', 'no_show')
        ) n
       where r.due_at < now() + make_interval(days => greatest(0, least(coalesce(p_days, 30), 365)))
       order by r.due_at
       limit 1000
    ) x;
  return v_out;
end;
$$;

-- What the desk did: 'contacted' (with a note), 'dismissed' (until their
-- next visit), or 'clear', which undoes both.
create or replace function public.set_recall_followup(p_patient_id uuid, p_action text, p_note text default null)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_clinic uuid;
begin
  select pt.clinic_id into v_clinic from public.patients pt where pt.id = p_patient_id;
  if v_clinic is null or not private.can_bill(v_clinic) then
    raise exception 'Patient not found.' using errcode = 'P0002';
  end if;
  if length(p_note) > 500 then
    raise exception 'Keep the note under 500 characters.' using errcode = 'P0001';
  end if;

  if p_action = 'contacted' then
    insert into public.recall_followups as f (patient_id, clinic_id, contacted_at, contacted_by, note)
    values (p_patient_id, v_clinic, now(), auth.uid(), nullif(btrim(p_note), ''))
    on conflict (patient_id) do update
      set contacted_at = excluded.contacted_at, contacted_by = excluded.contacted_by, note = excluded.note;
  elsif p_action = 'dismissed' then
    insert into public.recall_followups as f (patient_id, clinic_id, dismissed_at, dismissed_by)
    values (p_patient_id, v_clinic, now(), auth.uid())
    on conflict (patient_id) do update
      set dismissed_at = excluded.dismissed_at, dismissed_by = excluded.dismissed_by;
  elsif p_action = 'clear' then
    delete from public.recall_followups where patient_id = p_patient_id;
  else
    raise exception 'unknown recall action %', coalesce(p_action, 'null') using errcode = '22023';
  end if;
end;
$$;

revoke all on function public.recall_list(uuid, int)                 from public, anon;
revoke all on function public.set_recall_followup(uuid, text, text)  from public, anon;
grant execute on function public.recall_list(uuid, int)                to authenticated;
grant execute on function public.set_recall_followup(uuid, text, text) to authenticated;

-- As before, but due by private.recall_due. Someone the desk already reached
-- in the last 30 days is not also sent a notice.
create or replace function public.send_recall_reminders(p_clinic_id uuid, p_dry_run boolean default false)
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_slug   text;
  v_name   text;
  v_n      int := 0;
  r        record;
begin
  if not private.can_bill(p_clinic_id) then
    raise exception 'Only the front desk and admins can send recall reminders.' using errcode = '42501';
  end if;
  select c.slug, c.name into v_slug, v_name
    from public.clinics c where c.id = p_clinic_id;

  for r in
    select d.patient_id, pe.profile_id, d.last_visit_at
      from private.recall_due(p_clinic_id) d
      join public.patients pt on pt.id = d.patient_id
      join public.persons pe on pe.id = pt.person_id
     where pe.profile_id is not null
       and d.due_at < now()
       and not exists (
         select 1 from public.appointments a
          where a.patient_id = d.patient_id and a.scheduled_at > now()
            and a.status not in ('cancelled', 'no_show'))
       and not exists (
         select 1 from public.recall_reminders rr
          where rr.patient_id = d.patient_id and rr.sent_at > now() - interval '30 days')
       and not exists (
         select 1 from public.recall_followups f
          where f.patient_id = d.patient_id and f.contacted_at > now() - interval '30 days')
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

-- As in 20261004120000, with archived charts left out unless the 'archived'
-- filter asks for them (and then only those), and "recall" read from
-- private.recall_due.
create or replace function public.search_patients(
  p_clinic_id uuid,
  p_query     text    default null,
  p_limit     int     default 30,
  p_offset    int     default 0,
  p_filters   text[]  default null,
  p_sort      text    default 'name',
  p_desc      boolean default false
)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  with q as (
    select
      -- LIKE wildcards in what someone typed are literal characters.
      replace(replace(replace(nullif(btrim(p_query), ''),
        '\', '\\'), '%', '\%'), '_', '\_')    as pattern,
      private.local_digits(p_query)            as digits,
      'archived' = any (coalesce(p_filters, '{}')) as archived
  ),
  matches as (
    select pt.id, pt, pe
    from public.patients pt
    join public.persons pe on pe.id = pt.person_id
    cross join q
    where pt.clinic_id = p_clinic_id
      and (pt.archived_at is not null) = q.archived
      and (q.pattern is null
           or pe.full_name ilike '%' || q.pattern || '%'
           or pe.email     ilike '%' || q.pattern || '%'
           or pt.chart_number ilike '%' || q.pattern || '%'
           -- Three digits before a number search kicks in: "1" matches
           -- everyone.
           or (length(q.digits) >= 3
               and private.local_digits(pe.phone) like '%' || q.digits || '%'))
  ),
  stats as (
    select
      m.id, m.pt, m.pe,
      v.completed_visits, v.first_visit_at, v.last_visit_at, v.next_visit_at,
      l.last_status, l.last_service, l.last_doctor,
      b.balance, b.oldest_unpaid_at,
      d.planned_count,
      case when (m.pe).date_of_birth is null then null
           else extract(year from age(current_date, (m.pe).date_of_birth))::int
      end as age
    from matches m
    cross join lateral (
      select
        count(*) filter (where a.status = 'completed')            as completed_visits,
        min(a.scheduled_at) filter (where a.status = 'completed')  as first_visit_at,
        max(a.scheduled_at) filter (where a.status = 'completed')  as last_visit_at,
        min(a.scheduled_at) filter (
          where a.scheduled_at > now()
            and a.status not in ('cancelled', 'no_show'))         as next_visit_at
      from public.appointments a
      where a.patient_id = m.id
    ) v
    -- How the most recent visit that is over turned out.
    left join lateral (
      select a.status, a.service_name, dr.full_name
      from public.appointments a
      join public.doctors dr on dr.id = a.doctor_id
      where a.patient_id = m.id
        and a.scheduled_at <= now()
        and a.status in ('completed', 'no_show')
      order by a.scheduled_at desc
      limit 1
    ) l (last_status, last_service, last_doctor) on true
    cross join lateral (
      select
        coalesce(sum(i.balance), 0)                                 as balance,
        min(coalesce(i.issued_at, i.created_at)) filter (where i.balance > 0)
                                                                    as oldest_unpaid_at
      from public.invoices i
      where i.patient_id = m.id and i.status = 'issued'
    ) b
    cross join lateral (
      select count(*) as planned_count
      from public.dental_chart_entries e
      where e.patient_id = m.id and e.status = 'planned'
    ) d
  ),
  attention as (
    select s.*,
      array_remove(array[
        case when s.planned_count > 0 and s.next_visit_at is null
             then 'unbooked_plan' end,
        case when s.last_status = 'no_show' then 'no_show' end,
        case when s.oldest_unpaid_at < now() - interval '30 days'
             then 'overdue_balance' end
      ], null) as reasons
    from stats s
  ),
  flagged as (
    select a.*,
      array_remove(array[
        case when r.due_at < now() and a.next_visit_at is null
              and (a.pt).archived_at is null then 'recall' end,
        case when a.balance > 0 then 'balance' end,
        case when coalesce(btrim((a.pe).phone), '') = ''
              and coalesce(btrim((a.pe).email), '') = '' then 'no_contact' end,
        case when cardinality(a.reasons) > 0 then 'attention' end,
        case when a.age < 18 then 'pedia' when a.age >= 18 then 'adult' end,
        case when (a.pt).archived_at is not null then 'archived' end
      ], null) as flags
    from attention a
    left join private.recall_due(p_clinic_id) r on r.patient_id = a.id
  ),
  filtered as (
    select f.*,
      case coalesce(p_sort, 'name')
        when 'last_visit'  then extract(epoch from f.last_visit_at)
        when 'first_visit' then extract(epoch from f.first_visit_at)
        when 'next_visit'  then extract(epoch from f.next_visit_at)
        when 'balance'     then f.balance
        when 'visits'      then f.completed_visits::numeric
        when 'age'         then f.age::numeric
      end as sort_key
    from flagged f
    where p_filters is null or f.flags @> p_filters
  ),
  ordered as (
    select f.*,
      row_number() over (
        order by
          case when not coalesce(p_desc, false) then f.sort_key end asc nulls last,
          case when coalesce(p_desc, false)     then f.sort_key end desc nulls last,
          case when coalesce(p_desc, false) and coalesce(p_sort, 'name') = 'name'
               then lower((f.pe).full_name) end desc,
          lower((f.pe).full_name), f.id
      ) as rn
    from filtered f
  )
  select jsonb_build_object(
    'total', (select count(*) from filtered),
    'counts', (
      select jsonb_build_object(
        'all',        count(*),
        'recall',     count(*) filter (where 'recall'     = any(flags)),
        'balance',    count(*) filter (where 'balance'    = any(flags)),
        'no_contact', count(*) filter (where 'no_contact' = any(flags)),
        'attention',  count(*) filter (where 'attention'  = any(flags)),
        'pedia',      count(*) filter (where 'pedia'      = any(flags)),
        'adult',      count(*) filter (where 'adult'      = any(flags)),
        'archived',   (select count(*) from public.patients p
                        where p.clinic_id = p_clinic_id and p.archived_at is not null))
      from flagged),
    'patients', coalesce((
      select jsonb_agg(
        to_jsonb(o.pt)
          || jsonb_build_object(
               'person',             to_jsonb(o.pe),
               'completed_visits',   o.completed_visits,
               'first_visit_at',     o.first_visit_at,
               'last_visit_at',      o.last_visit_at,
               'next_visit_at',      o.next_visit_at,
               'last_visit_status',  o.last_status,
               'last_visit_service', o.last_service,
               'last_visit_doctor',  o.last_doctor,
               'balance',            o.balance,
               'planned_count',      o.planned_count,
               'age',                o.age,
               'flags',              to_jsonb(o.flags),
               'attention',          to_jsonb(o.reasons))
        order by o.rn)
      from ordered o
      where o.rn >  greatest(coalesce(p_offset, 0), 0)
        and o.rn <= greatest(coalesce(p_offset, 0), 0)
                    + greatest(1, least(coalesce(p_limit, 30), 100))), '[]'::jsonb));
$$;

-- ── 3. Possible duplicates ──────────────────────────────────────────────────

-- "  Ana   CRUZ " and "ana cruz" are the same name.
create or replace function private.name_key(p text)
returns text
language sql
immutable
set search_path = ''
as $$
  select lower(regexp_replace(btrim(coalesce(p, '')), '\s+', ' ', 'g'));
$$;

grant execute on function private.name_key(text) to authenticated;

-- Charts here that may be the person being added, archived ones included:
--   phone     the same number
--   birthday  the same name and birthday
--   name      the same name, with a birthday missing on one side
-- A family shares a phone, so 'phone' alone is a hint, not a verdict: the
-- apps show it and let the person decide. Security invoker: it finds only
-- charts the caller can already open.
create or replace function public.find_possible_duplicates(
  p_clinic_id     uuid,
  p_full_name     text,
  p_phone         text,
  p_date_of_birth date default null
)
returns jsonb
language sql
stable
security invoker
set search_path = ''
as $$
  with q as (
    select private.name_key(p_full_name) as name, private.local_digits(p_phone) as digits
  ),
  found as (
    select pt, pe,
           array_remove(array[
             case when length(q.digits) >= 7 and private.local_digits(pe.phone) = q.digits then 'phone' end,
             case when q.name <> '' and private.name_key(pe.full_name) = q.name
                       and pe.date_of_birth = p_date_of_birth then 'birthday' end,
             case when q.name <> '' and private.name_key(pe.full_name) = q.name
                       and (pe.date_of_birth is null or p_date_of_birth is null) then 'name' end
           ], null) as reasons
      from public.patients pt
      join public.persons pe on pe.id = pt.person_id
      cross join q
     where pt.clinic_id = p_clinic_id
       and private.is_clinic_staff(p_clinic_id)
  )
  select coalesce(jsonb_agg(
           to_jsonb(f.pt) || jsonb_build_object('person', to_jsonb(f.pe), 'reasons', to_jsonb(f.reasons))
           order by ('birthday' = any (f.reasons)) desc, cardinality(f.reasons) desc, lower((f.pe).full_name)),
         '[]'::jsonb)
    from (select * from found where cardinality(reasons) > 0 limit 10) f;
$$;

revoke all on function public.find_possible_duplicates(uuid, text, text, date) from public, anon;
grant execute on function public.find_possible_duplicates(uuid, text, text, date) to authenticated;
