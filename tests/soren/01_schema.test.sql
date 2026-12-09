begin;
\ir ../helpers/tenancy.psql
select plan(11);

select has_schema('soren');
select has_function('soren', 'current_tenant_id', array[]::text[]);
select has_function('soren', 'current_tenant_role', array[]::text[]);
select has_function('soren', 'has_role', array['text[]']);
select has_function('soren', 'set_updated_at', array[]::text[]);

select tests.clear_authentication();
select is(soren.current_tenant_id(), null, 'with no JWT there is no active Organization');
select is(soren.has_role('owner', 'admin', 'analyst', 'viewer'), false, 'with no JWT no Role counts');

-- The JWT Organization only counts with a live membership.
select tests.create_user('00000000-0000-4000-8000-0000000000a1', 'ana@schema.test');
select tests.create_tenant('00000000-0000-4000-8000-0000000000aa', 'schema-01');
select tests.add_member('00000000-0000-4000-8000-0000000000aa', '00000000-0000-4000-8000-0000000000a1', 'analyst');
select tests.authenticate_as(
  '00000000-0000-4000-8000-0000000000a1', '00000000-0000-4000-8000-0000000000aa', 'analyst'
);
select is(soren.current_tenant_id(), '00000000-0000-4000-8000-0000000000aa'::uuid, 'reads tenant_id from the JWT');
select is(soren.current_tenant_role(), 'analyst', 'reads tenant_role from the JWT');
select is(soren.has_role('owner', 'admin'), false, 'analyst is not owner/admin');
select is(soren.has_role('analyst', 'viewer'), true, 'analyst is in the list');

select * from finish();
rollback;
