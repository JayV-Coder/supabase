-- #49, MFA required for every Role: with the policy on, a session without the second factor
-- (aal1) reads nothing from the Organization (RLS, soren_read and Realtime), and the reason is given.
begin;
\ir ../helpers/tenancy.psql
select plan(21);

select tests.create_user('00000000-0000-4000-8000-00000045a001', 'ana@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000045b001', 'bia@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000045c001', 'caio@varejo.test');
select tests.create_tenant('00000000-0000-4000-8000-0000004500a1', 'acme-45');
select tests.add_member('00000000-0000-4000-8000-0000004500a1', '00000000-0000-4000-8000-00000045a001', 'admin');
select tests.add_member('00000000-0000-4000-8000-0000004500a1', '00000000-0000-4000-8000-00000045b001', 'viewer');
insert into soren.integrations (tenant_id, name, environment, source_system, target_system)
values ('00000000-0000-4000-8000-0000004500a1', 'Pedidos', 'prd', 'sap', 'salesforce');

select has_column('soren', 'tenants', 'require_mfa', 'tenants.require_mfa existe');
select col_default_is('soren', 'tenants', 'require_mfa', 'false', 'off by default');

-- Who turns it on and off: Owner or Admin, with MFA.
select tests.authenticate_as('00000000-0000-4000-8000-00000045b001', '00000000-0000-4000-8000-0000004500a1', 'viewer', 'aal2');
select throws_ok($$select soren.set_require_mfa(true)$$, '42501', null, 'viewer cannot turn it on');
select tests.authenticate_as('00000000-0000-4000-8000-00000045a001', '00000000-0000-4000-8000-0000004500a1', 'admin', 'aal1');
select throws_ok($$select soren.set_require_mfa(true)$$, '42501', null, 'admin without MFA cannot turn it on');
select tests.authenticate_as('00000000-0000-4000-8000-00000045a001', '00000000-0000-4000-8000-0000004500a1', 'admin', 'aal2');
select is(soren.set_require_mfa(true), true, 'admin with MFA turns it on, and the function returns the stored value');
select is((select require_mfa from soren.tenants where id = '00000000-0000-4000-8000-0000004500a1'), true, 'ficou ligada');
select is(
  (select after ->> 'require_mfa' from soren.audit_logs
   where tenant_id = '00000000-0000-4000-8000-0000004500a1' and action = 'org.updated' order by id desc limit 1),
  'true', 'the change goes to the audit trail'
);
select is(soren.access_problem(), null, 'with MFA, no access problem');
select is((select count(*) from soren.integrations), 1::bigint, 'with MFA, reads');

-- Session without the second factor.
select tests.authenticate_as('00000000-0000-4000-8000-00000045b001', '00000000-0000-4000-8000-0000004500a1', 'viewer', 'aal1');
select is(soren.current_tenant_id(), null, 'without MFA the Organization does not count');
select is(soren.access_problem(), 'mfa_required', 'without MFA the reason is MFA');
select is((select count(*) from soren.integrations), 0::bigint, 'without MFA RLS returns nothing');
select throws_ok($$select soren_read.integrations()$$, 'DR112', null, 'without MFA the direct read asks for MFA');
select is((soren_read.me() ->> 'mfa_required')::boolean, true, 'me: flags the missing MFA');

-- Turned off, aal1 reads again; a worker with no User is never affected.
select tests.authenticate_as('00000000-0000-4000-8000-00000045a001', '00000000-0000-4000-8000-0000004500a1', 'admin', 'aal2');
select soren.set_require_mfa(false);
select tests.authenticate_as('00000000-0000-4000-8000-00000045b001', '00000000-0000-4000-8000-0000004500a1', 'viewer', 'aal1');
select is((select count(*) from soren.integrations), 1::bigint, 'turned off, aal1 reads');
select tests.clear_authentication();
update soren.tenants set require_mfa = true where id = '00000000-0000-4000-8000-0000004500a1';
select set_config('request.jwt.claims', '{"role": "authenticated", "tenant_id": "00000000-0000-4000-8000-0000004500a1"}', true);
set local role authenticated;
select is((select count(*) from soren.integrations), 1::bigint, 'a worker with no User keeps reading');
reset role;
select tests.clear_authentication();
select is(has_function_privilege('anon', 'soren.set_require_mfa(boolean)', 'execute'), false, 'anon cannot change the policy');
-- The reason speaks only of the caller: it never reads someone else's membership or policy.
select hasnt_function('soren', 'tenant_access', array['uuid', 'uuid', 'text'], 'tenant_access does not take another User');
select has_function('soren', 'tenant_access', array['uuid'], 'tenant_access(tenant) uses auth.uid() and the session aal');
select hasnt_function('soren', 'has_membership', 'has_membership is gone: tenant_access covers the membership');
-- From outside the Organization, "no membership" comes before MFA: its policy does not leak.
select tests.authenticate_as('00000000-0000-4000-8000-00000045c001', '00000000-0000-4000-8000-0000004500a1', 'viewer', 'aal1');
select is(soren.tenant_access('00000000-0000-4000-8000-0000004500a1'), 'no_membership', 'from outside, only "no_membership"');
select tests.clear_authentication();

select * from finish();
rollback;
