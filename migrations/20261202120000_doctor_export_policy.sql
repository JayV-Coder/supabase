-- Política de exportação por Organização (#49 do jayv-doctor): quais Papéis baixam o Log bruto e
-- o relatório técnico. Só restringe o que o Papel já podia (Log bruto: Analyst ou acima;
-- relatório: todos), e o Owner nunca sai da lista, para a Organização não se trancar fora.
-- O bloqueio vale em todos os caminhos: a função que entrega o Log bruto, as políticas do
-- Storage (quem tem o token não assina a URL por fora) e a API, que confere antes de assinar.

alter table doctor.tenants
  add column raw_log_download_roles text[] not null default array['owner', 'admin', 'analyst']
    check (raw_log_download_roles <@ array['owner', 'admin', 'analyst'] and 'owner' = any(raw_log_download_roles)),
  add column report_download_roles text[] not null default array['owner', 'admin', 'analyst', 'viewer']
    check (report_download_roles <@ array['owner', 'admin', 'analyst', 'viewer'] and 'owner' = any(report_download_roles));
comment on column doctor.tenants.raw_log_download_roles is
  'Papéis que baixam o Log bruto (#49). Subconjunto de Owner, Admin e Analyst, sempre com o Owner.';
comment on column doctor.tenants.report_download_roles is
  'Papéis que baixam e compartilham o relatório técnico (#49). Sempre com o Owner.';

grant select (raw_log_download_roles, report_download_roles) on doctor.tenants to authenticated;

-- O Papel de quem chama na Organização ativa está na lista da política? `kind`: 'raw_log' ou
-- 'report'. Sem Vínculo, falso.
create function doctor.can_export(kind text)
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce((
    select m.role = any(case kind when 'raw_log' then t.raw_log_download_roles
                                  when 'report' then t.report_download_roles end)
    from doctor.tenants t
    join doctor.memberships m on m.tenant_id = t.id and m.user_id = auth.uid()
    where t.id = doctor.current_tenant_id()
  ), false)
$$;

-- Owner ou Admin com MFA trocam as listas; a auditoria de `tenants` registra a mudança.
create function doctor.set_export_policy(raw_log_roles text[], report_roles text[])
returns void
language plpgsql
security definer
set search_path = ''
as $$
begin
  perform doctor.require_manager();
  update doctor.tenants t set
    raw_log_download_roles = coalesce(raw_log_roles, t.raw_log_download_roles),
    report_download_roles = coalesce(report_roles, t.report_download_roles)
  where t.id = doctor.current_tenant_id();
end;
$$;

-- O Log bruto: além do Papel, a política. DR113: bloqueado pela política (a API responde
-- `export_blocked`, e a tela explica).
create or replace function doctor.request_raw_log_download(target uuid)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare
  tenant uuid := doctor.current_tenant_id();
  path text;
begin
  if not doctor.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  if not doctor.can_export('raw_log') then
    raise exception 'a política da Organização bloqueia o download do Log bruto' using errcode = 'DR113';
  end if;
  select r.storage_path into path
  from doctor.raw_log_objects r
  where r.tenant_id = tenant and r.id = target and r.expires_at > now();
  if path is null then
    raise no_data_found using message = 'Log bruto não encontrado ou vencido';
  end if;
  perform doctor.record_audit(tenant, 'raw_log.downloaded', target::text);
  return path;
end;
$$;

alter policy doctor_raw_logs_select on storage.objects using (
  bucket_id = 'doctor-raw-logs'
  and (storage.foldername(name))[1] = (select doctor.current_tenant_id())::text
  and (select doctor.has_member_role('owner', 'admin', 'analyst'))
  and (select doctor.can_export('raw_log'))
);
alter policy doctor_reports_select on storage.objects using (
  bucket_id = 'doctor-reports'
  and (storage.foldername(name))[1] = (select doctor.current_tenant_id())::text
  and (select doctor.has_member_role('owner', 'admin', 'analyst', 'viewer'))
  and (select doctor.can_export('report'))
);

revoke all on function doctor.can_export(text) from public, anon, service_role;
revoke all on function doctor.set_export_policy(text[], text[]) from public, anon, service_role;
grant execute on function doctor.can_export(text) to authenticated;
grant execute on function doctor.set_export_policy(text[], text[]) to authenticated;
