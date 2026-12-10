-- Realtime: the site listens to soren.incidents (LiveRefresh), and Realtime
-- checks the table's SELECT policy with the subscriber's JWT claims.
begin;
\ir ../helpers/tenancy.psql
select plan(2);

-- The publication belongs to the Supabase platform: a bare Postgres may not have
-- it, and then there is nothing to check here. Where it exists, the table must
-- be in it, or the socket stays silent.
select ok(
  not exists (select 1 from pg_publication where pubname = 'supabase_realtime')
  or exists (
    select 1
    from pg_publication_tables
    where pubname = 'supabase_realtime'
      and schemaname = 'soren'
      and tablename = 'incidents'
  ),
  'soren.incidents is in the supabase_realtime publication where that publication exists'
);

-- What makes the per-tenant line hold on the socket: the same SELECT policy the
-- API uses, with the tenant coming from the JWT claims.
select ok(
  exists (
    select 1
    from pg_policies
    where schemaname = 'soren'
      and tablename = 'incidents'
      and policyname = 'incidents_select'
      and cmd = 'SELECT'
      and 'authenticated' = any (roles)
      and qual like '%current_tenant_id%'
  ),
  'soren.incidents has a SELECT policy for authenticated that filters by current_tenant_id()'
);

select * from finish();
rollback;
