-- Storage isolation (ticket #27): the Soren buckets separate Organizations by folder, and
-- the policy repeats the Role. Organization A neither reads, uploads nor deletes a B file.
begin;
\ir ../helpers/tenancy.psql
select plan(32);

select tests.create_user('00000000-0000-4000-8000-0000000a0001', 'owner@acme.test');
select tests.create_user('00000000-0000-4000-8000-0000000a0003', 'analyst@acme.test');
select tests.create_user('00000000-0000-4000-8000-0000000a0004', 'viewer@acme.test');
select tests.create_tenant('00000000-0000-4000-8000-00000000ac01', 'acme');
select tests.create_tenant('00000000-0000-4000-8000-00000000be01', 'varejo');
select tests.add_member('00000000-0000-4000-8000-00000000ac01', '00000000-0000-4000-8000-0000000a0001', 'owner');
select tests.add_member('00000000-0000-4000-8000-00000000ac01', '00000000-0000-4000-8000-0000000a0003', 'analyst');
select tests.add_member('00000000-0000-4000-8000-00000000ac01', '00000000-0000-4000-8000-0000000a0004', 'viewer');

insert into storage.objects (bucket_id, name) values
  ('soren-raw-logs', '00000000-0000-4000-8000-00000000be01/imports/x/upload.ndjson'),
  ('soren-knowledge', '00000000-0000-4000-8000-00000000be01/y/document.md'),
  ('soren-raw-logs', '00000000-0000-4000-8000-00000000ac01/imports/z/upload.ndjson'),
  ('soren-knowledge', '00000000-0000-4000-8000-00000000ac01/w/document.md'),
  ('soren-reports', '00000000-0000-4000-8000-00000000be01/r.pdf'),
  ('soren-reports', '00000000-0000-4000-8000-00000000ac01/r.pdf');

create function pg_temp.blocked(command text) returns boolean language plpgsql as $$
declare
  affected bigint;
begin
  execute command;
  get diagnostics affected = row_count;
  return affected = 0;
exception
  when insufficient_privilege then return true;
end;
$$;

create temporary table storage_roles (user_id uuid, role text, aal text);
insert into storage_roles values
  ('00000000-0000-4000-8000-0000000a0001', 'owner', 'aal2'),
  ('00000000-0000-4000-8000-0000000a0003', 'analyst', 'aal1'),
  ('00000000-0000-4000-8000-0000000a0004', 'viewer', 'aal1');
grant select on storage_roles to authenticated;
create temporary table storage_results (role text, check_name text, passed boolean);
grant insert on storage_results to authenticated;

do $$
declare
  r record;
  bucket text;
begin
  for r in select * from storage_roles loop
    perform tests.authenticate_as(r.user_id, '00000000-0000-4000-8000-00000000ac01', r.role, r.aal);
    foreach bucket in array array['soren-raw-logs', 'soren-knowledge', 'soren-reports'] loop
      insert into storage_results values
        (r.role, bucket || ': read a B file', (select count(*) = 0 from storage.objects
          where bucket_id = bucket and name like '00000000-0000-4000-8000-00000000be01/%')),
        (r.role, bucket || ': subir na pasta de B', pg_temp.blocked(format(
          'insert into storage.objects (bucket_id, name) values (%L, %L)', bucket,
          '00000000-0000-4000-8000-00000000be01/new/file.md')));
    end loop;
    -- Positive control: Owner and Analyst read their own Organization files (it is not deny-all).
    -- The Viewer reads only the technical Report (#32).
    insert into storage_results values
      (r.role, 'reads its own Organization files', (select count(*) = case when r.role = 'viewer' then 1 else 3 end
        from storage.objects where name like '00000000-0000-4000-8000-00000000ac01/%'));
    insert into storage_results values
      (r.role, 'soren-knowledge: delete a B file', pg_temp.blocked(
        'delete from storage.objects where bucket_id = ''soren-knowledge'''
        || ' and name like ''00000000-0000-4000-8000-00000000be01/%''')),
      -- The raw Logs bucket has no delete policy: only retention (platform) deletes.
      (r.role, 'soren-raw-logs: nobody deletes through the client', pg_temp.blocked(
        'delete from storage.objects where bucket_id = ''soren-raw-logs'''
        || ' and name like ''00000000-0000-4000-8000-00000000be01/%''')),
      -- Reports: only the worker uploads and only retention deletes.
      (r.role, 'soren-reports: nobody deletes through the client', pg_temp.blocked(
        'delete from storage.objects where bucket_id = ''soren-reports'''
        || ' and name like ''00000000-0000-4000-8000-00000000be01/%'''));
    perform tests.clear_authentication();
  end loop;
end;
$$;

-- Upload positive control: with a pending document of its own Organization, the Analyst uploads.
insert into soren.knowledge_documents (id, tenant_id, title, source, storage_path, content_type, size_bytes)
values ('00000000-0000-4000-8000-0000000008a1', '00000000-0000-4000-8000-00000000ac01', 'Runbook',
  'upload', '00000000-0000-4000-8000-00000000ac01/00000000-0000-4000-8000-0000000008a1/document.md',
  'text/markdown', 10);
select tests.authenticate_as('00000000-0000-4000-8000-0000000a0003', '00000000-0000-4000-8000-00000000ac01', 'analyst');
select lives_ok(
  $$insert into storage.objects (bucket_id, name) values ('soren-knowledge',
    '00000000-0000-4000-8000-00000000ac01/00000000-0000-4000-8000-0000000008a1/document.md')$$,
  'analyst: uploads the pending document of its own Organization'
);
select tests.clear_authentication();

select ok(passed, format('%s: %s', role, check_name))
from storage_results
order by role, check_name;

select is(
  (select count(*)::int from storage.objects where name like '00000000-0000-4000-8000-00000000be01/%'),
  3, 'the B files are still there'
);
select * from finish();
rollback;
