-- Minimal stand-ins for the Supabase-managed bits, so the migrations can be
-- validated against a plain Postgres cluster. NOT part of the repo.

-- Roles are cluster-wide, so they survive a dropdb; create them only if absent.
do $$
declare r text;
begin
  foreach r in array array['anon','authenticated','service_role'] loop
    if not exists (select 1 from pg_roles where rolname = r) then
      execute format('create role %I nologin', r);
    end if;
  end loop;
end;
$$;

create schema if not exists auth;
-- Where Supabase installs extensions (btree_gist, for appointments_no_overlap).
create schema if not exists extensions;

create table auth.users (
  id                 uuid primary key default gen_random_uuid(),
  email              text,
  raw_user_meta_data jsonb default '{}'::jsonb
);

-- Supabase derives these from request JWT claims; here they read a GUC we set
-- manually in tests.
create or replace function auth.uid() returns uuid
language sql stable as $$
  select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid;
$$;

create or replace function auth.role() returns text
language sql stable as $$
  select nullif(current_setting('request.jwt.claim.role', true), '');
$$;

-- The request's JWT claims. Tests set only `request.jwt.claim.aal` (and sub),
-- so the claims are built from those.
create or replace function auth.jwt() returns jsonb
language sql stable as $$
  select coalesce(
    nullif(current_setting('request.jwt.claims', true), '')::jsonb,
    jsonb_strip_nulls(jsonb_build_object(
      'sub', nullif(current_setting('request.jwt.claim.sub', true), ''),
      'aal', nullif(current_setting('request.jwt.claim.aal', true), ''))));
$$;

-- Authenticator apps (two-step sign-in), as far as the migrations read them.
create table auth.mfa_factors (
  id      uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users (id) on delete cascade,
  status  text not null default 'unverified'
);

grant usage on schema auth to authenticated, anon, service_role;
grant usage on schema public to authenticated, anon, service_role;
-- Supabase grants anon and authenticated blanket table privileges and relies
-- entirely on RLS to filter; mirror that so "anon sees nothing" is proved by
-- policy rather than by a missing GRANT.
alter default privileges in schema public
  grant all on tables to anon, authenticated, service_role;

-- Supabase Storage, just enough for migrations that make a bucket and put
-- policies on its files (20261106120100_chart_attachments).
create schema if not exists storage;
create table if not exists storage.buckets (
  id                 text primary key,
  name               text not null,
  public             boolean default false,
  file_size_limit    bigint,
  allowed_mime_types text[]
);
create table if not exists storage.objects (
  id        uuid primary key default gen_random_uuid(),
  bucket_id text references storage.buckets (id),
  name      text
);
alter table storage.objects enable row level security;
grant usage on schema storage to authenticated, anon, service_role;
grant all on storage.objects to authenticated, anon, service_role;
