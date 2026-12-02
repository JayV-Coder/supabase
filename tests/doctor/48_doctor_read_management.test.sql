-- Leituras diretas do site (ADR-0026 do jayv-doctor), quarto bloco: as telas de gestão, cada
-- uma numa chamada.
begin;
\ir ../helpers/tenancy.psql
select plan(27);

select tests.create_user('00000000-0000-4000-8000-00000048a001', 'ana@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000048a002', 'bia@acme.test');
select tests.create_user('00000000-0000-4000-8000-00000048c001', 'caio@varejo.test');
select tests.create_tenant('00000000-0000-4000-8000-0000004800a1', 'acme-48');
select tests.create_tenant('00000000-0000-4000-8000-0000004800b1', 'varejo-48');
select tests.add_member('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-00000048a001', 'owner');
select tests.add_member('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-00000048a002', 'viewer');
select tests.add_member('00000000-0000-4000-8000-0000004800b1', '00000000-0000-4000-8000-00000048c001', 'owner');

insert into doctor.integrations (id, tenant_id, name, environment, source_system, target_system) values
  ('00000000-0000-4000-8000-0000004801a1', '00000000-0000-4000-8000-0000004800a1', 'Pedidos', 'prd', 'sap', 'salesforce'),
  ('00000000-0000-4000-8000-0000004801b1', '00000000-0000-4000-8000-0000004800b1', 'Notas', 'prd', 'sap', 'gcp');
insert into doctor.invitations (tenant_id, email, role, token_hash) values
  ('00000000-0000-4000-8000-0000004800a1', 'davi@acme.test', 'analyst', repeat('b', 64));
insert into doctor.alert_rules (tenant_id, name, conditions, channels) values
  ('00000000-0000-4000-8000-0000004800a1', 'Críticos', '{"type": "incident_opened"}', '["00000000-0000-4000-8000-0000004802a1"]'),
  ('00000000-0000-4000-8000-0000004800b1', 'Outra', '{"type": "incident_opened"}', '[]');
insert into doctor.notification_channels (id, tenant_id, type, name, config) values
  ('00000000-0000-4000-8000-0000004802a1', '00000000-0000-4000-8000-0000004800a1', 'email', 'Gestores', '{"audience": "managers"}');
insert into doctor.push_subscriptions (tenant_id, user_id, endpoint, p256dh, auth) values
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-00000048a001', 'https://push.test/ana', repeat('p', 60), repeat('a', 20)),
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-00000048a002', 'https://push.test/bia', repeat('p', 60), repeat('a', 20));
insert into doctor.alert_preferences (tenant_id, user_id, quiet_hours) values
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-00000048a001', '{"start": "22:00", "end": "07:00"}');
insert into doctor.webhooks (id, tenant_id, name, url, events, secret_id) values
  ('00000000-0000-4000-8000-0000004803a1', '00000000-0000-4000-8000-0000004800a1', 'SIEM', 'https://siem.test/hook', array['incident.opened'], gen_random_uuid()),
  ('00000000-0000-4000-8000-0000004803a2', '00000000-0000-4000-8000-0000004800a1', 'Chat', 'https://chat.test/hook', array['incident.opened'], gen_random_uuid());
insert into doctor.webhook_deliveries (tenant_id, webhook_id, event, subject, status, created_at) values
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004803a1', 'incident.opened', '{}', 'succeeded', now() - interval '2 minutes'),
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004803a1', 'incident.opened', '{}', 'failed', now() - interval '1 minute');
insert into doctor.knowledge_documents (tenant_id, title, source, storage_path, content_type, size_bytes) values
  ('00000000-0000-4000-8000-0000004800a1', 'Runbook', 'upload', '00000000-0000-4000-8000-0000004800a1/kb/1.md', 'text/markdown', 10),
  ('00000000-0000-4000-8000-0000004800b1', 'Outro', 'upload', '00000000-0000-4000-8000-0000004800b1/kb/1.md', 'text/markdown', 10);
insert into doctor.connectors (id, tenant_id, integration_id, provider, name) values
  ('00000000-0000-4000-8000-0000004804a1', '00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004801a1', 'gcp', 'Logs do GCP'),
  ('00000000-0000-4000-8000-0000004804b1', '00000000-0000-4000-8000-0000004800b1', '00000000-0000-4000-8000-0000004801b1', 'gcp', 'Outro');
insert into doctor.connector_syncs (tenant_id, connector_id, started_at, finished_at, status, records) values
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004804a1', now() - interval '2 hours', now() - interval '2 hours', 'succeeded', 7),
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004804a1', now() - interval '1 hour', null, 'running', 0);
insert into doctor.agents (tenant_id, integration_id, name, registration_token_hash) values
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004801a1', 'Agente SAP', repeat('c', 64));
insert into doctor.imports (tenant_id, integration_id, filename, size_bytes, sha256) values
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004801a1', 'logs.ndjson', 100, repeat('d', 64));
insert into doctor.correlation_mappings (tenant_id, integration_id, name, keys) values
  ('00000000-0000-4000-8000-0000004800a1', '00000000-0000-4000-8000-0000004801a1', 'Pedido', '[{"source": "order_id", "target": "OrderNumber"}]');
insert into doctor.sanitization_rules (tenant_id, extra_patterns, detect_ips, allow_private_ips) values
  ('00000000-0000-4000-8000-0000004800a1', '{"cpf": "\\d{11}"}', false, true);

-- Owner com MFA
select tests.authenticate_as('00000000-0000-4000-8000-00000048a001', '00000000-0000-4000-8000-0000004800a1', 'owner');
select set_config('request.jwt.claims', (current_setting('request.jwt.claims')::jsonb || '{"aal": "aal2"}')::text, true);

select is(jsonb_array_length(doctor_read.members() -> 'members'), 2, 'membros: os da Organização');
select is(doctor_read.members() -> 'invitations' -> 0 ->> 'email', 'davi@acme.test', 'membros: os Convites pendentes');

select is(doctor_read.alerts() -> 'rules' -> 0 ->> 'name', 'Críticos', 'alertas: as regras, só da Organização');
select is(jsonb_array_length(doctor_read.alerts() -> 'rules'), 1, 'alertas: uma regra');
select is(doctor_read.alerts() -> 'rules' -> 0 -> 'channels', '["00000000-0000-4000-8000-0000004802a1"]'::jsonb, 'alertas: os canais da regra');
select is(doctor_read.alerts() -> 'channels' -> 0 ->> 'name', 'Gestores', 'alertas: os canais');
select is(jsonb_array_length(doctor_read.alerts() -> 'subscriptions'), 1, 'alertas: só as assinaturas de quem chama');
select is(doctor_read.alerts() -> 'preferences' -> 'quiet_hours' ->> 'start', '22:00', 'alertas: o silêncio de quem chama');

select is(jsonb_array_length(doctor_read.webhooks()), 2, 'webhooks: os da Organização');
select is(doctor_read.webhooks() -> 0 ->> 'name', 'Chat', 'webhooks: por nome');
select is(jsonb_array_length(doctor_read.webhooks() -> 1 -> 'deliveries'), 2, 'webhooks: as entregas de cada um');
select is(doctor_read.webhooks() -> 1 -> 'deliveries' -> 0 ->> 'status', 'failed', 'webhooks: entregas da mais nova para a mais antiga');
select ok(not (doctor_read.webhooks() -> 0 ? 'secret_id'), 'webhooks: sem o segredo');

select is(jsonb_array_length(doctor_read.knowledge() -> 'documents'), 1, 'base: só os documentos da Organização');
select ok(not (doctor_read.knowledge() -> 'documents' -> 0 ? 'storage_path'), 'base: sem o caminho no Storage');

select is(doctor_read.connector('00000000-0000-4000-8000-0000004804a1') -> 'connector' ->> 'last_sync_records', '7', 'conector: registros da última coleta terminada');
select is(jsonb_array_length(doctor_read.connector('00000000-0000-4000-8000-0000004804a1') -> 'syncs'), 2, 'conector: as Sincronizações');
select is(doctor_read.connector('00000000-0000-4000-8000-0000004804b1'), null, 'conector: de outra Organização, nulo');

select is(doctor_read.agents() -> 0 ->> 'name', 'Agente SAP', 'agentes');
select ok(not (doctor_read.agents() -> 0 ? 'registration_token_hash'), 'agentes: sem o hash do token');
select is(doctor_read.imports() -> 0 ->> 'filename', 'logs.ndjson', 'importações');
select is(doctor_read.correlation_mappings('00000000-0000-4000-8000-0000004801a1') -> 0 ->> 'name', 'Pedido', 'mapas: os da Integração');
select is(doctor_read.correlation_mappings('00000000-0000-4000-8000-0000004801b1'), null, 'mapas: Integração de outra Organização, nulo');
select is(doctor_read.usage() ->> 'plan', 'pilot', 'uso: o plano');
select is(doctor_read.sanitization() -> 'detect_ips', 'false'::jsonb, 'sanitização: as regras da Organização');

-- Viewer: as telas de Owner ou Admin são recusadas.
select tests.clear_authentication();
select tests.authenticate_as('00000000-0000-4000-8000-00000048a002', '00000000-0000-4000-8000-0000004800a1', 'viewer');
select set_config('request.jwt.claims', (current_setting('request.jwt.claims')::jsonb || '{"aal": "aal2"}')::text, true);
select throws_ok($$select doctor_read.webhooks()$$, '42501', null, 'webhooks: Viewer é recusado');
select throws_ok($$select doctor_read.members()$$, '42501', null, 'membros: Viewer é recusado');

select * from finish();
rollback;
