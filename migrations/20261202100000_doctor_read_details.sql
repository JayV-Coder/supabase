-- Leituras diretas do site (ADR-0026 do jayv-doctor), terceiro bloco: as telas de investigação.
-- O detalhe do Incidente pedia à API seis rotas e depois até três Diagnósticos (duas ondas de
-- idas e voltas entre os EUA e São Paulo); agora é uma chamada. Mesmo molde para o Relatório
-- (sem o link assinado, que continua pela API), a Timeline da Execução e o Evento original.
-- Cada função devolve o que a rota da API devolve, com o RLS de quem chama; `null` quando o
-- registro não existe nesta Organização (o site responde 404).

-- O Incidente com Execuções, Regras, histórico e a situação na Base (`GET /incidents/{id}`).
create function doctor.read_incident_detail(target uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select doctor.read_incident(n, i) || jsonb_build_object(
    'resolution_note', n.resolution_note,
    'executions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', x.id, 'status', x.status, 'first_event_at', x.first_event_at,
        'duration_ms', x.duration_ms, 'event_count', x.event_count,
        'correlation_keys', x.correlation_keys
      ) order by x.first_event_at desc)
      from (
        select x.* from doctor.incident_executions ie
        join doctor.executions x on x.tenant_id = ie.tenant_id and x.id = ie.execution_id
        where ie.tenant_id = n.tenant_id and ie.incident_id = n.id
        order by x.first_event_at desc limit 50
      ) x
    ), '[]'::jsonb),
    'evidence', coalesce((
      select jsonb_agg(m.item order by m.created_at desc, m.rule_code)
      from (
        select m.created_at, m.rule_code, jsonb_build_object(
          'execution_id', m.execution_id, 'rule_code', m.rule_code,
          'rule_version', m.rule_version, 'category', d.category, 'description', d.description,
          'matched_event_ids', to_jsonb(m.matched_event_ids::text[])
        ) as item
        from doctor.incident_executions ie
        join doctor.rule_matches m on m.tenant_id = ie.tenant_id and m.execution_id = ie.execution_id
        join doctor.rule_definitions d on d.code = m.rule_code and d.version = m.rule_version
        where ie.tenant_id = n.tenant_id and ie.incident_id = n.id
        order by m.created_at desc, m.rule_code limit 50
      ) m
    ), '[]'::jsonb),
    'history', coalesce((
      select jsonb_agg(jsonb_build_object(
        'action', h.action, 'from_value', h.from_value, 'to_value', h.to_value, 'note', h.note,
        'actor_id', h.actor_id, 'created_at', h.created_at
      ) order by h.created_at)
      from doctor.incident_history h
      where h.tenant_id = n.tenant_id and h.incident_id = n.id
    ), '[]'::jsonb),
    'knowledge_document_id', k.document,
    -- A regra de doctor.promote_incident_to_knowledge: resolvido, a versão final mais nova aceita
    -- ou corrigida, e ainda fora da Base.
    'promotable', k.document is null and n.status = 'resolved' and exists (
      select 1 from doctor.diagnosis_feedback f
      where f.diagnosis_id = (
        select d.id from doctor.diagnoses d
        where d.tenant_id = n.tenant_id and d.incident_id = n.id
          and d.status in ('published', 'inconclusive', 'failed_llm')
        order by d.version desc limit 1
      ) and f.verdict in ('accepted', 'corrected')
    )
  )
  from doctor.incidents n
  join doctor.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
  cross join lateral (
    select (
      select kd.id from doctor.knowledge_documents kd
      where kd.tenant_id = n.tenant_id and kd.incident_id = n.id and kd.source = 'incident'
      limit 1
    ) as document
  ) k
  where n.id = target
$$;

-- As versões do Diagnóstico, da mais nova para a mais antiga (`GET /incidents/{id}/diagnoses`).
create function doctor.read_diagnosis_summary(d doctor.diagnoses)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select jsonb_build_object(
    'id', d.id, 'incident_id', d.incident_id, 'version', d.version, 'status', d.status,
    'stage', d.stage, 'requested_mode', d.requested_mode, 'mode', d.mode,
    'classification', d.classification, 'confidence', d.confidence::float8,
    'requires_human_review', d.requires_human_review, 'created_at', d.created_at,
    'published_at', d.published_at
  )
$$;

create function doctor.read_diagnoses(incident uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select coalesce(jsonb_agg(doctor.read_diagnosis_summary(d) order by d.version desc), '[]'::jsonb)
  from doctor.diagnoses d where d.incident_id = incident
$$;

-- Um Diagnóstico inteiro (`GET /diagnoses/{id}`): hipóteses, Evidências com o Evento a abrir,
-- recomendações e revisões.
create function doctor.read_diagnosis(target uuid)
returns jsonb
language sql
stable
set search_path = ''
as $$
  select doctor.read_diagnosis_summary(d) || jsonb_build_object(
    'probable_cause', d.probable_cause, 'responsible_system', d.responsible_system,
    'include_knowledge_base', d.include_knowledge_base,
    'verification_notes', d.verification_notes, 'provider', d.provider, 'model', d.model,
    'ruleset_version', d.ruleset_version, 'input_tokens', d.input_tokens,
    'output_tokens', d.output_tokens, 'duration_ms', d.duration_ms, 'error', d.error,
    'hypotheses', coalesce((
      select jsonb_agg(jsonb_build_object(
        'rank', h.rank, 'statement', h.statement, 'confidence', h.confidence::float8
      ) order by h.rank)
      from doctor.diagnosis_hypotheses h where h.diagnosis_id = d.id
    ), '[]'::jsonb),
    -- Da Regra, o primeiro Evento que ela apontou, com o instante: o link leva a consulta do
    -- Evento direto à partição dele.
    'evidence', coalesce((
      select jsonb_agg(jsonb_build_object(
        'rank', e.rank, 'kind', e.kind,
        'ref_id', coalesce(e.event_id, e.raw_log_object_id, e.chunk_id, e.global_chunk_id,
          e.rule_match_id, e.enrichment_id),
        'event_timestamp', coalesce(e.event_timestamp, me.timestamp),
        'label', e.label, 'finding', e.finding,
        'event_id', coalesce(e.event_id, m.matched_event_ids[1]),
        'execution_id', coalesce(ev.execution_ref, m.execution_id)
      ) order by e.rank)
      from doctor.diagnosis_evidence e
      left join doctor.rule_matches m on m.tenant_id = e.tenant_id and m.id = e.rule_match_id
      left join doctor.executions x on x.tenant_id = m.tenant_id and x.id = m.execution_id
      left join doctor.events me on me.tenant_id = m.tenant_id and me.id = m.matched_event_ids[1]
        and me.timestamp between x.first_event_at and x.last_event_at
      left join doctor.events ev on ev.tenant_id = e.tenant_id and ev.id = e.event_id
        and ev.timestamp = e.event_timestamp
      where e.diagnosis_id = d.id
    ), '[]'::jsonb),
    'recommendations', coalesce((
      select jsonb_agg(jsonb_build_object('rank', r.rank, 'text', r.text, 'kind', r.kind) order by r.rank)
      from doctor.diagnosis_recommendations r where r.diagnosis_id = d.id
    ), '[]'::jsonb),
    'feedback', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', f.id, 'verdict', f.verdict, 'correct_category', f.correct_category,
        'correct_cause', f.correct_cause, 'responsible_system', f.responsible_system,
        'comment', f.comment, 'reviewer_id', f.reviewer_id,
        'time_to_review_s', f.time_to_review_s, 'created_at', f.created_at
      ) order by f.created_at)
      from doctor.diagnosis_feedback f where f.diagnosis_id = d.id
    ), '[]'::jsonb)
  )
  from doctor.diagnoses d where d.id = target
$$;

-- Tela 6 numa chamada: o Incidente, a conversa, as versões do Diagnóstico, os chamados, a conexão
-- com o ITSM (só para quem abre chamado, `itsm`) e os Diagnósticos que a página desenha, pela
-- mesma escolha do site: a versão `wanted` (senão a final mais nova, senão a mais nova), a final
-- anterior para comparar e um novo rodando. `details` vem por id; o que faltar, o site pede à API.
create function doctor_read.incident(target uuid, wanted integer default null, itsm boolean default false)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  detail jsonb;
  shown doctor.diagnoses;
  previous uuid;
  running uuid;
begin
  perform doctor.read_tenant();
  detail := doctor.read_incident_detail(target);
  if detail is null then
    return null;
  end if;

  select d.* into shown from doctor.diagnoses d where d.incident_id = target
  order by (d.version = wanted) is true desc,
    d.status in ('published', 'inconclusive', 'failed_llm') desc, d.version desc
  limit 1;
  if shown.status in ('published', 'inconclusive', 'failed_llm') then
    select d.id into previous from doctor.diagnoses d
    where d.incident_id = target and d.version < shown.version
      and d.status in ('published', 'inconclusive', 'failed_llm')
    order by d.version desc limit 1;
  end if;
  select d.id into running from doctor.diagnoses d
  where d.incident_id = target and d.status in ('queued', 'running') and d.id is distinct from shown.id
  order by d.version desc limit 1;

  return jsonb_build_object(
    'incident', detail,
    'comments', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'author_id', c.author_id, 'external_author', c.external_author,
        'body_md', c.body_md, 'mentions', to_jsonb(c.mentions::text[]), 'created_at', c.created_at
      ) order by c.created_at)
      from doctor.incident_comments c where c.incident_id = target
    ), '[]'::jsonb),
    'diagnoses', doctor.read_diagnoses(target),
    'details', coalesce((
      select jsonb_object_agg(ids.id, doctor.read_diagnosis(ids.id))
      from (select distinct id from unnest(array[shown.id, previous, running]) as id where id is not null) ids
    ), '{}'::jsonb),
    'tickets', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', t.id, 'provider', t.provider, 'status', t.status, 'external_key', t.external_key,
        'url', t.url, 'external_status', t.external_status, 'error', t.error,
        'assignment_group', t.assignment_group, 'created_at', t.created_at,
        'last_synced_at', t.last_synced_at
      ) order by t.created_at)
      from doctor.incident_tickets t where t.incident_id = target
    ), '[]'::jsonb),
    -- A credencial (Vault) e o segredo do webhook ficam fora: as colunas são as do GRANT.
    'jira', case when itsm then (
      select jsonb_build_object(
        'status', c.status, 'sites', c.sites, 'cloud_id', c.cloud_id, 'site_url', c.site_url,
        'project_key', c.project_key, 'issue_type', c.issue_type, 'priority_map', c.priority_map,
        'custom_fields', c.custom_fields, 'sync_status', c.sync_status,
        'jira_webhook_expires_at', c.jira_webhook_expires_at, 'last_error', c.last_error
      ) from doctor.itsm_connections c where c.provider = 'jira'
    ) end,
    'servicenow', case when itsm then (
      select jsonb_build_object(
        'status', c.status, 'instance_url', c.instance_url, 'client_id', c.client_id,
        'impact_map', c.impact_map, 'assignment_groups', c.assignment_groups,
        'default_group', c.default_group, 'sync_status', c.sync_status, 'last_error', c.last_error
      ) from doctor.itsm_connections c where c.provider = 'servicenow'
    ) end
  );
end;
$$;

-- Tela 19 numa chamada: o Incidente, as versões, o histórico de relatórios com os links ativos
-- (o RLS os esconde do Viewer) e o Diagnóstico final mais novo. O download continua pela API,
-- que assina o link do Storage.
create function doctor_read.incident_report(target uuid)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  detail jsonb;
  newest uuid;
begin
  perform doctor.read_tenant();
  detail := doctor.read_incident_detail(target);
  if detail is null then
    return null;
  end if;
  select d.id into newest from doctor.diagnoses d
  where d.incident_id = target and d.status in ('published', 'inconclusive', 'failed_llm')
  order by d.version desc limit 1;

  return jsonb_build_object(
    'incident', detail,
    'diagnoses', doctor.read_diagnoses(target),
    'diagnosis', case when newest is not null then doctor.read_diagnosis(newest) end,
    'reports', coalesce((
      select jsonb_agg(r.item order by r.created_at desc)
      from (
        select r.created_at, jsonb_build_object(
          'id', r.id, 'incident_id', r.incident_id, 'diagnosis_id', r.diagnosis_id,
          'diagnosis_version', d.version, 'format', r.format,
          'include_timeline', r.include_timeline,
          'include_event_excerpts', r.include_event_excerpts, 'status', r.status,
          'size_bytes', r.size_bytes, 'content_sha256', r.content_sha256, 'error', r.error,
          'created_at', r.created_at, 'completed_at', r.completed_at,
          'shares', coalesce((
            select jsonb_agg(jsonb_build_object(
              'id', s.id, 'expires_at', s.expires_at, 'revoked_at', s.revoked_at,
              'access_count', s.access_count, 'last_accessed_at', s.last_accessed_at,
              'created_at', s.created_at
            ) order by s.created_at desc)
            from doctor.report_shares s
            where s.report_id = r.id and s.revoked_at is null and s.expires_at > now()
          ), '[]'::jsonb)
        ) as item
        from doctor.reports r
        left join doctor.diagnoses d on d.tenant_id = r.tenant_id and d.id = r.diagnosis_id
        where r.incident_id = target
        order by r.created_at desc limit 50
      ) r
    ), '[]'::jsonb)
  );
end;
$$;

-- Tela 8 (`GET /executions/{id}`): a Execução (a sobrevivente, se foi fundida), a Timeline com as
-- Regras que apontam cada Evento e uma Regra por código (a avaliação mais recente).
create function doctor_read.execution(target uuid)
returns jsonb
language plpgsql
stable
set search_path = ''
as $$
declare
  x doctor.executions;
  summary jsonb;
  rules jsonb;
begin
  perform doctor.read_tenant();
  select e.* into x from doctor.executions e
  where e.id = coalesce((select m.merged_into from doctor.executions m where m.id = target), target);
  if x.id is null then
    return null;
  end if;

  select jsonb_build_object(
    'id', x.id, 'integration_id', x.integration_id, 'integration_name', i.name,
    'environment', i.environment, 'status', x.status, 'low_confidence', x.low_confidence,
    'first_event_at', x.first_event_at, 'last_event_at', x.last_event_at,
    'duration_ms', x.duration_ms, 'event_count', x.event_count, 'closed_at', x.closed_at,
    'correlation_keys', x.correlation_keys,
    'incident', case when inc.id is null then null else jsonb_build_object(
      'id', inc.id, 'title', inc.title, 'severity', inc.severity, 'status', inc.status) end
  ) into summary
  from doctor.integrations i
  left join doctor.incident_executions ie on ie.tenant_id = x.tenant_id and ie.execution_id = x.id
  left join doctor.incidents inc on inc.tenant_id = ie.tenant_id and inc.id = ie.incident_id
  where i.tenant_id = x.tenant_id and i.id = x.integration_id
  limit 1;

  select coalesce(jsonb_agg(jsonb_build_object(
    'rule_code', h.rule_code, 'rule_version', h.rule_version, 'category', h.category,
    'description', h.description, 'matched_event_ids', to_jsonb(h.matched_event_ids)
  ) order by h.rule_code), '[]'::jsonb) into rules
  from (
    select distinct on (m.rule_code) m.rule_code, m.rule_version, d.category, d.description,
      m.matched_event_ids::text[] as matched_event_ids
    from doctor.rule_matches m
    join doctor.rule_definitions d on d.code = m.rule_code and d.version = m.rule_version
    where m.tenant_id = x.tenant_id and m.execution_id = x.id
    order by m.rule_code, m.created_at desc
  ) h;

  return summary || jsonb_build_object(
    'rules', rules,
    -- O intervalo da Execução leva o Postgres só às partições dela.
    'events', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', e.id, 'timestamp', e.timestamp, 'severity', e.severity, 'operation', e.operation,
        'source', e.source, 'error', e.error, 'execution_id', e.execution_id,
        'trace_id', e.trace_id, 'business_reference', e.business_reference,
        'correlated_by', e.correlated_by,
        'rule_codes', coalesce((
          select jsonb_agg(hit ->> 'rule_code' order by hit ->> 'rule_code')
          from jsonb_array_elements(rules) hit
          where hit -> 'matched_event_ids' ? e.id::text
        ), '[]'::jsonb)
      ) order by e.timestamp, e.id)
      from doctor.events e
      where e.tenant_id = x.tenant_id and e.execution_ref = x.id
        and e.timestamp between x.first_event_at and x.last_event_at
    ), '[]'::jsonb)
  );
end;
$$;

-- Tela 9 (`GET /events/{id}`): o Evento normalizado (já sanitizado) e o Log bruto de onde veio,
-- sem o caminho no Storage. `at`, o instante vindo da Timeline, leva a consulta à partição dele.
create function doctor_read.event(target uuid, at timestamptz default null)
returns jsonb
language plpgsql
stable
set search_path = ''
set plan_cache_mode = force_custom_plan
as $$
begin
  perform doctor.read_tenant();
  return (
    select jsonb_build_object(
      'id', e.id, 'execution_ref', e.execution_ref, 'integration_id', e.integration_id,
      'timestamp', e.timestamp, 'ingested_at', e.ingested_at,
      'schema_version', e.schema_version, 'severity', e.severity, 'operation', e.operation,
      'source', e.source, 'error', e.error, 'execution_id', e.execution_id,
      'trace_id', e.trace_id, 'business_context', e.business_context,
      'attributes', e.attributes, 'sanitization_report', e.sanitization_report,
      'correlated_by', e.correlated_by,
      'raw_log', case when r.id is null then null else jsonb_build_object(
        'id', r.id, 'source', r.source, 'expires_at', r.expires_at,
        'retention_days_left', greatest(0, ceil(extract(epoch from (r.expires_at - now())) / 86400))::int,
        'import_filename', imp.filename
      ) end
    )
    from doctor.events e
    left join doctor.raw_log_objects r on r.tenant_id = e.tenant_id and r.id = e.raw_log_object_id
    left join doctor.imports imp on imp.tenant_id = r.tenant_id and imp.raw_log_object_id = r.id
    where e.id = target
      and (event.at is null or e.timestamp between event.at - interval '1 second' and event.at + interval '1 second')
    limit 1
  );
end;
$$;

revoke all on function doctor.read_incident_detail(uuid) from public, anon, service_role;
revoke all on function doctor.read_diagnosis_summary(doctor.diagnoses) from public, anon, service_role;
revoke all on function doctor.read_diagnoses(uuid) from public, anon, service_role;
revoke all on function doctor.read_diagnosis(uuid) from public, anon, service_role;
grant execute on function doctor.read_incident_detail(uuid) to authenticated;
grant execute on function doctor.read_diagnosis_summary(doctor.diagnoses) to authenticated;
grant execute on function doctor.read_diagnoses(uuid) to authenticated;
grant execute on function doctor.read_diagnosis(uuid) to authenticated;

revoke all on function doctor_read.incident(uuid, integer, boolean) from public, anon, service_role;
revoke all on function doctor_read.incident_report(uuid) from public, anon, service_role;
revoke all on function doctor_read.execution(uuid) from public, anon, service_role;
revoke all on function doctor_read.event(uuid, timestamptz) from public, anon, service_role;
grant execute on function doctor_read.incident(uuid, integer, boolean) to authenticated;
grant execute on function doctor_read.incident_report(uuid) to authenticated;
grant execute on function doctor_read.execution(uuid) to authenticated;
grant execute on function doctor_read.event(uuid, timestamptz) to authenticated;
