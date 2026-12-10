begin;
\ir ../helpers/tenancy.psql
select plan(15);

-- Acme and Varejo are distinct Organizations; Ana belongs to Acme.
select tests.create_tenant('00000000-0000-4000-8000-00000000ac01', 'acme');
select tests.create_tenant('00000000-0000-4000-8000-00000000be01', 'varejo');
select tests.create_user('00000000-0000-4000-8000-0000000a0001', 'ana@acme.test');
select tests.add_member('00000000-0000-4000-8000-00000000ac01', '00000000-0000-4000-8000-0000000a0001', 'admin');

select policies_are('soren', 'tenants', array['tenants_select_own', 'tenants_update_by_admin']);
select is(
  (select relrowsecurity from pg_class where oid = 'soren.tenants'::regclass), true, 'RLS ligado em tenants'
);

-- Acme Analyst: sees only its own Organization and cannot change it.
select tests.authenticate_as('00000000-0000-4000-8000-0000000a0001', '00000000-0000-4000-8000-00000000ac01', 'analyst');
select results_eq(
  'select id from soren.tenants',
  $$values ('00000000-0000-4000-8000-00000000ac01'::uuid)$$,
  'analyst sees only the active Organization'
);
update soren.tenants set segment = 'Hackeado' where id = '00000000-0000-4000-8000-00000000ac01';
select tests.clear_authentication();
select is(
  (select segment from soren.tenants where id = '00000000-0000-4000-8000-00000000ac01'), null,
  'analyst cannot change the Organization'
);

-- Admin without verified MFA (aal1) cannot run an admin action.
select tests.authenticate_as('00000000-0000-4000-8000-0000000a0001', '00000000-0000-4000-8000-00000000ac01', 'admin');
update soren.tenants set segment = 'Sem MFA' where id = '00000000-0000-4000-8000-00000000ac01';
select tests.clear_authentication();
select is(
  (select segment from soren.tenants where id = '00000000-0000-4000-8000-00000000ac01'), null,
  'admin at aal1 cannot change the Organization (MFA required)'
);
select has_function('soren', 'current_aal', array[]::text[]);

-- Admin with MFA (aal2): changes its own, not the others'.
select tests.authenticate_as('00000000-0000-4000-8000-0000000a0001', '00000000-0000-4000-8000-00000000ac01', 'admin', 'aal2');
update soren.tenants set segment = 'Consultoria' where id = '00000000-0000-4000-8000-00000000ac01';
update soren.tenants set segment = 'Invadida' where id = '00000000-0000-4000-8000-00000000be01';
select tests.clear_authentication();
select is(
  (select segment from soren.tenants where id = '00000000-0000-4000-8000-00000000ac01'), 'Consultoria',
  'admin changes its own Organization'
);
select is(
  (select segment from soren.tenants where id = '00000000-0000-4000-8000-00000000be01'), null,
  'admin cannot change another Organization'
);

-- Even an admin with MFA cannot change the plan, nor create or delete an Organization directly.
select tests.authenticate_as('00000000-0000-4000-8000-0000000a0001', '00000000-0000-4000-8000-00000000ac01', 'admin', 'aal2');
select throws_ok(
  $$update soren.tenants set plan = 'enterprise' where id = '00000000-0000-4000-8000-00000000ac01'$$,
  '42501', null, 'the plan is not editable by the client'
);
select throws_ok(
  $$insert into soren.tenants (id) values ('00000000-0000-4000-8000-00000000be01')$$,
  '42501', null, 'the client cannot create an Organization directly (it goes through the API)'
);
select throws_ok(
  $$delete from soren.tenants where id = '00000000-0000-4000-8000-00000000ac01'$$,
  '42501', null, 'the client cannot delete an Organization'
);

-- With no active Organization nothing is visible; anon has no access at all.
select tests.authenticate_without_tenant('00000000-0000-4000-8000-0000000a0001');
select is_empty('select 1 from soren.tenants', 'with no tenant_id in the JWT nothing is visible');
select tests.authenticate_as_anon();
select throws_ok('select 1 from soren.tenants', '42501', null, 'anon cannot read tenants');

-- updated_at is the server's: the trigger ignores the value sent.
select tests.clear_authentication();
update soren.tenants set updated_at = '2000-01-01', segment = 'Varejo'
where id = '00000000-0000-4000-8000-00000000ac01';
select is(
  (select updated_at from soren.tenants where id = '00000000-0000-4000-8000-00000000ac01'), now(),
  'trigger define updated_at'
);
select has_trigger('soren', 'tenants', 'tenants_set_updated_at', 'trigger de updated_at em tenants');

select * from finish();
rollback;
