-- CI-only fixture: stubs the parts of a real Supabase project that
-- supabase/migrations/*.sql assume already exist (the `auth` schema, `auth.uid()`, and the
-- anon/authenticated/service_role roles), so the RLS authorization tests under
-- supabase/tests/database can run against a plain Postgres instance in CI without the
-- Supabase CLI.
--
-- This file must NEVER be applied to a real Supabase project (which already provides all of
-- this) and is not itself a migration — it intentionally lives outside supabase/migrations/.
-- If the Supabase CLI becomes available in CI, prefer `supabase test db` against the real
-- local stack instead and retire this file.

create schema if not exists auth;

create table if not exists auth.users (
  id uuid primary key default gen_random_uuid(),
  email text,
  email_confirmed_at timestamptz
);

-- Columns the hosted auth.users has that migrations touch (metadata, password hash, ban/delete).
alter table auth.users
  add column if not exists encrypted_password text,
  add column if not exists raw_app_meta_data jsonb,
  add column if not exists raw_user_meta_data jsonb,
  add column if not exists banned_until timestamptz,
  add column if not exists deleted_at timestamptz;

create or replace function auth.uid() returns uuid
language sql stable
as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;

do $$
begin
  if not exists (select 1 from pg_roles where rolname = 'anon') then
    create role anon nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'authenticated') then
    create role authenticated nologin;
  end if;
  if not exists (select 1 from pg_roles where rolname = 'service_role') then
    create role service_role nologin bypassrls;
  end if;
end
$$;

grant usage on schema public to anon, authenticated, service_role;
grant usage on schema auth to anon, authenticated, service_role;
grant select on auth.users to anon, authenticated, service_role;

-- Real Supabase provides auth.jwt(); the audit-remediation migrations call it (aal claim).
create or replace function auth.jwt() returns jsonb
language sql stable
as $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
grant execute on function auth.jwt() to anon, authenticated, service_role;

-- Supabase installs pgcrypto in the `extensions` schema, and migrations call it as
-- extensions.crypt / extensions.gen_random_bytes. Mirror that before migrations run (the
-- foundation migration's `create extension if not exists pgcrypto` is then a no-op).
create schema if not exists extensions;
create extension if not exists pgcrypto with schema extensions;
