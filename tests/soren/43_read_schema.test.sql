-- Site reads straight on Supabase: the `soren_read` schema, exposed
-- in the data API, and the JWT Organization, which only counts with a live membership.
begin;
\ir ../helpers/tenancy.psql
select plan(28);

select tests.create_user('00000000-0000-4000-8000-00000043a001', 'ana@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000043b001', 'bia@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000043c001', 'caio@varejo.test');
select tests.create_tenant('00000000-0000-4000-8000-0000004300a1', 'acme-43');
select tests.create_tenant('00000000-0000-4000-8000-0000004300b1', 'varejo-43');
select tests.add_member('00000000-0000-4000-8000-0000004300a1', '00000000-0000-4000-8000-00000043a001', 'owner');
select tests.add_member('00000000-0000-4000-8000-0000004300a1', '00000000-0000-4000-8000-00000043b001', 'viewer');
select tests.add_member('00000000-0000-4000-8000-0000004300b1', '00000000-0000-4000-8000-00000043c001', 'owner');

insert into soren.integrations (id, tenant_id, name, environment, source_system, target_system) values
  ('00000000-0000-4000-8000-0000004301a1', '00000000-0000-4000-8000-0000004300a1', 'SAP → Salesforce', 'prd', 'sap', 'salesforce'),
  ('00000000-0000-4000-8000-0000004301b1', '00000000-0000-4000-8000-0000004300b1', 'Pedidos', 'prd', 'sap', 'gcp');
insert into soren.execution_stats_hourly (tenant_id, integration_id, hour, total, failed, by_category) values
  ('00000000-0000-4000-8000-0000004300a1', '00000000-0000-4000-8000-0000004301a1', date_trunc('hour', now()) - interval '2 hours', 10, 2, '{"auth": 2}'),
  ('00000000-0000-4000-8000-0000004300a1', '00000000-0000-4000-8000-0000004301a1', date_trunc('hour', now()) - interval '30 hours', 5, 0, '{}'),
  ('00000000-0000-4000-8000-0000004300b1', '00000000-0000-4000-8000-0000004301b1', date_trunc('hour', now()) - interval '2 hours', 99, 99, '{"timeout": 99}');
insert into soren.incidents (id, tenant_id, integration_id, title, category, severity, status, rule_code, rule_version,
  first_seen_at, last_seen_at, execution_count, resolved_at, resolution_note) values
  ('00000000-0000-4000-8000-0000004302a1', '00000000-0000-4000-8000-0000004300a1', '00000000-0000-4000-8000-0000004301a1',
   'Token expirado', 'auth', 'critical', 'open', 'INT-001', '2026.10.1', now() - interval '3 hours', now() - interval '1 hour', 2, null, null),
  ('00000000-0000-4000-8000-0000004302a2', '00000000-0000-4000-8000-0000004300a1', '00000000-0000-4000-8000-0000004301a1',
   'Campo obrigatório', 'mapping', 'medium', 'resolved', 'INT-002', '2026.10.1', now() - interval '5 hours', now() - interval '4 hours', 1,
   now() - interval '4 hours', 'Mapeamento corrigido'),
  ('00000000-0000-4000-8000-0000004302b1', '00000000-0000-4000-8000-0000004300b1', '00000000-0000-4000-8000-0000004301b1',
   'Timeout do GCP', 'timeout', 'high', 'open', 'INT-002', '2026.10.1', now() - interval '2 hours', now() - interval '30 minutes', 9, null, null);

select has_schema('soren_read', 'schema soren_read existe');
select is(has_schema_privilege('anon', 'soren_read', 'usage'), false, 'anon cannot use soren_read');
select is(has_schema_privilege('authenticated', 'soren_read', 'usage'), true, 'authenticated usa soren_read');
select is(
  (select array_agg(p.proname::text order by p.proname::text) from pg_proc p
   join pg_namespace n on n.oid = p.pronamespace where n.nspname = 'soren_read'),
  array['agents', 'alerts', 'connector', 'connectors', 'correlation_mappings', 'dashboard', 'event', 'execution', 'executions', 'imports', 'incident', 'incident_report', 'incidents', 'integrations', 'knowledge', 'me', 'members', 'sanitization', 'usage', 'webhooks'],
  'the data API offers one function per screen (the helpers stay in soren)'
);

-- /me
select tests.authenticate_as('00000000-0000-4000-8000-00000043a001', '00000000-0000-4000-8000-0000004300a1', 'owner', 'aal2');
select is(soren_read.me() ->> 'active_tenant_id', '00000000-0000-4000-8000-0000004300a1', 'me: active Organization of the JWT');
select is(soren_read.me() ->> 'active_role', 'owner', 'me: active Role of the JWT');
select is(jsonb_array_length(soren_read.me() -> 'organizations'), 1, 'me: only the Organizations with a membership');
select is(soren_read.me() -> 'organizations' -> 0 ->> 'role', 'owner', 'me: Role in each Organization');
select is(jsonb_typeof(soren_read.me() -> 'available_organizations'), 'array', 'me: disponíveis do Soren');

-- Dashboard
select is((soren_read.dashboard('24h') -> 'executions' ->> 'value')::int, 10, 'dashboard: Executions of the period, only its own Organization');
select is((soren_read.dashboard('24h') -> 'executions' ->> 'previous')::int, 5, 'painel: período anterior');
select is((soren_read.dashboard('24h') -> 'error_rate' ->> 'value')::numeric, 0.2, 'painel: taxa de erro');
select is((soren_read.dashboard('24h') ->> 'open_incidents')::int, 1, 'painel: Incidentes abertos');
select is(soren_read.dashboard('24h') -> 'critical_incident' ->> 'title', 'Token expirado', 'dashboard: critical Incident');
select is(soren_read.dashboard('24h') -> 'failures_by_category' -> 0 ->> 'category', 'auth', 'painel: falhas por categoria');
select is(jsonb_array_length(soren_read.dashboard('24h') -> 'failures'), 25, 'painel: série de 24 h com as horas vazias');
select throws_ok($$select soren_read.dashboard('1y')$$, '22023', null, 'painel: período inválido é recusado');

-- Incidents
select is(jsonb_array_length(soren_read.incidents() -> 'items'), 2, 'incidents: only its own Organization');
select is((soren_read.incidents() -> 'counts' ->> 'open')::int, 1, 'incidentes: contagem por status');
select is(soren_read.incidents(status => array['resolved']) -> 'items' -> 0 ->> 'title', 'Campo obrigatório', 'incidentes: filtro de status');
select throws_ok(
  $$select soren_read.incidents(cursor_id => '00000000-0000-4000-8000-000000000001')$$, 'DR111', null,
  'incidentes: cursor pela metade é recusado'
);
select ok(
  soren_read.incidents(lim => 1) -> 'next_cursor' is not null
  and jsonb_array_length(soren_read.incidents(
    lim => 1,
    cursor_at => (soren_read.incidents(lim => 1) -> 'next_cursor' ->> 'at')::timestamptz,
    cursor_id => (soren_read.incidents(lim => 1) -> 'next_cursor' ->> 'id')::uuid
  ) -> 'items') = 1,
  'incidentes: página seguinte pelo cursor'
);

-- Membership removed: the JWT still carries the Organization, but nothing is read (neither by RLS nor by Realtime).
select tests.clear_authentication();
delete from soren.memberships where user_id = '00000000-0000-4000-8000-00000043b001';
select tests.authenticate_as('00000000-0000-4000-8000-00000043b001', '00000000-0000-4000-8000-0000004300a1', 'viewer', 'aal1');
select is(soren.current_tenant_id(), null, 'with no membership the JWT Organization does not count');
select is((select count(*) from soren.incidents), 0::bigint, 'with no membership RLS returns no Incidents');
select throws_ok($$select soren_read.dashboard('24h')$$, 'DR110', null, 'with no membership the dashboard is refused');

-- A worker (tenant claim with no User) keeps reading through the Organization.
select tests.clear_authentication();
select set_config('request.jwt.claims', '{"role": "authenticated", "tenant_id": "00000000-0000-4000-8000-0000004300a1"}', true);
set local role authenticated;
select is((select count(*) from soren.incidents), 2::bigint, 'a worker with no User keeps reading the Organization');

-- service_role (workers in platform jobs) evaluates the Organization with no permission error.
select tests.clear_authentication();
set local role service_role;
select lives_ok($$select soren.current_tenant_id()$$, 'service_role avalia current_tenant_id');
select is(soren.current_tenant_id(), null, 'service_role with no claim has no Organization');
reset role;

select * from finish();
rollback;
