-- Leituras diretas do site (ADR-0026 do jayv-doctor), quarto bloco: as telas de gestão. Cada
-- função devolve numa chamada o que a tela pedia à API em várias (Alertas: quatro rotas;
-- Webhooks: uma por webhook para as entregas). Mesmo JSON das rotas, com o RLS de quem chama;
-- o que a API reserva a Owner ou Admin com MFA confere `doctor.is_manager()` e recusa com 42501.

-- Membros e Convites pendentes (`GET /memberships` e `GET /invitations`): as duas funções do
-- banco já exigem Owner ou Admin com MFA.
create function doctor_read.members()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return jsonb_build_object(
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id, 'display_name', m.display_name, 'email', m.email, 'role', m.role,
        'mfa_enabled', m.mfa_enabled
      ) order by m.n)
      from doctor.list_members() with ordinality m(id, display_name, email, role, mfa_enabled, n)
    ), '[]'::jsonb),
    'invitations', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', i.id, 'email', i.email, 'role', i.role, 'expires_at', i.expires_at
      ) order by i.n)
      from doctor.list_invitations() with ordinality i(id, email, role, expires_at, n)
    ), '[]'::jsonb)
  );
end;
$$;

-- Alertas (Tela 13): as regras e os canais da Organização, as assinaturas de push e o horário
-- de silêncio de quem chama. A chave pública do push é configuração, não dado: fica no servidor.
create function doctor_read.alerts()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return jsonb_build_object(
    'rules', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', r.id, 'name', r.name, 'enabled', r.enabled, 'conditions', r.conditions,
        'channels', r.channels, 'quiet_hours', r.quiet_hours,
        'created_at', r.created_at, 'updated_at', r.updated_at
      ) order by r.name)
      from doctor.alert_rules r
    ), '[]'::jsonb),
    -- O webhook do Slack e do Teams está no Vault; `config` não o leva.
    'channels', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'type', c.type, 'name', c.name, 'config', c.config, 'created_at', c.created_at
      ) order by c.name)
      from doctor.notification_channels c
    ), '[]'::jsonb),
    'subscriptions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', s.id, 'endpoint', s.endpoint, 'user_agent', s.user_agent,
        'last_success_at', s.last_success_at, 'created_at', s.created_at
      ) order by s.created_at)
      from doctor.push_subscriptions s
    ), '[]'::jsonb),
    'preferences', jsonb_build_object(
      'quiet_hours', (select p.quiet_hours from doctor.alert_preferences p limit 1)
    )
  );
end;
$$;

-- Webhooks com as 50 entregas mais recentes de cada um (Owner ou Admin com MFA). O segredo de
-- assinatura não sai.
create function doctor_read.webhooks()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  if not doctor.is_manager() then
    raise insufficient_privilege using message = 'exige Owner ou Admin com MFA';
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', w.id, 'name', w.name, 'url', w.url, 'events', to_jsonb(w.events::text[]),
      'enabled', w.enabled, 'failure_count', w.failure_count, 'last_status', w.last_status,
      'last_delivery_at', w.last_delivery_at, 'disabled_reason', w.disabled_reason,
      'created_at', w.created_at,
      'deliveries', coalesce((
        select jsonb_agg(d.item order by d.created_at desc)
        from (
          select d.created_at, jsonb_build_object(
            'id', d.id, 'event', d.event, 'status', d.status, 'attempts', d.attempts,
            'response_status', d.response_status, 'latency_ms', d.latency_ms,
            'response_excerpt', d.response_excerpt, 'error', d.error, 'body', d.body,
            'resent_from', d.resent_from, 'created_at', d.created_at,
            'delivered_at', d.delivered_at, 'next_attempt_at', d.next_attempt_at
          ) as item
          from doctor.webhook_deliveries d
          where d.tenant_id = w.tenant_id and d.webhook_id = w.id
          order by d.created_at desc limit 50
        ) d
      ), '[]'::jsonb)
    ) order by w.name)
    from doctor.webhooks w
  ), '[]'::jsonb);
end;
$$;

-- Base de conhecimento (Tela 15): os 200 documentos mais novos da Organização e a Base global.
create function doctor_read.knowledge()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return jsonb_build_object(
    'documents', coalesce((
      select jsonb_agg(k.item order by k.created_at desc)
      from (
        select k.created_at, jsonb_build_object(
          'id', k.id, 'title', k.title, 'source', k.source, 'status', k.status,
          'content_type', k.content_type, 'size_bytes', k.size_bytes,
          'chunk_count', k.chunk_count, 'error', k.error, 'created_at', k.created_at
        ) as item
        from doctor.knowledge_documents k
        order by k.created_at desc limit 200
      ) k
    ), '[]'::jsonb),
    'global', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', g.id, 'slug', g.slug, 'title', g.title, 'chunk_count', g.chunk_count
      ) order by g.title)
      from doctor.global_knowledge_documents g
    ), '[]'::jsonb)
  );
end;
$$;

-- Um Conector com as 50 Sincronizações mais recentes (`GET /connectors/{id}` e `/syncs`);
-- `null` se não é da Organização. A referência da credencial (`secret_id`) não sai.
create function doctor_read.connector(target uuid)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return (
    select jsonb_build_object(
      'connector', jsonb_build_object(
        'id', c.id, 'integration_id', c.integration_id, 'provider', c.provider, 'name', c.name,
        'config', c.config, 'status', c.status, 'paused_reason', c.paused_reason,
        'consecutive_failures', c.consecutive_failures,
        'sync_interval_seconds', c.sync_interval_seconds, 'checkpoint', c.checkpoint,
        'last_sync_at', c.last_sync_at, 'last_error', c.last_error,
        'next_run_at', c.next_run_at, 'created_at', c.created_at,
        'last_sync_records', (
          select s.records from doctor.connector_syncs s
          where s.tenant_id = c.tenant_id and s.connector_id = c.id and s.finished_at is not null
          order by s.started_at desc limit 1
        )
      ),
      'syncs', coalesce((
        select jsonb_agg(s.item order by s.started_at desc)
        from (
          select s.started_at, jsonb_build_object(
            'id', s.id, 'started_at', s.started_at, 'finished_at', s.finished_at,
            'status', s.status, 'records', s.records, 'error', s.error
          ) as item
          from doctor.connector_syncs s
          where s.tenant_id = c.tenant_id and s.connector_id = c.id
          order by s.started_at desc limit 50
        ) s
      ), '[]'::jsonb)
    )
    from doctor.connectors c where c.id = target
  );
end;
$$;

-- Agentes locais (`GET /agents`), do mais novo ao mais antigo. O hash do token de registro e o
-- certificado não saem; só a impressão digital.
create function doctor_read.agents()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'integration_id', a.integration_id, 'name', a.name, 'status', a.status,
      'config', a.config, 'config_version', a.config_version,
      'cert_fingerprint', a.cert_fingerprint, 'version', a.version,
      'last_seen_at', a.last_seen_at, 'registered_at', a.registered_at,
      'revoked_at', a.revoked_at, 'registration_expires_at', a.registration_expires_at,
      'created_at', a.created_at
    ) order by a.created_at desc)
    from doctor.agents a
  ), '[]'::jsonb);
end;
$$;

-- As 50 Importações mais recentes (`GET /imports`).
create function doctor_read.imports()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return coalesce((
    select jsonb_agg(i.item order by i.created_at desc)
    from (
      select i.created_at, jsonb_build_object(
        'id', i.id, 'integration_id', i.integration_id, 'filename', i.filename,
        'size_bytes', i.size_bytes, 'format', i.format, 'status', i.status,
        'duplicate_of', i.duplicate_of, 'total_lines', i.total_lines, 'accepted', i.accepted,
        'rejected', i.rejected, 'duplicates', i.duplicates,
        'secrets_removed', i.secrets_removed, 'error', i.error, 'created_at', i.created_at
      ) as item
      from doctor.imports i
      order by i.created_at desc limit 50
    ) i
  ), '[]'::jsonb);
end;
$$;

-- Os Mapas entre sistemas de uma Integração (`GET /integrations/{id}/correlation-mappings`);
-- `null` se a Integração não é da Organização.
create function doctor_read.correlation_mappings(integration uuid)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  if not exists (select 1 from doctor.integrations i where i.id = correlation_mappings.integration) then
    return null;
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', m.id, 'integration_id', m.integration_id, 'name', m.name, 'keys', m.keys,
      'window_minutes', m.window_minutes, 'reconcile', m.reconcile, 'lookup', m.lookup,
      'created_at', m.created_at, 'updated_at', m.updated_at
    ) order by m.name)
    from doctor.correlation_mappings m
    where m.integration_id = correlation_mappings.integration
  ), '[]'::jsonb);
end;
$$;

-- Uso da Organização (`GET /usage`): plano, tolerância, cotas e o gasto de IA no mês (UTC).
create function doctor_read.usage()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return jsonb_build_object(
    'plan', coalesce((select t.plan from doctor.tenants t where t.id = doctor.current_tenant_id()), 'pilot'),
    'tolerance', coalesce((select t.quota_tolerance::float8 from doctor.tenants t where t.id = doctor.current_tenant_id()), 1.1),
    'resources', coalesce((
      select jsonb_agg(jsonb_build_object(
        'resource', u.resource, 'period', u.period, 'used', u.used::bigint,
        'quota', u.quota::bigint,
        'ratio', case when u.quota::bigint = 0 then 0 else round(u.used::numeric / u.quota::numeric, 4)::float8 end
      ))
      from doctor.my_usage() u
    ), '[]'::jsonb),
    'llm', (
      select jsonb_build_object(
        'input_tokens', coalesce(sum(l.input_tokens), 0)::bigint,
        'output_tokens', coalesce(sum(l.output_tokens), 0)::bigint,
        'cost_estimate', sum(l.cost_estimate)::float8
      )
      from doctor.usage_llm l
      where l.created_at >= date_trunc('month', now(), 'UTC')
    )
  );
end;
$$;

-- Regras de Sanitização (`GET /privacy/sanitization`); sem linha, os padrões da API.
create function doctor_read.sanitization()
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
begin
  perform doctor.read_tenant();
  return coalesce((
    select jsonb_build_object(
      'extra_patterns', r.extra_patterns, 'detect_ips', r.detect_ips,
      'allow_private_ips', r.allow_private_ips
    )
    from doctor.sanitization_rules r limit 1
  ), jsonb_build_object('extra_patterns', '{}'::jsonb, 'detect_ips', true, 'allow_private_ips', false));
end;
$$;

revoke all on function doctor_read.members() from public, anon, service_role;
revoke all on function doctor_read.alerts() from public, anon, service_role;
revoke all on function doctor_read.webhooks() from public, anon, service_role;
revoke all on function doctor_read.knowledge() from public, anon, service_role;
revoke all on function doctor_read.connector(uuid) from public, anon, service_role;
revoke all on function doctor_read.agents() from public, anon, service_role;
revoke all on function doctor_read.imports() from public, anon, service_role;
revoke all on function doctor_read.correlation_mappings(uuid) from public, anon, service_role;
revoke all on function doctor_read.usage() from public, anon, service_role;
revoke all on function doctor_read.sanitization() from public, anon, service_role;
grant execute on function doctor_read.members() to authenticated;
grant execute on function doctor_read.alerts() to authenticated;
grant execute on function doctor_read.webhooks() to authenticated;
grant execute on function doctor_read.knowledge() to authenticated;
grant execute on function doctor_read.connector(uuid) to authenticated;
grant execute on function doctor_read.agents() to authenticated;
grant execute on function doctor_read.imports() to authenticated;
grant execute on function doctor_read.correlation_mappings(uuid) to authenticated;
grant execute on function doctor_read.usage() to authenticated;
grant execute on function doctor_read.sanitization() to authenticated;
