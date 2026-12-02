-- #49, política de exportação: quais Papéis baixam o Log bruto e o relatório. Vale na função que
-- entrega o Log bruto e nas políticas do Storage; o Owner nunca sai da lista.
begin;
\ir ../helpers/tenancy.psql
select plan(18);

select tests.create_user('00000000-0000-4000-8000-00000049a001', 'ana@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000049a002', 'bia@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000049a003', 'caio@acme.test');
select tests.create_tenant('00000000-0000-4000-8000-0000004900a1', 'acme-49');
select tests.add_member('00000000-0000-4000-8000-0000004900a1', '00000000-0000-4000-8000-00000049a001', 'owner');
select tests.add_member('00000000-0000-4000-8000-0000004900a1', '00000000-0000-4000-8000-00000049a002', 'analyst');
select tests.add_member('00000000-0000-4000-8000-0000004900a1', '00000000-0000-4000-8000-00000049a003', 'viewer');
insert into doctor.raw_log_objects (id, tenant_id, storage_path, sha256, size_bytes, source, expires_at) values
  ('00000000-0000-4000-8000-0000004905a1', '00000000-0000-4000-8000-0000004900a1',
   '00000000-0000-4000-8000-0000004900a1/raw/1.json', repeat('a', 64), 10, 'api', now() + interval '1 day');
insert into storage.objects (bucket_id, name) values
  ('doctor-raw-logs', '00000000-0000-4000-8000-0000004900a1/raw/1.json'),
  ('doctor-reports', '00000000-0000-4000-8000-0000004900a1/reports/1.pdf');

select is((select raw_log_download_roles from doctor.tenants where id = '00000000-0000-4000-8000-0000004900a1'), array['owner', 'admin', 'analyst'], 'Log bruto: Analyst ou acima por padrão');
select is((select report_download_roles from doctor.tenants where id = '00000000-0000-4000-8000-0000004900a1'), array['owner', 'admin', 'analyst', 'viewer'], 'relatório: todos por padrão');

-- Padrão: como antes.
select tests.authenticate_as('00000000-0000-4000-8000-00000049a002', '00000000-0000-4000-8000-0000004900a1', 'analyst', 'aal2');
select is(doctor.request_raw_log_download('00000000-0000-4000-8000-0000004905a1'), '00000000-0000-4000-8000-0000004900a1/raw/1.json', 'padrão: Analyst baixa o Log bruto');
select is((select count(*) from storage.objects where bucket_id = 'doctor-raw-logs'), 1::bigint, 'padrão: Analyst assina o Log bruto no Storage');
select tests.authenticate_as('00000000-0000-4000-8000-00000049a003', '00000000-0000-4000-8000-0000004900a1', 'viewer', 'aal2');
select is((select count(*) from storage.objects where bucket_id = 'doctor-reports'), 1::bigint, 'padrão: Viewer baixa o relatório');

-- Quem muda: Owner ou Admin com MFA.
select throws_ok($$select doctor.set_export_policy(array['owner'], array['owner'])$$, '42501', null, 'Viewer não muda');
select tests.authenticate_as('00000000-0000-4000-8000-00000049a001', '00000000-0000-4000-8000-0000004900a1', 'owner', 'aal1');
select throws_ok($$select doctor.set_export_policy(array['owner'], array['owner'])$$, '42501', null, 'Owner sem MFA não muda');
select tests.authenticate_as('00000000-0000-4000-8000-00000049a001', '00000000-0000-4000-8000-0000004900a1', 'owner', 'aal2');
select throws_ok($$select doctor.set_export_policy(array['admin'], null)$$, '23514', null, 'o Owner não sai da lista');
select throws_ok($$select doctor.set_export_policy(array['owner', 'viewer'], null)$$, '23514', null, 'o Viewer não ganha o Log bruto');
select lives_ok($$select doctor.set_export_policy(array['owner', 'admin'], array['owner', 'admin', 'analyst'])$$, 'Owner com MFA muda');
select is(
  (select after -> 'raw_log_download_roles' from doctor.audit_logs
   where tenant_id = '00000000-0000-4000-8000-0000004900a1' and action = 'org.updated' order by id desc limit 1),
  '["owner", "admin"]'::jsonb, 'a mudança vai para a trilha de auditoria'
);
select lives_ok($$select doctor.set_export_policy(null, null)$$, 'nulo mantém a lista');
select is((select report_download_roles from doctor.tenants where id = '00000000-0000-4000-8000-0000004900a1'), array['owner', 'admin', 'analyst'], 'a lista ficou');

-- Bloqueado pela política.
select tests.authenticate_as('00000000-0000-4000-8000-00000049a002', '00000000-0000-4000-8000-0000004900a1', 'analyst', 'aal2');
select throws_ok($$select doctor.request_raw_log_download('00000000-0000-4000-8000-0000004905a1')$$, 'DR113', null, 'Analyst fora da lista não baixa o Log bruto');
select is((select count(*) from storage.objects where bucket_id = 'doctor-raw-logs'), 0::bigint, 'nem assina pelo Storage');
select is(doctor.can_export('report'), true, 'mas baixa o relatório');
select tests.authenticate_as('00000000-0000-4000-8000-00000049a003', '00000000-0000-4000-8000-0000004900a1', 'viewer', 'aal2');
select is((select count(*) from storage.objects where bucket_id = 'doctor-reports'), 0::bigint, 'Viewer fora da lista não assina o relatório');
select tests.authenticate_as('00000000-0000-4000-8000-00000049a001', '00000000-0000-4000-8000-0000004900a1', 'owner', 'aal2');
select is(doctor.request_raw_log_download('00000000-0000-4000-8000-0000004905a1'), '00000000-0000-4000-8000-0000004900a1/raw/1.json', 'o Owner continua baixando');

select * from finish();
rollback;
