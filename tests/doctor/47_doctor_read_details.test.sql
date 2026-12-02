-- Leituras diretas do site (ADR-0026 do jayv-doctor), terceiro bloco: o detalhe do Incidente,
-- o Relatório, a Timeline da Execução e o Evento original, cada um numa chamada.
begin;
\ir ../helpers/tenancy.psql
select plan(32);

select tests.create_user('00000000-0000-4000-8000-00000047a001', 'ana@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000047c001', 'caio@varejo.test');
select tests.create_tenant('00000000-0000-4000-8000-0000004700a1', 'acme-47');
select tests.create_tenant('00000000-0000-4000-8000-0000004700b1', 'varejo-47');
select tests.add_member('00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-00000047a001', 'viewer');
select tests.add_member('00000000-0000-4000-8000-0000004700b1', '00000000-0000-4000-8000-00000047c001', 'owner');

insert into doctor.integrations (id, tenant_id, name, environment, source_system, target_system) values
  ('00000000-0000-4000-8000-0000004701a1', '00000000-0000-4000-8000-0000004700a1', 'Pedidos', 'prd', 'sap', 'salesforce'),
  ('00000000-0000-4000-8000-0000004701b1', '00000000-0000-4000-8000-0000004700b1', 'Notas', 'prd', 'sap', 'gcp');
insert into doctor.executions (id, tenant_id, integration_id, status, first_event_at, last_event_at, correlation_keys, merged_into) values
  ('00000000-0000-4000-8000-0000004702a1', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004701a1', 'failed', (date_trunc('second', now()) - interval '1 hour'), (date_trunc('second', now()) - interval '1 hour') + interval '5 seconds', '{"execution_id": ["e1"]}', null),
  ('00000000-0000-4000-8000-0000004702a2', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004701a1', 'failed', (date_trunc('second', now()) - interval '1 hour') + interval '1 second', (date_trunc('second', now()) - interval '1 hour') + interval '1 second', '{}', '00000000-0000-4000-8000-0000004702a1'),
  ('00000000-0000-4000-8000-0000004702b1', '00000000-0000-4000-8000-0000004700b1', '00000000-0000-4000-8000-0000004701b1', 'failed', (date_trunc('second', now()) - interval '1 hour'), (date_trunc('second', now()) - interval '1 hour'), '{}', null);
insert into doctor.raw_log_objects (id, tenant_id, storage_path, sha256, size_bytes, source, expires_at) values
  ('00000000-0000-4000-8000-0000004705a1', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004700a1/raw/1.json', repeat('a', 64), 10, 'api', now() + interval '36 hours');
-- O banco novo não tem partições de Eventos: cria a do instante usado (como os testes 24 e 25).
select doctor.ensure_event_partition((date_trunc('second', now()) - interval '1 hour')::date);
insert into doctor.events (id, tenant_id, integration_id, execution_ref, timestamp, schema_version, source, operation, severity, dedup_key, raw_log_object_id) values
  ('00000000-0000-4000-8000-0000004706a1', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004701a1', '00000000-0000-4000-8000-0000004702a1', (date_trunc('second', now()) - interval '1 hour'), '1.0', '{"system": "sap"}', 'send', 'INFO', 'k1', '00000000-0000-4000-8000-0000004705a1'),
  ('00000000-0000-4000-8000-0000004706a2', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004701a1', '00000000-0000-4000-8000-0000004702a1', (date_trunc('second', now()) - interval '1 hour') + interval '5 seconds', '1.0', '{"system": "salesforce"}', 'receive', 'ERROR', 'k2', null),
  ('00000000-0000-4000-8000-0000004706b1', '00000000-0000-4000-8000-0000004700b1', '00000000-0000-4000-8000-0000004701b1', '00000000-0000-4000-8000-0000004702b1', (date_trunc('second', now()) - interval '1 hour'), '1.0', '{"system": "sap"}', 'send', 'ERROR', 'k3', null);
insert into doctor.rule_matches (id, tenant_id, execution_id, rule_code, rule_version, matched_event_ids) values
  ('00000000-0000-4000-8000-0000004707a1', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004702a1', 'INT-001', '2026.10.1', array['00000000-0000-4000-8000-0000004706a2']::uuid[]);
insert into doctor.incidents (id, tenant_id, integration_id, title, category, severity, status, rule_code, rule_version, first_seen_at, last_seen_at, execution_count) values
  ('00000000-0000-4000-8000-0000004703a1', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004701a1', 'Token expirado', 'AUTH', 'high', 'open', 'INT-001', '2026.10.1', (date_trunc('second', now()) - interval '1 hour'), (date_trunc('second', now()) - interval '1 hour') + interval '5 seconds', 1),
  ('00000000-0000-4000-8000-0000004703b1', '00000000-0000-4000-8000-0000004700b1', '00000000-0000-4000-8000-0000004701b1', 'Outro', 'AUTH', 'high', 'open', 'INT-001', '2026.10.1', (date_trunc('second', now()) - interval '1 hour'), (date_trunc('second', now()) - interval '1 hour'), 1);
insert into doctor.incident_executions (tenant_id, incident_id, execution_id) values
  ('00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004703a1', '00000000-0000-4000-8000-0000004702a1');
insert into doctor.incident_comments (tenant_id, incident_id, author_id, body_md) values
  ('00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004703a1', '00000000-0000-4000-8000-00000047a001', 'Olhando');
insert into doctor.incident_tickets (tenant_id, incident_id, provider, status, external_key) values
  ('00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004703a1', 'jira', 'open', 'OPS-1');
insert into doctor.itsm_connections (tenant_id, provider, status, project_key) values
  ('00000000-0000-4000-8000-0000004700a1', 'jira', 'active', 'OPS');

-- Três versões: a 1 publicada, a 2 publicada e a 3 rodando.
insert into doctor.diagnoses (id, tenant_id, incident_id, version, status, requested_mode, mode, processing_key) values
  ('00000000-0000-4000-8000-0000004708a1', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004703a1', 1, 'running', 'rules_only', 'rules_only', 'p47-1'),
  ('00000000-0000-4000-8000-0000004708a2', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004703a1', 2, 'running', 'rules_only', 'rules_only', 'p47-2'),
  ('00000000-0000-4000-8000-0000004708a3', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004703a1', 3, 'running', 'rules_only', 'rules_only', 'p47-3');
insert into doctor.diagnosis_hypotheses (tenant_id, diagnosis_id, rank, statement, confidence) values
  ('00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004708a2', 1, 'Token expirado no Salesforce', 0.8);
insert into doctor.diagnosis_evidence (tenant_id, diagnosis_id, rank, kind, label, finding, rule_match_id) values
  ('00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004708a2', 1, 'rule_match', 'INT-001', 'Disparou', '00000000-0000-4000-8000-0000004707a1');
update doctor.diagnoses set status = 'published', published_at = now()
where id in ('00000000-0000-4000-8000-0000004708a1', '00000000-0000-4000-8000-0000004708a2');

insert into doctor.reports (id, tenant_id, incident_id, diagnosis_id, format, processing_key, status) values
  ('00000000-0000-4000-8000-0000004709a1', '00000000-0000-4000-8000-0000004700a1', '00000000-0000-4000-8000-0000004703a1', '00000000-0000-4000-8000-0000004708a2', 'pdf', 'r47-1', 'queued');

select tests.authenticate_as('00000000-0000-4000-8000-00000047a001', '00000000-0000-4000-8000-0000004700a1', 'viewer');

-- Tela 6
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'incident' ->> 'title', 'Token expirado', 'incidente: o detalhe');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'incident' ->> 'integration_name', 'Pedidos', 'incidente: a Integração');
select is(jsonb_array_length(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'incident' -> 'executions'), 1, 'incidente: as Execuções');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'incident' -> 'evidence' -> 0 ->> 'rule_code', 'INT-001', 'incidente: as Regras que dispararam');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'incident' -> 'promotable', 'false'::jsonb, 'incidente: aberto não se promove');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'comments' -> 0 ->> 'body_md', 'Olhando', 'incidente: a conversa');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'comments' -> 0 -> 'mentions', '[]'::jsonb, 'incidente: menções como lista');
select is(jsonb_array_length(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'diagnoses'), 3, 'incidente: as versões do Diagnóstico');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'diagnoses' -> 0 ->> 'version', '3', 'incidente: da mais nova para a mais antiga');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'tickets' -> 0 ->> 'external_key', 'OPS-1', 'incidente: os chamados');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'jira', 'null'::jsonb, 'incidente: sem pedir, sem a conexão com o ITSM');
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703a1', itsm => true) -> 'jira' ->> 'project_key', 'OPS', 'incidente: a conexão com o Jira, se pedida');
select results_eq(
  $$select array(select jsonb_object_keys(doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'details') order by 1)$$,
  $$values (array['00000000-0000-4000-8000-0000004708a1', '00000000-0000-4000-8000-0000004708a2', '00000000-0000-4000-8000-0000004708a3'])$$,
  'incidente: a final mais nova, a anterior para comparar e a que roda'
);
select results_eq(
  $$select array(select jsonb_object_keys(doctor_read.incident('00000000-0000-4000-8000-0000004703a1', wanted => 1) -> 'details') order by 1)$$,
  $$values (array['00000000-0000-4000-8000-0000004708a1', '00000000-0000-4000-8000-0000004708a3'])$$,
  'incidente: a versão pedida, sem anterior'
);
select is(
  doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'details' -> '00000000-0000-4000-8000-0000004708a2' -> 'hypotheses' -> 0 ->> 'statement',
  'Token expirado no Salesforce', 'diagnóstico: as hipóteses'
);
select is(
  doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'details' -> '00000000-0000-4000-8000-0000004708a2' -> 'evidence' -> 0 ->> 'event_id',
  '00000000-0000-4000-8000-0000004706a2', 'diagnóstico: a Evidência da Regra leva ao Evento que ela apontou'
);
select is(
  (doctor_read.incident('00000000-0000-4000-8000-0000004703a1') -> 'details' -> '00000000-0000-4000-8000-0000004708a2' -> 'evidence' -> 0 ->> 'event_timestamp')::timestamptz,
  (date_trunc('second', now()) - interval '1 hour') + interval '5 seconds', 'diagnóstico: com o instante do Evento'
);
select is(doctor_read.incident('00000000-0000-4000-8000-0000004703b1'), null, 'incidente: de outra Organização, nulo');

-- Tela 19
select is(doctor_read.incident_report('00000000-0000-4000-8000-0000004703a1') -> 'diagnosis' ->> 'version', '2', 'relatório: o Diagnóstico final mais novo');
select is(doctor_read.incident_report('00000000-0000-4000-8000-0000004703a1') -> 'reports' -> 0 ->> 'diagnosis_version', '2', 'relatório: o histórico, com a versão');
select is(doctor_read.incident_report('00000000-0000-4000-8000-0000004703a1') -> 'reports' -> 0 -> 'shares', '[]'::jsonb, 'relatório: o Viewer não vê os links');
select ok(not (doctor_read.incident_report('00000000-0000-4000-8000-0000004703a1') -> 'reports' -> 0 ? 'storage_path'), 'relatório: sem o caminho no Storage');

-- Tela 8
select is(doctor_read.execution('00000000-0000-4000-8000-0000004702a2') ->> 'id', '00000000-0000-4000-8000-0000004702a1', 'execução: a fundida abre a sobrevivente');
select is(jsonb_array_length(doctor_read.execution('00000000-0000-4000-8000-0000004702a1') -> 'events'), 2, 'execução: a Timeline');
select is(doctor_read.execution('00000000-0000-4000-8000-0000004702a1') -> 'events' -> 1 -> 'rule_codes', '["INT-001"]'::jsonb, 'execução: o Evento que a Regra usou como prova');
select is(doctor_read.execution('00000000-0000-4000-8000-0000004702a1') -> 'incident' ->> 'title', 'Token expirado', 'execução: o Incidente ligado');
select is(doctor_read.execution('00000000-0000-4000-8000-0000004702b1'), null, 'execução: de outra Organização, nula');

-- Tela 9: o Log bruto é de Analyst para cima.
select is(doctor_read.event('00000000-0000-4000-8000-0000004706a1') -> 'raw_log', 'null'::jsonb, 'evento: o Viewer não vê o Log bruto');
select tests.clear_authentication();
update doctor.memberships set role = 'analyst' where user_id = '00000000-0000-4000-8000-00000047a001';
select tests.authenticate_as('00000000-0000-4000-8000-00000047a001', '00000000-0000-4000-8000-0000004700a1', 'analyst');
select is(doctor_read.event('00000000-0000-4000-8000-0000004706a1') -> 'raw_log' ->> 'retention_days_left', '2', 'evento: o Log bruto e a retenção');
select ok(not (doctor_read.event('00000000-0000-4000-8000-0000004706a1') -> 'raw_log' ? 'storage_path'), 'evento: sem o caminho no Storage');
select is(doctor_read.event('00000000-0000-4000-8000-0000004706a1', at => (date_trunc('second', now()) - interval '1 hour')) ->> 'operation', 'send', 'evento: pelo instante');

select tests.clear_authentication();
select is(has_function_privilege('anon', 'doctor_read.incident(uuid, integer, boolean)', 'execute'), false, 'anon não lê');

select * from finish();
rollback;
