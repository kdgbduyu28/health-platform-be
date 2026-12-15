-- ============================================================================
-- health-platform · text messages (SMS) and booking without an account
--
-- 1. SMS. Patients in the Philippines read texts, not email. Texts go out
--    through Semaphore (semaphore.co), from the `send-sms` Edge Function:
--      - the day-before visit reminder, to every patient with a mobile
--        number — walk-ins without an account included — when the clinic
--        has switched text reminders on (clinics.sms_reminders);
--      - the one-time code that confirms a booking made without an account.
--    Every text is a row in public.sms_outbox first; inserting one calls the
--    function over pg_net (like push), and a cron job retries failures.
--    Patients can stop reminder texts from Settings (persons.sms_opt_out).
--
--    Set up once (see README → Text messages):
--      supabase secrets set SEMAPHORE_API_KEY=… SMS_WEBHOOK_SECRET=…
--      supabase functions deploy send-sms --no-verify-jwt
--      Vault: sms_function_url, sms_webhook_secret
--    Until then texts are recorded as failed ("not set up"), and nothing
--    else changes.
--
-- 2. Booking without an account. When a clinic allows it
--    (clinics.guest_booking), its public page offers booking with just a
--    name and a mobile number: the number gets a 6-digit code by text, and
--    the code confirms the request. The visit arrives as `pending`, like any
--    patient's request, for the front desk to confirm. A returning guest
--    (same number and name, no account) gets their old chart back.
--
--    Abuse: codes go only to Philippine mobile numbers, at most 3 per
--    number an hour and 40 per clinic an hour, and all texts together are
--    capped per clinic per day — so a script cannot spend the credits.
-- ============================================================================

-- ── 1. Settings ─────────────────────────────────────────────────────────────

alter table public.clinics
  add column sms_reminders  boolean not null default false,
  add column guest_booking  boolean not null default false,
  -- A Semaphore sender name approved for this clinic; null uses the
  -- account's default. Operator-only: Semaphore approves each name.
  add column sms_sender_name text,
  add column sms_daily_cap  int not null default 300 check (sms_daily_cap between 0 and 5000);

grant update (sms_reminders, guest_booking) on public.clinics to authenticated;

alter table public.persons
  add column sms_opt_out boolean not null default false;

-- ── 2. Numbers ──────────────────────────────────────────────────────────────

-- A Philippine mobile number as Semaphore takes it (09XXXXXXXXX), from the
-- ways people write one: 0917 123 4567, +63 917…, 63917…, 917…. Null when
-- it is not one.
create or replace function private.ph_mobile(p text)
returns text
language sql
immutable
set search_path = ''
as $$
  select case
    when d ~ '^09[0-9]{9}$'  then d
    when d ~ '^639[0-9]{9}$' then '0' || substr(d, 3)
    when d ~ '^9[0-9]{9}$'   then '0' || d
  end
  from (select regexp_replace(coalesce(p, ''), '[^0-9]', '', 'g') as d) x;
$$;

-- ── 3. The outbox ───────────────────────────────────────────────────────────

create table public.sms_outbox (
  id              uuid primary key default gen_random_uuid(),
  clinic_id       uuid not null references public.clinics (id) on delete cascade,
  person_id       uuid references public.persons (id) on delete set null,
  appointment_id  uuid references public.appointments (id) on delete set null,
  kind            text not null check (kind in ('visit_reminder', 'booking_code')),
  phone           text not null check (phone ~ '^09[0-9]{9}$'),
  body            text not null check (length(body) between 1 and 480),
  status          text not null default 'queued'
                  check (status in ('queued', 'sending', 'sent', 'failed')),
  attempts        int not null default 0,
  provider_id     text,
  error           text,
  created_at      timestamptz not null default now(),
  sent_at         timestamptz
);

create index sms_outbox_clinic_idx on public.sms_outbox (clinic_id, created_at desc);
create index sms_outbox_retry_idx  on public.sms_outbox (status, created_at) where status in ('queued', 'failed');

alter table public.sms_outbox enable row level security;

-- A clinic's admins see its texts, but not booking codes: a code on an
-- admin's screen could confirm a booking in a guest's name.
create policy sms_outbox_select_admin on public.sms_outbox
  for select to authenticated
  using (kind <> 'booking_code' and private.is_clinic_admin(clinic_id));

create policy mfa_required on public.sms_outbox
  as restrictive for all to authenticated
  using ((select private.mfa_satisfied())) with check ((select private.mfa_satisfied()));

revoke insert, update, delete on public.sms_outbox from anon, authenticated;

-- Queues one text. Null (and nothing queued) when the number is not a
-- Philippine mobile, the patient stopped reminder texts, or the clinic is
-- over its daily cap.
create or replace function private.queue_sms(
  p_clinic_id      uuid,
  p_kind           text,
  p_phone          text,
  p_body           text,
  p_person_id      uuid default null,
  p_appointment_id uuid default null
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_phone text := private.ph_mobile(p_phone);
  v_cap   int;
  v_id    uuid;
begin
  if v_phone is null then
    return null;
  end if;
  if p_kind = 'visit_reminder' and p_person_id is not null
     and exists (select 1 from public.persons where id = p_person_id and sms_opt_out) then
    return null;
  end if;
  select sms_daily_cap into v_cap from public.clinics where id = p_clinic_id;
  if (select count(*) from public.sms_outbox
       where clinic_id = p_clinic_id and created_at > now() - interval '1 day') >= coalesce(v_cap, 0) then
    return null;
  end if;
  insert into public.sms_outbox (clinic_id, person_id, appointment_id, kind, phone, body)
  values (p_clinic_id, p_person_id, p_appointment_id, p_kind, v_phone, left(p_body, 480))
  returning id into v_id;
  return v_id;
end;
$$;

-- Hands one text to the send-sms function. Does nothing until the Vault
-- secrets exist, so a project without SMS set up still works.
create or replace function private.post_sms(p_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_url    text;
  v_secret text;
begin
  if to_regprocedure('net.http_post(text,jsonb,jsonb,jsonb,integer)') is null
     or to_regclass('vault.decrypted_secrets') is null then
    return;
  end if;
  execute $q$select max(decrypted_secret) filter (where name = 'sms_function_url'),
                    max(decrypted_secret) filter (where name = 'sms_webhook_secret')
               from vault.decrypted_secrets$q$
     into v_url, v_secret;
  if v_url is null or v_secret is null then
    update public.sms_outbox
       set status = 'failed', error = 'Text messages are not set up on this platform yet.'
     where id = p_id and status = 'queued';
    return;
  end if;
  execute 'select net.http_post(url := $1, body := $2, headers := $3)'
    using v_url,
          jsonb_build_object('sms_id', p_id),
          jsonb_build_object('Content-Type', 'application/json', 'x-sms-secret', v_secret);
end;
$$;

create or replace function private.sms_queued()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform private.post_sms(new.id);
  return null;
end;
$$;

create trigger sms_outbox_send after insert on public.sms_outbox
  for each row execute function private.sms_queued();

-- Every 10 minutes: tries again what failed or got stuck, up to 3 times,
-- while it is still worth sending. A reminder is pointless once the visit
-- has started; a code after 15 minutes has expired.
create or replace function private.retry_sms()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  r   record;
  v_n int := 0;
begin
  for r in
    select o.id
      from public.sms_outbox o
      left join public.appointments a on a.id = o.appointment_id
     where o.attempts < 3
       and (o.status = 'failed'
            or (o.status in ('queued', 'sending') and o.created_at < now() - interval '5 minutes'))
       and coalesce(o.error, '') <> 'Text messages are not set up on this platform yet.'
       and case o.kind
             when 'booking_code'   then o.created_at > now() - interval '15 minutes'
             when 'visit_reminder' then coalesce(a.scheduled_at > now(), false)
           end
  loop
    perform private.post_sms(r.id);
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$$;

-- ── 4. Reminders by text ────────────────────────────────────────────────────

-- As before (push and inbox to patients with an account), and now also a
-- text to the patient's mobile when the clinic sends text reminders —
-- which reaches walk-ins who never made an account.
create or replace function private.send_visit_reminders()
returns int
language plpgsql
security definer
set search_path = ''
as $$
declare
  r     record;
  v_n   int := 0;
begin
  for r in
    select a.id, a.clinic_id, a.service_name, a.scheduled_at,
           c.slug, c.timezone, c.name as clinic_name, c.sms_reminders, c.contact_phone,
           pe.id as person_id, pe.profile_id, pe.phone, d.full_name as doctor_name
      from public.appointments a
      join public.clinics  c  on c.id = a.clinic_id
      join public.patients pt on pt.id = a.patient_id
      join public.persons  pe on pe.id = pt.person_id
      join public.doctors  d  on d.id = a.doctor_id
     where a.status = 'confirmed'
       and a.reminded_at is null
       and a.scheduled_at > now()
       and a.scheduled_at <= now() + interval '24 hours'
       and coalesce(a.rescheduled_at, a.created_at) < now() - interval '2 hours'
       for update of a skip locked
  loop
    perform private.notify(r.profile_id, 'patient', r.clinic_id, 'visit_reminder',
      'Reminder: ' || r.service_name,
      private.visit_time_label(r.scheduled_at, r.timezone) || ' with Dr. ' || r.doctor_name
        || ' at ' || r.clinic_name || '.',
      '/' || r.slug || '/appointments/' || r.id, r.id);
    if r.sms_reminders then
      perform private.queue_sms(r.clinic_id, 'visit_reminder', r.phone,
        r.clinic_name || ': Reminder of your ' || r.service_name || ', '
          || private.visit_time_label(r.scheduled_at, r.timezone) || ' with Dr. ' || r.doctor_name || '.'
          || case when r.contact_phone is not null
                  then ' To change it, call ' || r.contact_phone || '.' else '' end,
        r.person_id, r.id);
    end if;
    update public.appointments set reminded_at = now() where id = r.id;
    v_n := v_n + 1;
  end loop;
  return v_n;
end;
$$;

-- A patient's own switch for reminder texts. Codes they ask for still come.
create or replace function public.set_sms_opt_out(p_opt_out boolean)
returns void
language sql
security definer
set search_path = ''
as $$
  update public.persons set sms_opt_out = coalesce(p_opt_out, false)
   where profile_id = auth.uid();
$$;

create or replace function public.my_sms_opt_out()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((select sms_opt_out from public.persons where profile_id = auth.uid()), false);
$$;

revoke all on function public.set_sms_opt_out(boolean) from public, anon;
revoke all on function public.my_sms_opt_out()        from public, anon;
grant execute on function public.set_sms_opt_out(boolean) to authenticated;
grant execute on function public.my_sms_opt_out()        to authenticated;

-- ── 5. Booking without an account ───────────────────────────────────────────

create table private.guest_booking_codes (
  id          uuid primary key default gen_random_uuid(),
  clinic_id   uuid not null references public.clinics (id) on delete cascade,
  phone       text not null,
  code_hash   text not null,
  attempts    int not null default 0,
  used_at     timestamptz,
  created_at  timestamptz not null default now(),
  expires_at  timestamptz not null default now() + interval '15 minutes'
);

create index guest_booking_codes_phone_idx on private.guest_booking_codes (clinic_id, phone, created_at desc);

revoke all on private.guest_booking_codes from public, anon, authenticated;

-- The open times a guest may pick: the doctor's free slots, as
-- available_slots gives members, at a clinic that takes guest bookings.
create or replace function public.guest_available_slots(
  p_slug       text,
  p_doctor_id  uuid,
  p_date       date,
  p_service_id uuid default null
)
returns setof timestamptz
language plpgsql
stable
security definer
set search_path = ''
as $$
declare
  v_clinic   uuid;
  v_tz       text;
  v_weekdays smallint[];
  v_slots    text[];
  v_minutes  int;
begin
  select d.clinic_id, c.timezone, d.available_weekdays, d.available_time_slots
    into v_clinic, v_tz, v_weekdays, v_slots
    from public.doctors d
    join public.clinics c on c.id = d.clinic_id
   where d.id = p_doctor_id and d.is_active and c.is_active and c.guest_booking
     and c.slug = lower(trim(p_slug));

  if v_clinic is null then
    return;
  end if;
  if not (extract(isodow from p_date)::smallint = any (v_weekdays)) then
    return;
  end if;
  if exists (
    select 1 from public.doctor_time_off t
     where t.clinic_id = v_clinic
       and (t.doctor_id is null or t.doctor_id = p_doctor_id)
       and p_date between t.starts_on and t.ends_on
  ) then
    return;
  end if;

  select s.duration_minutes into v_minutes
    from public.services s
   where s.id = p_service_id and s.clinic_id = v_clinic;
  v_minutes := coalesce(v_minutes, 30);

  return query
    select slot.starts_at
      from (
        select distinct (p_date + t::time) at time zone v_tz as starts_at
          from unnest(v_slots) as t
      ) slot
     where slot.starts_at > now()
       and not exists (
         select 1 from public.appointments a
          where a.doctor_id = p_doctor_id
            and a.status not in ('cancelled', 'no_show')
            and tstzrange(a.scheduled_at, a.ends_at)
                && tstzrange(slot.starts_at,
                             slot.starts_at + make_interval(mins => v_minutes)))
     order by slot.starts_at;
end;
$$;

-- Texts a 6-digit code to [p_phone] for booking at [p_slug]. Says only
-- whether the number was taken; refuses past the hourly limits.
create or replace function public.start_guest_booking(p_slug text, p_phone text)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_clinic uuid;
  v_name   text;
  v_phone  text := private.ph_mobile(p_phone);
  v_code   text;
  v_id     uuid;
begin
  select id, name into v_clinic, v_name from public.clinics
   where slug = lower(trim(p_slug)) and is_active and guest_booking;
  if v_clinic is null then
    raise exception 'This clinic does not take bookings without an account.' using errcode = 'P0001';
  end if;
  if v_phone is null then
    raise exception 'Enter a Philippine mobile number, like 0917 123 4567.' using errcode = 'P0001';
  end if;
  if (select count(*) from private.guest_booking_codes
       where clinic_id = v_clinic and phone = v_phone and created_at > now() - interval '1 hour') >= 3
     or (select count(*) from private.guest_booking_codes
          where clinic_id = v_clinic and created_at > now() - interval '1 hour') >= 40 then
    raise exception 'Too many codes asked for. Try again in an hour, or call the clinic.' using errcode = 'P0001';
  end if;

  -- Random from gen_random_uuid (cryptographically random, built in; see
  -- new_join_code), its first 4 bytes, which carry no version bits. Hashed
  -- with the row id as salt, as staff PINs are: the defence is the attempt
  -- limit and the 15 minutes, not the hash.
  v_code := lpad((('x' || substr(replace(gen_random_uuid()::text, '-', ''), 1, 8))::bit(32)::bigint % 1000000)::text, 6, '0');
  v_id := gen_random_uuid();
  insert into private.guest_booking_codes (id, clinic_id, phone, code_hash)
  values (v_id, v_clinic, v_phone, private.hash_pin(v_id::text, v_code));

  if private.queue_sms(v_clinic, 'booking_code', v_phone,
       v_code || ' is your code to book at ' || v_name || '. It expires in 15 minutes. Do not share it.') is null then
    raise exception 'The clinic cannot send texts right now. Please call them to book.' using errcode = 'P0001';
  end if;
end;
$$;

-- Checks the code and files the booking request. Returns the visit's id.
create or replace function public.confirm_guest_booking(
  p_slug         text,
  p_phone        text,
  p_code         text,
  p_full_name    text,
  p_doctor_id    uuid,
  p_service_id   uuid,
  p_scheduled_at timestamptz
)
returns uuid
language plpgsql
security definer
set search_path = ''
as $$
declare
  v_clinic   uuid;
  v_tz       text;
  v_phone    text := private.ph_mobile(p_phone);
  v_name     text := btrim(coalesce(p_full_name, ''));
  v_row      private.guest_booking_codes;
  v_service  text;
  v_person   uuid;
  v_patient  uuid;
  v_appt     uuid := gen_random_uuid();
begin
  select id, timezone into v_clinic, v_tz from public.clinics
   where slug = lower(trim(p_slug)) and is_active and guest_booking;
  if v_clinic is null then
    raise exception 'This clinic does not take bookings without an account.' using errcode = 'P0001';
  end if;
  if v_name = '' or length(v_name) > 120 then
    raise exception 'Enter your full name.' using errcode = 'P0001';
  end if;

  select * into v_row from private.guest_booking_codes
   where clinic_id = v_clinic and phone = v_phone and used_at is null and expires_at > now()
   order by created_at desc limit 1
   for update;
  if not found or v_row.attempts >= 5 then
    raise exception 'That code has expired. Ask for a new one.' using errcode = 'P0001';
  end if;
  if v_row.code_hash <> private.hash_pin(v_row.id::text, btrim(coalesce(p_code, ''))) then
    -- Kept even though the call fails: see the note on verify_staff_pin.
    update private.guest_booking_codes set attempts = attempts + 1 where id = v_row.id;
    return null;
  end if;

  select s.name into v_service from public.services s
   where s.id = p_service_id and s.clinic_id = v_clinic and s.is_active;
  if v_service is null then
    raise exception 'Pick a service.' using errcode = 'P0001';
  end if;
  if not exists (
    select 1 from public.guest_available_slots(p_slug, p_doctor_id,
                                               (p_scheduled_at at time zone v_tz)::date, p_service_id) s
     where s = p_scheduled_at
  ) then
    raise exception 'That time is not available. Please pick another.' using errcode = 'P0001';
  end if;

  update private.guest_booking_codes set used_at = now() where id = v_row.id;

  -- A returning guest: same number and name, still without an account.
  select pt.id into v_patient
    from public.patients pt
    join public.persons pe on pe.id = pt.person_id
   where pt.clinic_id = v_clinic and pe.profile_id is null
     and private.ph_mobile(pe.phone) = v_phone and lower(pe.full_name) = lower(v_name)
   order by pt.created_at
   limit 1;

  if v_patient is null then
    insert into public.persons (full_name, phone) values (v_name, v_phone) returning id into v_person;
    insert into public.patients (person_id, clinic_id) values (v_person, v_clinic) returning id into v_patient;
  end if;

  insert into public.appointments
    (id, clinic_id, patient_id, doctor_id, service_id, service_name, scheduled_at, status)
  values
    (v_appt, v_clinic, v_patient, p_doctor_id, p_service_id, v_service, p_scheduled_at, 'pending');

  return v_appt;
end;
$$;

revoke all on function public.guest_available_slots(text, uuid, date, uuid) from public;
revoke all on function public.start_guest_booking(text, text) from public;
revoke all on function public.confirm_guest_booking(text, text, text, text, uuid, uuid, timestamptz) from public;
grant execute on function public.guest_available_slots(text, uuid, date, uuid) to anon, authenticated;
grant execute on function public.start_guest_booking(text, text) to anon, authenticated;
grant execute on function public.confirm_guest_booking(text, text, text, text, uuid, uuid, timestamptz) to anon, authenticated;

-- The public page says whether the clinic takes guest bookings.
create or replace function public.clinic_by_slug(p_slug text)
returns jsonb
language sql
stable
security definer
set search_path = ''
as $$
  select jsonb_build_object(
    'id',            c.id,
    'name',          c.name,
    'slug',          c.slug,
    'type',          c.type,
    'clinic_type',   jsonb_build_object('display_name', t.display_name,
                                        'icon_name',    t.icon_name),
    'timezone',      c.timezone,
    'seed_color',    c.seed_color,
    'logo_url',      c.logo_url,
    'wordmark_url',  c.wordmark_url,
    'contact_phone', c.contact_phone,
    'address',       c.address,
    'is_active',     c.is_active,
    'guest_booking', c.guest_booking,
    'services', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id',               s.id,
               'clinic_id',        s.clinic_id,
               'name',             s.name,
               'duration_minutes', s.duration_minutes,
               'price',            s.price,
               'is_active',        s.is_active)
             order by s.name)
      from public.services s
      where s.clinic_id = c.id and s.is_active), '[]'::jsonb),
    'doctors', coalesce((
      select jsonb_agg(jsonb_build_object(
               'id',                 d.id,
               'clinic_id',          d.clinic_id,
               'full_name',          d.full_name,
               'specialty',          d.specialty,
               'available_weekdays', d.available_weekdays,
               'is_active',          d.is_active)
             order by d.full_name)
      from public.doctors d
      where d.clinic_id = c.id and d.is_active), '[]'::jsonb)
  )
  from public.clinics c
  join public.clinic_types t on t.slug = c.type
  where c.slug = lower(trim(p_slug))
    and c.is_active;
$$;

-- ── 6. Jobs ─────────────────────────────────────────────────────────────────

do $$
begin
  if exists (select 1 from pg_available_extensions where name = 'pg_cron') then
    create extension if not exists pg_cron;
    perform cron.schedule('retry-sms', '*/10 * * * *', $q$select private.retry_sms()$q$);
    perform cron.schedule('prune-guest-codes', '41 3 * * *',
                          $q$delete from private.guest_booking_codes
                              where created_at < now() - interval '7 days'$q$);
  end if;
end;
$$;
