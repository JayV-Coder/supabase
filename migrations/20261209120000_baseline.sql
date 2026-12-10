-- Soren baseline
--
-- The whole Soren database, applied from zero on the new project. It replaces
-- the 271 migrations of the repository shared with jayv-coder: the new project
-- starts empty, so there is no history to preserve.
--
--   public      the minimum shared with the site: profiles, Organizations and
--               members, invites, the admin role and the profile photo.
--   soren       product tables and helpers. Out of the data API (PostgREST).
--   soren_read  functions the site calls straight on Supabase, with the
--               caller's RLS. The only product schema exposed in the data API.
--
-- The tenant comes only from the JWT (`tenant_id` and `tenant_role`), issued
-- by the Custom Access Token Hook at `soren.custom_access_token_hook`.
--
-- Rule from here on: an applied migration is never edited; a fix becomes a
-- new migration with a later timestamp than this one.

SET statement_timeout = 0;
SET lock_timeout = 0;
SET idle_in_transaction_session_timeout = 0;
SET transaction_timeout = 0;
SET client_encoding = 'UTF8';
SET standard_conforming_strings = on;
SELECT pg_catalog.set_config('search_path', '', false);
SET check_function_bodies = false;
SET xmloption = content;
SET client_min_messages = warning;
SET row_security = off;

--
-- Name: public; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA IF NOT EXISTS public;


--
-- Name: SCHEMA public; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA public IS 'standard public schema';


--
-- Name: soren; Type: SCHEMA; Schema: -; Owner: -
--

CREATE EXTENSION IF NOT EXISTS vector WITH SCHEMA extensions;

CREATE SCHEMA soren;


--
-- Name: SCHEMA soren; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA soren IS 'Integration AI Soren: tabelas e helpers de tenancy. Não exposto pelo PostgREST.';


--
-- Name: soren_read; Type: SCHEMA; Schema: -; Owner: -
--

CREATE SCHEMA soren_read;


--
-- Name: SCHEMA soren_read; Type: COMMENT; Schema: -; Owner: -
--

COMMENT ON SCHEMA soren_read IS 'Leituras do site direto no Supabase (ADR-0026): funções com o RLS de quem chama.';


--
-- Name: accept_invite(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.accept_invite(invite uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  pending public.organization_invites := public.my_invite(invite);
begin
  insert into public.organization_members (org_id, user_id, role) values (pending.org_id, auth.uid(), pending.role)
    on conflict (org_id, user_id) do nothing;
  update public.organization_invites i set status = 'accepted' where i.id = pending.id;
  return pending.org_id;
end;
$$;


--
-- Name: account_has_password(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.account_has_password() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((select encrypted_password <> '' from auth.users where id = auth.uid()), false);
$$;


--
-- Name: create_organization(text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.create_organization(name text, slug text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  org uuid;
begin
  if auth.uid() is null then raise exception 'org.forbidden'; end if;
  if exists (select 1 from public.organizations o where o.slug = lower(btrim(create_organization.slug))) then raise exception 'org.slugTaken'; end if;
  insert into public.organizations (name, slug, created_by) values (btrim(name), lower(btrim(slug)), auth.uid()) returning id into org;
  insert into public.organization_members (org_id, user_id, role) values (org, auth.uid(), 'owner');
  return org;
end;
$$;


--
-- Name: decline_invite(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.decline_invite(invite uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  pending public.organization_invites := public.my_invite(invite);
begin
  update public.organization_invites i set status = 'declined' where i.id = pending.id;
end;
$$;


--
-- Name: delete_organization(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.delete_organization(org uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.org_require(org, array['owner']);
  delete from public.organizations where id = org;
end;
$$;


--
-- Name: find_users(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.find_users(query text) RETURNS TABLE(user_id uuid, username text, display_name text, avatar_url text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  wanted text := ltrim(lower(btrim(query)), '@');
  pattern text;
begin
  if auth.uid() is null or char_length(wanted) < 2 then return; end if;
  pattern := replace(replace(replace(wanted, '\', '\\'), '%', '\%'), '_', '\_');
  return query
    select p.user_id, p.username, p.display_name, p.avatar_url
    from public.profiles p
    where lower(p.username) like '%' || pattern || '%'
       or lower(p.display_name) like '%' || pattern || '%'
    order by
      (lower(p.username) = wanted) desc,
      (lower(p.username) like pattern || '%') desc,
      (lower(p.display_name) like pattern || '%') desc,
      char_length(p.username), p.username
    limit 8;
end;
$$;


--
-- Name: invite_member(uuid, text, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.invite_member(org uuid, target text, role text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  wanted text := lower(btrim(target));
  person uuid;
  invite uuid;
begin
  perform public.org_require(org, array['owner', 'maintainer']);
  if role not in ('maintainer', 'member') then raise exception 'org.forbidden'; end if;
  if wanted like '%@%' and wanted !~ '^@' then
    if exists (select 1 from public.organization_members m join auth.users u on u.id = m.user_id where m.org_id = org and lower(u.email) = wanted) then
      raise exception 'org.alreadyMember';
    end if;
    if exists (select 1 from public.organization_invites i where i.org_id = org and i.email = wanted and i.status = 'pending' and i.expires_at > now()) then
      raise exception 'org.alreadyInvited';
    end if;
    -- The overdue pending row steps out of the unique index's way.
    update public.organization_invites i set status = 'revoked' where i.org_id = org and i.email = wanted and i.status = 'pending';
    insert into public.organization_invites (org_id, email, role, invited_by) values (org, wanted, role, auth.uid()) returning id into invite;
  else
    select p.user_id into person from public.profiles p where p.username = ltrim(wanted, '@');
    if person is null then raise exception 'org.userNotFound'; end if;
    if exists (select 1 from public.organization_members m where m.org_id = org and m.user_id = person) then raise exception 'org.alreadyMember'; end if;
    if exists (select 1 from public.organization_invites i where i.org_id = org and i.invited_user_id = person and i.status = 'pending' and i.expires_at > now()) then
      raise exception 'org.alreadyInvited';
    end if;
    update public.organization_invites i set status = 'revoked' where i.org_id = org and i.invited_user_id = person and i.status = 'pending';
    insert into public.organization_invites (org_id, invited_user_id, role, invited_by) values (org, person, role, auth.uid()) returning id into invite;
  end if;
  return invite;
end;
$$;


--
-- Name: is_admin(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.is_admin() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (select 1 from public.admins where user_id = (select auth.uid()))
$$;


--
-- Name: leave_organization(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.leave_organization(org uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.org_require(org, array['owner', 'maintainer', 'member']);
  delete from public.organization_members where org_id = org and user_id = auth.uid();
end;
$$;


--
-- Name: my_confirmed_email(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_confirmed_email() RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select lower(email) from auth.users where id = auth.uid() and email_confirmed_at is not null;
$$;


SET default_tablespace = '';

SET default_table_access_method = heap;

--
-- Name: organization_invites; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.organization_invites (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    org_id uuid NOT NULL,
    invited_user_id uuid,
    email text,
    role text NOT NULL,
    invited_by uuid,
    status text DEFAULT 'pending'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    expires_at timestamp with time zone DEFAULT (now() + '14 days'::interval) NOT NULL,
    CONSTRAINT organization_invites_check CHECK (((invited_user_id IS NULL) <> (email IS NULL))),
    CONSTRAINT organization_invites_email_check CHECK (((email = lower(email)) AND (email ~~ '%_@_%'::text))),
    CONSTRAINT organization_invites_role_check CHECK ((role = ANY (ARRAY['maintainer'::text, 'member'::text]))),
    CONSTRAINT organization_invites_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'accepted'::text, 'declined'::text, 'revoked'::text])))
);


--
-- Name: my_invite(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_invite(invite uuid) RETURNS public.organization_invites
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  found_invite public.organization_invites;
begin
  select * into found_invite from public.organization_invites i where i.id = invite and i.status = 'pending';
  if found_invite.id is null then raise exception 'org.inviteGone'; end if;
  if found_invite.invited_user_id is not null and found_invite.invited_user_id <> auth.uid() then raise exception 'org.forbidden'; end if;
  if found_invite.email is not null then
    if not exists (select 1 from auth.users u where u.id = auth.uid() and lower(u.email) = found_invite.email) then raise exception 'org.forbidden'; end if;
    if public.my_confirmed_email() is null then raise exception 'org.emailUnconfirmed'; end if;
  end if;
  if found_invite.expires_at <= now() then raise exception 'org.inviteExpired'; end if;
  return found_invite;
end;
$$;


--
-- Name: my_invites(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.my_invites() RETURNS TABLE(id uuid, org_id uuid, org_name text, org_slug text, role text, invited_by_username text, created_at timestamp with time zone, expires_at timestamp with time zone)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select i.id, o.id, o.name, o.slug, i.role, p.username, i.created_at, i.expires_at
  from public.organization_invites i
  join public.organizations o on o.id = i.org_id
  left join public.profiles p on p.user_id = i.invited_by
  where i.status = 'pending' and i.expires_at > now()
    and (i.invited_user_id = auth.uid() or (i.email is not null and i.email = public.my_confirmed_email()))
  order by i.created_at desc;
$$;


--
-- Name: org_require(uuid, text[]); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.org_require(org uuid, allowed text[]) RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  mine text := public.org_role(org);
begin
  if mine is null or not (mine = any (allowed)) then raise exception 'org.forbidden'; end if;
  return mine;
end;
$$;


--
-- Name: org_role(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.org_role(org uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select role from public.organization_members where org_id = org and user_id = auth.uid();
$$;


--
-- Name: organization_invites_view(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.organization_invites_view(org uuid) RETURNS TABLE(id uuid, username text, email text, role text, invited_by_username text, created_at timestamp with time zone, expires_at timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.org_require(org, array['owner', 'maintainer']);
  return query
    select i.id, p.username, i.email, i.role, b.username, i.created_at, i.expires_at
    from public.organization_invites i
    left join public.profiles p on p.user_id = i.invited_user_id
    left join public.profiles b on b.user_id = i.invited_by
    where i.org_id = org and i.status = 'pending'
    order by i.created_at desc;
end;
$$;


--
-- Name: organization_members_keep_owner(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.organization_members_keep_owner() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  -- Deleting the organization or the account takes the row along: then there is
  -- nothing to write.
  if not exists (select 1 from public.organizations where id = old.org_id)
     or not exists (select 1 from auth.users where id = old.user_id) then
    return coalesce(new, old);
  end if;
  if old.role = 'owner' and (tg_op = 'DELETE' or new.role <> 'owner')
     and not exists (select 1 from public.organization_members where org_id = old.org_id and role = 'owner' and user_id <> old.user_id) then
    raise exception 'org.lastOwner';
  end if;
  return coalesce(new, old);
end;
$$;


--
-- Name: organization_members_view(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.organization_members_view(org uuid) RETURNS TABLE(user_id uuid, username text, display_name text, avatar_url text, role text, joined_at timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.org_require(org, array['owner', 'maintainer', 'member']);
  return query
    select m.user_id, p.username, p.display_name, p.avatar_url, m.role, m.joined_at
    from public.organization_members m join public.profiles p on p.user_id = m.user_id
    where m.org_id = org
    order by case m.role when 'owner' then 0 when 'maintainer' then 1 else 2 end, p.username;
end;
$$;


--
-- Name: profile_avatar(jsonb); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.profile_avatar(meta jsonb) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select left(coalesce(nullif(meta->>'avatar_url', ''), nullif(meta->>'picture', '')), 500);
$$;


--
-- Name: profile_name(jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.profile_name(meta jsonb, email text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select left(coalesce(
    nullif(btrim(meta->>'display_name'), ''),
    nullif(btrim(meta->>'full_name'), ''),
    nullif(btrim(meta->>'name'), ''),
    nullif(btrim(meta->>'user_name'), ''),
    nullif(btrim(meta->>'preferred_username'), ''),
    nullif(split_part(coalesce(email, ''), '@', 1), ''),
    'user'), 60);
$$;


--
-- Name: profile_photo_clear(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.profile_photo_clear() RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  me uuid := auth.uid();
  fallback text;
begin
  if me is null then raise exception 'site.session.failed'; end if;
  select public.profile_avatar(u.raw_user_meta_data) into fallback from auth.users u where u.id = me;
  perform set_config('soren.profile_photo', 'on', true);
  update public.profiles p set avatar_url = fallback, avatar_custom = false where p.user_id = me;
  perform set_config('soren.profile_photo', '', true);
  return fallback;
end;
$$;


--
-- Name: profile_photo_set(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.profile_photo_set(url text) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  me uuid := auth.uid();
  object text;
begin
  if me is null then raise exception 'site.session.failed'; end if;
  object := substring(coalesce(url, '') from ('^https://[A-Za-z0-9.:-]+/storage/v1/object/public/avatars/(' || me::text || '/[A-Za-z0-9._-]{1,120})$'));
  if object is null or char_length(url) > 500 then raise exception 'site.account.photo.invalid'; end if;
  if not exists (select 1 from storage.objects o where o.bucket_id = 'avatars' and o.name = object) then
    raise exception 'site.account.photo.invalid';
  end if;
  perform set_config('soren.profile_photo', 'on', true);
  update public.profiles p set avatar_url = url, avatar_custom = true where p.user_id = me;
  perform set_config('soren.profile_photo', '', true);
  return url;
end;
$_$;


--
-- Name: profiles_avatar(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.profiles_avatar() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform set_config('soren.profile_photo', 'on', true);
  update public.profiles set avatar_url = public.profile_avatar(new.raw_user_meta_data)
    where user_id = new.id and not avatar_custom;
  perform set_config('soren.profile_photo', '', true);
  return new;
end;
$$;


--
-- Name: profiles_create(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.profiles_create() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into public.profiles (user_id, display_name, username, avatar_url)
  values (new.id, public.profile_name(new.raw_user_meta_data, new.email),
          public.username_free(public.username_base(new.raw_user_meta_data, new.email)),
          public.profile_avatar(new.raw_user_meta_data))
  on conflict (user_id) do nothing;
  return new;
end;
$$;


--
-- Name: profiles_touch(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.profiles_touch() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.user_id := old.user_id;
  new.created_at := old.created_at;
  new.updated_at := now();
  if coalesce(current_setting('soren.admin_profile', true), '') = 'on' then
    return new;
  end if;
  -- The stamp never returns to null and never moves once set; the time is the database's.
  if old.username_set_at is not null then
    new.username_set_at := old.username_set_at;
    if new.username is distinct from old.username then
      raise exception 'profile.username.locked' using errcode = 'P0001';
    end if;
  elsif new.username_set_at is not null then
    new.username_set_at := now();
  end if;
  return new;
end;
$$;


--
-- Name: remove_member(uuid, uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.remove_member(org uuid, member uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  mine text := public.org_require(org, array['owner', 'maintainer']);
  theirs text;
begin
  select m.role into theirs from public.organization_members m where m.org_id = org and m.user_id = member;
  if theirs is null then raise exception 'org.notMember'; end if;
  if mine = 'maintainer' and theirs <> 'member' then raise exception 'org.forbidden'; end if;
  delete from public.organization_members m where m.org_id = org and m.user_id = member;
end;
$$;


--
-- Name: rename_organization(uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.rename_organization(org uuid, name text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.org_require(org, array['owner', 'maintainer']);
  update public.organizations set name = btrim(rename_organization.name) where id = org;
end;
$$;


--
-- Name: revoke_invite(uuid); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.revoke_invite(invite uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  org uuid;
begin
  select org_id into org from public.organization_invites where id = invite and status = 'pending';
  if org is null then raise exception 'org.inviteGone'; end if;
  perform public.org_require(org, array['owner', 'maintainer']);
  update public.organization_invites set status = 'revoked' where id = invite;
end;
$$;


--
-- Name: second_factor_ok(); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.second_factor_ok() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select auth.uid() is null
      or coalesce(auth.jwt() ->> 'aal', 'aal1') = 'aal2'
      or not exists (select 1 from auth.mfa_factors f where f.user_id = auth.uid() and f.status::text = 'verified');
$$;


--
-- Name: set_member_role(uuid, uuid, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.set_member_role(org uuid, member uuid, role text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform public.org_require(org, array['owner']);
  if role not in ('owner', 'maintainer', 'member') then raise exception 'org.forbidden'; end if;
  update public.organization_members m set role = set_member_role.role where m.org_id = org and m.user_id = member;
  if not found then raise exception 'org.notMember'; end if;
end;
$$;


--
-- Name: username_available(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.username_available(name text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select public.username_ok(name)
     and not exists (select 1 from public.profiles where username = name and user_id <> auth.uid());
$$;


--
-- Name: username_base(jsonb, text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.username_base(meta jsonb, email text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  with raw as (
    select lower(translate(coalesce(
      nullif(btrim(meta->>'user_name'), ''),
      nullif(btrim(meta->>'preferred_username'), ''),
      nullif(split_part(coalesce(email, ''), '@', 1), ''),
      'user'),
      'áàâãäåçéèêëíìîïñóòôõöúùûüýÿÁÀÂÃÄÅÇÉÈÊËÍÌÎÏÑÓÒÔÕÖÚÙÛÜÝ',
      'aaaaaaceeeeiiiinooooouuuuyyaaaaaaceeeeiiiinooooouuuuy')) as name
  ), slug as (
    select btrim(left(regexp_replace(regexp_replace(name, '[^a-z0-9_-]+', '-', 'g'), '[-_]{2,}', '-', 'g'), 24), '-_') as name from raw
  )
  select case when char_length(name) >= 3 then name else 'user' || name end from slug;
$$;


--
-- Name: username_free(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.username_free(base text) RETURNS text
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  candidate text := base;
  n int := 1;
begin
  while exists (select 1 from public.profiles where username = candidate) loop
    n := n + 1;
    candidate := base || '-' || n;
  end loop;
  return candidate;
end;
$$;


--
-- Name: username_ok(text); Type: FUNCTION; Schema: public; Owner: -
--

CREATE FUNCTION public.username_ok(name text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $_$
  select coalesce(name ~ '^[a-z0-9][a-z0-9_-]{1,28}[a-z0-9]$', false);
$_$;


--
-- Name: accept_agent_batch(text, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.accept_agent_batch(secret_hash text, events jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  found_agent record;
  batch_id uuid;
begin
  select * into found_agent from soren.resolve_agent(accept_agent_batch.secret_hash);
  if found_agent.agent_id is null then
    raise exception 'agente inválido ou revogado' using errcode = 'DR071';
  end if;
  insert into soren.ingestion_batches (tenant_id, integration_id, agent_id, events, event_count)
  values (found_agent.tenant_id, found_agent.integration_id, found_agent.agent_id, events,
    jsonb_array_length(events))
  returning id into batch_id;
  update soren.agents set last_seen_at = now() where id = found_agent.agent_id;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (found_agent.tenant_id, 'ingestion.raw', jsonb_build_object('batch_id', batch_id));
  return batch_id;
end;
$$;


--
-- Name: accept_ingestion_batch(text, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.accept_ingestion_batch(token_hash text, events jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  token record;
  batch_id uuid;
begin
  select * into token from soren.resolve_ingestion_token(accept_ingestion_batch.token_hash);
  insert into soren.ingestion_batches (tenant_id, integration_id, token_id, events, event_count)
  values (token.tenant_id, token.integration_id, token.token_id, events, jsonb_array_length(events))
  returning id into batch_id;
  update soren.ingestion_tokens set last_used_at = now() where id = token.token_id;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (token.tenant_id, 'ingestion.raw', jsonb_build_object('batch_id', batch_id));
  return batch_id;
end;
$$;


--
-- Name: accept_invitation(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.accept_invitation(token_hash text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  user_id uuid := auth.uid();
  invitation soren.invitations;
  confirmed_email text;
begin
  if user_id is null then
    raise insufficient_privilege using message = 'sessão obrigatória';
  end if;

  select * into invitation from soren.invitations i
  where i.token_hash = accept_invitation.token_hash
  for update;
  if not found then
    raise no_data_found using message = 'convite não encontrado';
  end if;
  if invitation.accepted_at is not null or invitation.expires_at < now() or not exists (
    select 1 from soren.tenants t where t.id = invitation.tenant_id and t.status = 'active'
  ) then
    raise exception 'convite expirado ou usado' using errcode = 'DR002';
  end if;

  select lower(u.email) into confirmed_email
  from auth.users u
  where u.id = user_id and u.email_confirmed_at is not null;
  if confirmed_email is distinct from invitation.email then
    raise exception 'convite de outro e-mail' using errcode = 'DR003';
  end if;

  insert into public.organization_members (org_id, user_id, role)
  values (invitation.tenant_id, user_id, 'member')
  on conflict do nothing;
  insert into soren.memberships (tenant_id, user_id, role)
  values (invitation.tenant_id, user_id, invitation.role)
  on conflict on constraint memberships_tenant_id_user_id_key do nothing;
  -- An invite does not change the Role: here it would work around the Owner rules.
  if not found then
    raise exception 'já tem Papel' using errcode = 'DR004';
  end if;
  insert into soren.user_active_tenant (user_id, tenant_id)
  values (user_id, invitation.tenant_id)
  on conflict on constraint user_active_tenant_pkey do update set tenant_id = excluded.tenant_id;

  update soren.invitations i set accepted_at = now() where i.id = invitation.id;
  return invitation.tenant_id;
end;
$$;


--
-- Name: access_problem(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.access_problem() RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select case when claim.tenant is not null and auth.uid() is not null
    then soren.tenant_access(claim.tenant) end
  from (select nullif(auth.jwt() ->> 'tenant_id', '')::uuid as tenant) claim
$$;


--
-- Name: report_shares; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.report_shares (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    report_id uuid NOT NULL,
    token_hash text NOT NULL,
    download_url text NOT NULL,
    expires_at timestamp with time zone NOT NULL,
    revoked_at timestamp with time zone,
    revoked_by uuid,
    access_count integer DEFAULT 0 NOT NULL,
    last_accessed_at timestamp with time zone,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT report_shares_access_count_check CHECK ((access_count >= 0)),
    CONSTRAINT report_shares_check CHECK ((expires_at <= (created_at + '7 days'::interval))),
    CONSTRAINT report_shares_download_url_check CHECK ((char_length(download_url) <= 2000)),
    CONSTRAINT report_shares_token_hash_check CHECK ((token_hash ~ '^[0-9a-f]{64}$'::text))
);


--
-- Name: TABLE report_shares; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.report_shares IS 'Link compartilhável de um Relatório técnico (7 dias, revogável).';


--
-- Name: active_report_share(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.active_report_share(token_hash text) RETURNS soren.report_shares
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select s.* from soren.report_shares s
  join soren.reports r on r.tenant_id = s.tenant_id and r.id = s.report_id and r.status = 'ready'
  join soren.tenants t on t.id = s.tenant_id
    and t.status = 'active' and t.deletion_scheduled_for is null
  join soren.memberships m on m.tenant_id = s.tenant_id and m.user_id = s.created_by
    and m.role in ('owner', 'admin', 'analyst')
  where s.token_hash = active_report_share.token_hash
    and s.revoked_at is null and s.expires_at > now()
$$;


--
-- Name: add_incident_comment(uuid, text, uuid[]); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.add_incident_comment(target uuid, body text, mentioned uuid[]) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  created uuid;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  if not exists (select 1 from soren.incidents i where i.tenant_id = tenant and i.id = target) then
    raise no_data_found using message = 'Incidente não encontrado';
  end if;
  -- A mention of someone outside the Organization is dropped, with no error: the text stays.
  insert into soren.incident_comments (tenant_id, incident_id, author_id, body_md, mentions)
  values (
    tenant, target, auth.uid(), body,
    coalesce(array(
      select distinct m.user_id from soren.memberships m
      where m.tenant_id = tenant and m.user_id = any (mentioned)
    ), '{}')
  )
  returning id into created;
  return created;
end;
$$;


--
-- Name: add_sso_domain(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.add_sso_domain(domain text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.require_sso_owner();
  clean text := lower(btrim(add_sso_domain.domain));
  created uuid;
begin
  if exists (select 1 from soren.sso_domains d
      where d.domain = clean and d.verified_at is not null and d.tenant_id <> tenant) then
    raise exception 'domínio já verificado por outra Organização' using errcode = 'DR100';
  end if;
  insert into soren.sso_domains (tenant_id, domain) values (tenant, clean)
  on conflict on constraint sso_domains_tenant_id_domain_key do nothing
  returning id into created;
  if created is null then
    raise exception 'domínio já cadastrado' using errcode = 'DR100';
  end if;
  perform soren.record_audit(tenant, 'sso.domain_added', created::text);
  return created;
end;
$$;


--
-- Name: agent_seen(text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.agent_seen(secret_hash text, version text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update soren.agents a set last_seen_at = now(), version = left(agent_seen.version, 40)
  where a.secret_hash = agent_seen.secret_hash and a.status = 'active'
$$;


--
-- Name: ai_profile_status(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.ai_profile_status() RETURNS TABLE(profile text, checked_at timestamp with time zone, ok boolean, in_region boolean, hosts text[], region text, detail text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select t.ai_profile, c.checked_at, c.ok, c.in_region, c.hosts, c.region, c.detail
  from soren.tenants t
  left join lateral (
    select * from soren.ai_profile_checks c
    where c.profile = t.ai_profile and c.target = coalesce(t.ai_project, 'platform')
    order by c.checked_at desc limit 1
  ) c on true
  where t.id = soren.current_tenant_id()
$$;


--
-- Name: alert_audience(uuid, boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.alert_audience(tenant uuid, everyone boolean) RETURNS TABLE(user_id uuid, email text, quiet_hours jsonb)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select m.user_id, u.email::text, p.quiet_hours
  from soren.memberships m
  join auth.users u on u.id = m.user_id
  left join soren.alert_preferences p on p.tenant_id = m.tenant_id and p.user_id = m.user_id
  where m.tenant_id = alert_audience.tenant
    and (alert_audience.everyone or m.role in ('owner', 'admin'))
  order by m.user_id
$$;


--
-- Name: assign_incident_number(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.assign_incident_number() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into soren.incident_counters as c (tenant_id, last_number)
  values (new.tenant_id, 1)
  on conflict (tenant_id) do update set last_number = c.last_number + 1, updated_at = now()
  returning last_number into new.number;
  return new;
end;
$$;


--
-- Name: audit_change(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.audit_change() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  entity text := tg_argv[0];
  hidden text[] := array['updated_at', 'created_at'] || coalesce(tg_argv[1:], '{}');
  old_row jsonb := case when tg_op <> 'INSERT' then to_jsonb(old) - hidden end;
  new_row jsonb := case when tg_op <> 'DELETE' then to_jsonb(new) - hidden end;
  source jsonb := coalesce(new_row, old_row);
  tenant uuid := coalesce(source ->> 'tenant_id', source ->> 'id')::uuid;
  changed_before jsonb;
  changed_after jsonb;
  verb text := case tg_op when 'INSERT' then 'created' when 'UPDATE' then 'updated' else 'deleted' end;
begin
  -- Organization being deleted (cascade): there is nowhere to write.
  if not exists (select 1 from soren.tenants t where t.id = tenant) then
    return null;
  end if;
  if tg_op = 'UPDATE' then
    select jsonb_object_agg(key, old_row -> key), jsonb_object_agg(key, new_row -> key)
    into changed_before, changed_after
    from jsonb_object_keys(new_row) key
    where old_row -> key is distinct from new_row -> key;
    if changed_after is null then
      return null;
    end if;
    if entity = 'membership' and changed_after ? 'role' then
      verb := 'role_changed';
    elsif entity = 'connector' and changed_after ->> 'status' = 'paused' then
      verb := 'paused';
    elsif entity = 'connector' and changed_before ->> 'status' = 'paused' then
      verb := 'resumed';
    end if;
  else
    changed_before := old_row;
    changed_after := new_row;
  end if;
  perform soren.write_audit(tenant, entity || '.' || verb, entity, source ->> 'id',
    changed_before, changed_after);
  return null;
end;
$$;


--
-- Name: available_organizations(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.available_organizations() RETURNS TABLE(id uuid, name text, slug text, coder_role text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select o.id, o.name, o.slug, m.role
  from public.organization_members m
  join public.organizations o on o.id = m.org_id
  where m.user_id = auth.uid()
    and not exists (select 1 from soren.tenants t where t.id = o.id)
  order by o.name
$$;


--
-- Name: can_export(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.can_export(kind text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce((
    select m.role = any(case kind when 'raw_log' then t.raw_log_download_roles
                                  when 'report' then t.report_download_roles end)
    from soren.tenants t
    join soren.memberships m on m.tenant_id = t.id and m.user_id = auth.uid()
    where t.id = soren.current_tenant_id()
  ), false)
$$;


--
-- Name: cancel_tenant_deletion(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.cancel_tenant_deletion() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  if soren.require_manager() <> 'owner' then
    raise insufficient_privilege using message = 'exige o Owner com MFA';
  end if;
  update soren.tenants t
  set deletion_requested_at = null, deletion_requested_by = null, deletion_scheduled_for = null
  where t.id = tenant and t.deletion_requested_at is not null;
  if found then
    perform soren.write_audit(tenant, 'org.deletion_canceled', 'org', tenant::text, null, null);
  end if;
end;
$$;


--
-- Name: check_incident_transition(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.check_incident_transition() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if new.status = old.status then
    return new;
  end if;
  if not (
    (old.status = 'open' and new.status in ('investigating', 'resolved', 'dismissed'))
    or (old.status = 'investigating' and new.status in ('open', 'resolved', 'dismissed'))
    or (old.status in ('resolved', 'dismissed') and new.status = 'open')
  ) then
    raise exception 'transição de % para % não é permitida', old.status, new.status
      using errcode = 'DR010';
  end if;
  if new.status = 'resolved' then
    new.resolved_at := coalesce(new.resolved_at, now());
  elsif old.status = 'resolved' then
    new.resolved_at := null;
  end if;
  return new;
end;
$$;


--
-- Name: claim_local_llm(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.claim_local_llm(secret_hash text) RETURNS TABLE(id uuid, request jsonb, timeout_seconds integer)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  found_agent record;
begin
  select * into found_agent from soren.resolve_agent(claim_local_llm.secret_hash);
  if found_agent.agent_id is null then
    raise exception 'agente inválido ou revogado' using errcode = 'DR071';
  end if;
  return query
  with claimed as (
    update soren.local_llm_requests r set status = 'claimed', claimed_at = now()
    where r.id = (
      select q.id from soren.local_llm_requests q
      where q.tenant_id = found_agent.tenant_id and q.agent_id = found_agent.agent_id
        and q.status = 'queued'
      order by q.created_at limit 1 for update skip locked
    )
    returning r.id, r.request, r.tenant_id
  )
  select c.id, c.request, coalesce(s.timeout_seconds, 120)
  from claimed c left join soren.local_ai_settings s on s.tenant_id = c.tenant_id;
end;
$$;


--
-- Name: claim_push_endpoint(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.claim_push_endpoint(endpoint text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  delete from soren.push_subscriptions s
  where s.endpoint = claim_push_endpoint.endpoint
    and not (s.user_id = (select auth.uid()) and s.tenant_id = (select soren.current_tenant_id()))
$$;


--
-- Name: clear_membership_removal(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.clear_membership_removal() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  delete from soren.membership_removals r
  where r.tenant_id = new.tenant_id and r.user_id = new.user_id;
  return new;
end;
$$;


--
-- Name: comment_author_name(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.comment_author_name(target uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(u.raw_user_meta_data ->> 'full_name', split_part(u.email::text, '@', 1), 'Soren')
  from soren.incident_comments c left join auth.users u on u.id = c.author_id
  where c.id = target
$$;


--
-- Name: configure_jira(text, text, text, jsonb, jsonb, boolean, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.configure_jira(cloud_id text, project_key text, issue_type text, priority_map jsonb, custom_fields jsonb, sync_status boolean, hook_token text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  site jsonb;
  connection uuid;
begin
  perform soren.require_manager();
  select c.id, (select s from jsonb_array_elements(c.sites) s where s ->> 'id' = configure_jira.cloud_id)
  into connection, site
  from soren.itsm_connections c where c.tenant_id = tenant and c.provider = 'jira' for update;
  if connection is null then
    raise no_data_found using message = 'Jira não conectado';
  end if;
  if site is null then
    raise exception 'site fora da autorização' using errcode = 'DR082';
  end if;
  perform vault.update_secret(c.secret_id,
    (coalesce(s.decrypted_secret, '{}')::jsonb || jsonb_build_object('hook_token', configure_jira.hook_token))::text)
  from soren.itsm_connections c left join vault.decrypted_secrets s on s.id = c.secret_id
  where c.id = connection;
  update soren.itsm_connections c set cloud_id = configure_jira.cloud_id, site_url = site ->> 'url',
    project_key = configure_jira.project_key, issue_type = configure_jira.issue_type,
    priority_map = configure_jira.priority_map, custom_fields = configure_jira.custom_fields,
    sync_status = configure_jira.sync_status,
    hook_token_hash = encode(sha256(convert_to(configure_jira.hook_token, 'UTF8')), 'hex'),
    status = 'active', last_error = null
  where c.id = connection;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'itsm.sync', jsonb_build_object('connection_id', connection, 'register', true));
  perform soren.record_audit(tenant, 'itsm.configure', connection::text);
end;
$$;


--
-- Name: configure_servicenow(text, text, text, jsonb, jsonb, text, boolean, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.configure_servicenow(instance_url text, client_id text, client_secret text, impact_map jsonb, assignment_groups jsonb, default_group text, sync_status boolean, hook_token text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  found soren.itsm_connections;
  secret jsonb;
begin
  perform soren.require_manager();
  if exists (select 1 from jsonb_each(configure_servicenow.assignment_groups) g
      where g.key not in ('sap', 'salesforce', 'gcp', 'other') or jsonb_typeof(g.value) <> 'string'
        or char_length(btrim(g.value #>> '{}')) not between 1 and 100) then
    raise exception 'grupos: sap, salesforce, gcp ou other, com o nome do grupo' using errcode = 'DR083';
  end if;
  select * into found from soren.itsm_connections c
  where c.tenant_id = tenant and c.provider = 'servicenow' for update;
  if configure_servicenow.client_secret is null and (found.id is null
      or found.instance_url is distinct from configure_servicenow.instance_url
      or found.client_id is distinct from configure_servicenow.client_id) then
    raise exception 'informe o client secret' using errcode = 'DR084';
  end if;
  -- The API sends the token when it sees the connection new or the instance swapped;
  -- two settings at the same time can disagree on that, and the second one retries.
  if configure_servicenow.hook_token is null and (found.id is null
      or found.instance_url is distinct from configure_servicenow.instance_url) then
    raise exception 'a configuração mudou ao mesmo tempo' using errcode = 'DR085';
  end if;
  -- New instance: the open tickets point at the old one (sys_id, number and link).
  -- They become `failed` with the reason and can be opened again on the new instance.
  if found.id is not null and found.instance_url is distinct from configure_servicenow.instance_url then
    update soren.incident_tickets t set status = 'failed',
      error = 'A instância do ServiceNow mudou: abra o chamado de novo.'
    where t.tenant_id = tenant and t.provider = 'servicenow' and t.status in ('creating', 'open');
  end if;
  if found.id is null then
    insert into soren.itsm_connections (tenant_id, provider, secret_id, created_by)
    values (tenant, 'servicenow', vault.create_secret('{}', 'soren/itsm-servicenow/' || tenant,
      'Credenciais do ServiceNow do Soren'), auth.uid())
    returning * into found;
  end if;
  if configure_servicenow.client_secret is not null then
    select coalesce(s.decrypted_secret, '{}')::jsonb into secret
    from vault.decrypted_secrets s where s.id = found.secret_id;
    perform vault.update_secret(found.secret_id, (coalesce(secret, '{}'::jsonb)
      || jsonb_build_object('client_secret', configure_servicenow.client_secret)
      - 'access_token' - 'expires_at')::text);
  end if;
  update soren.itsm_connections c set instance_url = configure_servicenow.instance_url,
    client_id = configure_servicenow.client_id,
    impact_map = coalesce(configure_servicenow.impact_map, c.impact_map),
    assignment_groups = configure_servicenow.assignment_groups,
    default_group = nullif(btrim(configure_servicenow.default_group), ''),
    sync_status = configure_servicenow.sync_status,
    hook_token_hash = coalesce(encode(sha256(convert_to(configure_servicenow.hook_token, 'UTF8')), 'hex'),
      c.hook_token_hash),
    status = 'active', last_error = null
  where c.id = found.id;
  -- The `notifier` checks the credentials by asking for a token (failed: `needs_reauth` with the reason).
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'itsm.sync',
    jsonb_build_object('connection_id', found.id, 'provider', 'servicenow', 'check', true));
  perform soren.record_audit(tenant, 'itsm.configure', found.id::text);
  return found.id;
end;
$$;


--
-- Name: configure_sso(text, boolean, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.configure_sso(metadata_url text, require_sso boolean, default_role text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.require_sso_owner();
  connection uuid;
begin
  if configure_sso.require_sso and not exists (
      select 1 from soren.sso_domains d where d.tenant_id = tenant and d.verified_at is not null) then
    raise exception 'exigir SSO pede um domínio verificado' using errcode = 'DR101';
  end if;
  insert into soren.sso_connections (tenant_id, metadata_url, require_sso, default_role, created_by)
  values (tenant, configure_sso.metadata_url, configure_sso.require_sso, configure_sso.default_role, auth.uid())
  on conflict on constraint sso_connections_tenant_id_key do update
  set metadata_url = excluded.metadata_url, require_sso = excluded.require_sso,
    default_role = excluded.default_role,
    -- New metadata goes back for the platform to record; the rest applies at once.
    status = case when soren.sso_connections.metadata_url is distinct from excluded.metadata_url
      then 'pending_platform' else soren.sso_connections.status end
  returning id into connection;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'sso.sync', jsonb_build_object('connection_id', connection));
  perform soren.record_audit(tenant, 'sso.configure', connection::text);
  return connection;
end;
$$;


--
-- Name: count_ingested_events(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.count_ingested_events() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into soren.usage_deltas (tenant_id, resource, period_start, amount)
  select n.tenant_id, 'events_ingested', soren.usage_period('events_ingested'), count(*)
  from inserted n group by n.tenant_id;
  return null;
end;
$$;


--
-- Name: create_agent(text, uuid, text, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_agent(name text, integration_id uuid, token_hash text, config jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  created uuid;
begin
  perform soren.require_manager();
  perform 1 from soren.integrations i
  where i.tenant_id = tenant and i.id = create_agent.integration_id and i.archived_at is null;
  if not found then
    raise no_data_found using message = 'Integração não encontrada';
  end if;
  insert into soren.agents (tenant_id, integration_id, name, config, registration_token_hash,
    registration_expires_at, created_by)
  values (tenant, create_agent.integration_id, btrim(create_agent.name), create_agent.config,
    token_hash, now() + interval '24 hours', auth.uid())
  returning id into created;
  perform soren.write_audit(tenant, 'agent.created', 'agent', created::text, null,
    jsonb_build_object('name', btrim(create_agent.name), 'integration_id', create_agent.integration_id));
  return created;
end;
$$;


--
-- Name: create_connector(uuid, text, text, jsonb, text, integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_connector(integration_id uuid, provider text, name text, config jsonb, secret text, sync_interval_seconds integer DEFAULT 300) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  new_id uuid := gen_random_uuid();
begin
  if not soren.is_manager() then
    raise insufficient_privilege using message = 'exige Owner ou Admin com MFA';
  end if;
  if not exists (
    select 1 from soren.integrations i
    where i.id = create_connector.integration_id and i.tenant_id = tenant and i.archived_at is null
  ) then
    raise no_data_found using message = 'Integração não encontrada';
  end if;
  insert into soren.connectors (
    id, tenant_id, integration_id, provider, name, config, sync_interval_seconds, secret_id
  )
  values (
    new_id, tenant, create_connector.integration_id, create_connector.provider,
    create_connector.name, create_connector.config, create_connector.sync_interval_seconds,
    vault.create_secret(create_connector.secret, 'soren/connector/' || new_id, 'Credencial de Conector do Soren')
  );
  perform soren.record_audit(tenant, 'connector.create', new_id::text);
  return new_id;
end;
$$;


--
-- Name: create_import(uuid, text, bigint, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_import(integration_id uuid, filename text, size_bytes bigint, sha256 text) RETURNS TABLE(id uuid, status text, format text, error text, duplicate_of uuid)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  tenant uuid := soren.current_tenant_id();
  extension text := lower(substring(create_import.filename from '\.([A-Za-z0-9]+)$'));
  detected text;
  reason text;
  previous uuid;
  new_id uuid := gen_random_uuid();
  raw_id uuid;
begin
  if tenant is null or not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'Papel não importa logs';
  end if;
  if create_import.filename ~ '[/\\]' or create_import.filename ~ '^\.' or create_import.filename ~ '[[:cntrl:]]' then
    raise invalid_parameter_value using message = 'nome de arquivo inválido';
  end if;
  if not exists (
    select 1 from soren.integrations i
    where i.id = create_import.integration_id and i.tenant_id = tenant and i.archived_at is null
  ) then
    raise no_data_found using message = 'Integração não encontrada';
  end if;

  if extension in ('json', 'ndjson', 'csv') then
    detected := extension;
  else
    reason := 'Formato não permitido';
  end if;
  if reason is null and create_import.size_bytes = 0 then
    reason := 'Arquivo vazio';
  end if;
  if reason is null and create_import.size_bytes > 52428800 then
    reason := 'Arquivo acima de 50 MB';
  end if;
  if reason is null then
    previous := soren.imported_before(tenant, create_import.integration_id, create_import.sha256);
    if previous is not null then
      reason := 'Arquivo já importado nesta Integração';
    end if;
  end if;

  if reason is null then
    insert into soren.raw_log_objects (tenant_id, storage_path, sha256, size_bytes, source, expires_at)
    values (
      tenant, soren.import_storage_path(tenant, new_id, detected), create_import.sha256,
      create_import.size_bytes, 'import', now() + interval '1 day'
    )
    returning raw_log_objects.id into raw_id;
  end if;

  insert into soren.imports (
    id, tenant_id, integration_id, raw_log_object_id, filename, size_bytes, sha256, format,
    status, error, duplicate_of
  )
  values (
    new_id, tenant, create_import.integration_id, raw_id, create_import.filename,
    create_import.size_bytes, create_import.sha256, detected,
    case when reason is null then 'pending' else 'rejected' end, reason, previous
  );

  return query
  select i.id, i.status, i.format, i.error, i.duplicate_of from soren.imports i where i.id = new_id;
end;
$_$;


--
-- Name: create_ingestion_token(text, uuid, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_ingestion_token(name text, integration_id uuid, token_hash text, prefix text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  new_id uuid;
begin
  if not soren.is_manager() then
    raise insufficient_privilege using message = 'exige Owner ou Admin com MFA';
  end if;
  if not exists (
    select 1 from soren.integrations i
    where i.id = create_ingestion_token.integration_id and i.tenant_id = tenant and i.archived_at is null
  ) then
    raise no_data_found using message = 'Integração não encontrada';
  end if;
  insert into soren.ingestion_tokens (tenant_id, name, integration_id, token_hash, prefix)
  values (tenant, create_ingestion_token.name, create_ingestion_token.integration_id,
    create_ingestion_token.token_hash, create_ingestion_token.prefix)
  returning id into new_id;
  return new_id;
end;
$$;


--
-- Name: create_knowledge_document(text, text, text, bigint); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_knowledge_document(title text, filename text, content_type text, size_bytes bigint) RETURNS TABLE(id uuid, storage_path text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  tenant uuid := soren.current_tenant_id();
  new_id uuid := gen_random_uuid();
  path text;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  if filename !~ '^[^/\\]{1,200}$' then
    raise exception 'nome de arquivo inválido' using errcode = '22023';
  end if;
  path := tenant::text || '/' || new_id::text || '/document.' || case create_knowledge_document.content_type
    when 'application/pdf' then 'pdf'
    when 'text/markdown' then 'md'
    when 'text/plain' then 'txt'
    else 'docx'
  end;
  insert into soren.knowledge_documents (id, tenant_id, title, source, storage_path, content_type, size_bytes)
  values (new_id, tenant, btrim(create_knowledge_document.title), 'upload', path,
    create_knowledge_document.content_type, create_knowledge_document.size_bytes);
  return query select new_id, path;
end;
$_$;


--
-- Name: create_notification_channel(text, text, jsonb, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_notification_channel(type text, name text, config jsonb, secret text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  new_id uuid := gen_random_uuid();
begin
  perform soren.require_manager();
  insert into soren.notification_channels (id, tenant_id, type, name, config, secret_id, created_by)
  values (
    new_id, tenant, create_notification_channel.type, btrim(create_notification_channel.name),
    create_notification_channel.config,
    case when create_notification_channel.secret is null then null
      else vault.create_secret(create_notification_channel.secret, 'soren/channel/' || new_id,
        'Webhook de canal de notificação do Soren') end,
    auth.uid()
  );
  perform soren.record_audit(tenant, 'notification_channel.create', new_id::text);
  return new_id;
end;
$$;


--
-- Name: create_organization(text, text, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_organization(name text, slug text, segment text, llm_provider text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  user_id uuid := auth.uid();
  new_tenant uuid;
begin
  if user_id is null then
    raise insufficient_privilege using message = 'sessão obrigatória';
  end if;
  begin
    new_tenant := public.create_organization(name, slug);
  exception when raise_exception then
    if sqlerrm = 'org.slugTaken' then
      raise unique_violation using message = 'identificador em uso';
    end if;
    raise;
  end;
  insert into soren.tenants (id, segment, llm_provider, dpa_accepted_at)
  values (new_tenant, segment, llm_provider, now());
  insert into soren.memberships (tenant_id, user_id, role) values (new_tenant, user_id, 'owner');
  insert into soren.user_active_tenant (user_id, tenant_id) values (user_id, new_tenant)
  on conflict on constraint user_active_tenant_pkey do update set tenant_id = excluded.tenant_id;
  return new_tenant;
end;
$$;


--
-- Name: create_report_share(uuid, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_report_share(report uuid, token_hash text, download_url text) RETURNS TABLE(id uuid, expires_at timestamp with time zone)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  ready boolean;
  share soren.report_shares;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  select r.status = 'ready' into ready from soren.reports r where r.tenant_id = tenant and r.id = report;
  if ready is null then
    raise no_data_found using message = 'Relatório não encontrado';
  end if;
  if not ready then
    raise exception 'Relatório ainda não está pronto' using errcode = 'DR060';
  end if;
  insert into soren.report_shares (tenant_id, report_id, token_hash, download_url, expires_at, created_by)
  values (tenant, report, create_report_share.token_hash, create_report_share.download_url,
    now() + interval '7 days', auth.uid())
  returning * into share;
  perform soren.write_audit(tenant, 'report.shared', 'report', report::text, null,
    jsonb_build_object('share_id', share.id, 'expires_at', share.expires_at));
  return query select share.id, share.expires_at;
end;
$$;


--
-- Name: create_webhook(text, text, text[], text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.create_webhook(name text, url text, events text[], secret text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  new_id uuid := gen_random_uuid();
begin
  perform soren.require_manager();
  insert into soren.webhooks (id, tenant_id, name, url, events, secret_id, created_by)
  values (new_id, tenant, btrim(create_webhook.name), create_webhook.url, create_webhook.events,
    vault.create_secret(create_webhook.secret, 'soren/webhook/' || new_id, 'Segredo de webhook do Soren'),
    auth.uid());
  perform soren.record_audit(tenant, 'webhook.create', new_id::text);
  return new_id;
end;
$$;


--
-- Name: current_aal(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.current_aal() RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select nullif(auth.jwt() ->> 'aal', '')
$$;


--
-- Name: current_tenant_id(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.current_tenant_id() RETURNS uuid
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select case
    when claim.tenant is null then null
    when auth.uid() is null then claim.tenant
    when soren.tenant_access(claim.tenant) is null then claim.tenant
  end
  from (select nullif(auth.jwt() ->> 'tenant_id', '')::uuid as tenant) claim
$$;


--
-- Name: current_tenant_role(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.current_tenant_role() RETURNS text
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select nullif(auth.jwt() ->> 'tenant_role', '')
$$;


--
-- Name: current_usage(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.current_usage(tenant uuid, resource text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case resource
    when 'connectors_active' then
      (select count(*) from soren.connectors c where c.tenant_id = tenant and c.status <> 'disabled')
    -- Como a imposição: os convites pendentes contam como membros.
    when 'members' then
      (select count(*) from soren.memberships m where m.tenant_id = tenant)
      + (select count(*) from soren.invitations i
         where i.tenant_id = tenant and i.accepted_at is null and i.expires_at > now())
    else coalesce((
      select u.quantity from soren.usage_records u
      where u.tenant_id = tenant and u.resource = current_usage.resource
        and u.period_start = soren.usage_period(current_usage.resource)
    ), 0) + coalesce((
      select sum(d.amount) from soren.usage_deltas d
      where d.tenant_id = tenant and d.resource = current_usage.resource
        and d.period_start = soren.usage_period(current_usage.resource)
    ), 0)
  end
$$;


--
-- Name: custom_access_token_hook(jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.custom_access_token_hook(event jsonb) RETURNS jsonb
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    SET lock_timeout TO '500ms'
    AS $$
declare
  claims jsonb := coalesce(event -> 'claims', '{}') - 'tenant_id' - 'tenant_role';
  active_tenant uuid;
  active_role text;
  user_email text;
begin
  select m.tenant_id, m.role into active_tenant, active_role
  from soren.user_active_tenant a
  join soren.memberships m on m.tenant_id = a.tenant_id and m.user_id = a.user_id
  join soren.tenants t on t.id = m.tenant_id
  where a.user_id = (event ->> 'user_id')::uuid and t.status = 'active';

  -- The Owner is left out: if the IdP goes down, the Owner signs in with a password (plus MFA) and turns the rule off.
  if active_tenant is not null and active_role <> 'owner' and exists (
      -- Only with the provider active: pending or errored, SSO does not work, and blocking
      -- the password would leave the whole Organization unable to sign in.
      select 1 from soren.sso_connections c
      where c.tenant_id = active_tenant and c.require_sso and c.status = 'active') then
    select lower(u.email) into user_email from auth.users u where u.id = (event ->> 'user_id')::uuid;
    if exists (
        select 1 from soren.sso_domains d
        where d.tenant_id = active_tenant and d.verified_at is not null
          and d.domain = split_part(user_email, '@', 2))
      and not exists (
        select 1 from jsonb_array_elements(coalesce(claims -> 'amr', '[]')) a
        where a ->> 'method' like 'sso%') then
      active_tenant := null;
    end if;
  end if;

  if active_tenant is not null then
    claims := claims || jsonb_build_object('tenant_id', active_tenant, 'tenant_role', active_role);
  end if;
  return jsonb_set(event, '{claims}', claims);
exception when query_canceled or others then
  raise warning 'soren.custom_access_token_hook: %', sqlstate;
  return event #- '{claims,tenant_id}' #- '{claims,tenant_role}';
end;
$$;


--
-- Name: delete_knowledge_document(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.delete_knowledge_document(target uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  path text;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  delete from soren.knowledge_documents d where d.tenant_id = tenant and d.id = target
  returning d.storage_path into path;
  if not found then
    raise no_data_found using message = 'Documento não encontrado';
  end if;
  perform soren.record_audit(tenant, 'knowledge.deleted', target::text);
  return path;
end;
$$;


--
-- Name: delete_notification_channel(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.delete_notification_channel(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  current_secret uuid;
begin
  perform soren.require_manager();
  delete from soren.notification_channels c where c.id = target and c.tenant_id = tenant
  returning c.secret_id into current_secret;
  if not found then
    raise no_data_found using message = 'Canal não encontrado';
  end if;
  if current_secret is not null then
    delete from vault.secrets s where s.id = current_secret;
  end if;
  perform soren.record_audit(tenant, 'notification_channel.delete', target::text);
end;
$$;


--
-- Name: delete_webhook(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.delete_webhook(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  -- The secret leaves the Vault through the `webhooks_drop_secret` trigger, as in the delete cascade.
  delete from soren.webhooks w where w.id = target and w.tenant_id = tenant;
  if not found then
    raise no_data_found using message = 'Webhook não encontrado';
  end if;
  perform soren.record_audit(tenant, 'webhook.delete', target::text);
end;
$$;


--
-- Name: diagnosis_is_final(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.diagnosis_is_final(status text) RETURNS boolean
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select status in ('published', 'inconclusive', 'failed_llm', 'failed')
$$;


--
-- Name: diagnosis_snapshot(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.diagnosis_snapshot(target uuid) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'id', d.id, 'incident_id', d.incident_id, 'version', d.version, 'status', d.status,
    'classification', d.classification, 'confidence_heuristic', d.confidence,
    'requires_human_review', d.requires_human_review)
  from soren.diagnoses d where d.id = target
$$;


--
-- Name: disable_sso(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.disable_sso() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.require_sso_owner();
  provider uuid;
begin
  delete from soren.sso_connections c where c.tenant_id = tenant returning c.provider_id into provider;
  if provider is not null then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (tenant, 'sso.sync', jsonb_build_object('remove_provider', provider));
  end if;
  perform soren.record_audit(tenant, 'sso.disable', tenant::text);
end;
$$;


--
-- Name: disconnect_jira(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.disconnect_jira() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  -- The tokens leave the Vault through the `itsm_connections_drop_secret` trigger.
  delete from soren.itsm_connections c where c.tenant_id = tenant and c.provider = 'jira';
  perform soren.record_audit(tenant, 'itsm.disconnect', tenant::text);
end;
$$;


--
-- Name: disconnect_servicenow(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.disconnect_servicenow() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  -- The credentials leave the Vault through the `itsm_connections_drop_secret` trigger.
  delete from soren.itsm_connections c where c.tenant_id = tenant and c.provider = 'servicenow';
  perform soren.record_audit(tenant, 'itsm.disconnect', tenant::text);
end;
$$;


--
-- Name: drop_expired_partitions(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.drop_expired_partitions() RETURNS text[]
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  dropped text[] := '{}'::text[];
  part record;
  horizon timestamptz;
begin
  for part in
    select c.relname, p.relname as parent,
      (regexp_match(pg_get_expr(c.relpartbound, c.oid), 'TO \(''([^'']+)''\)'))[1]::timestamptz as upper_bound
    from pg_inherits i
    join pg_class c on c.oid = i.inhrelid
    join pg_class p on p.oid = i.inhparent
    where p.relnamespace = 'soren'::regnamespace and p.relname in ('events', 'audit_logs')
      and pg_get_expr(c.relpartbound, c.oid) <> 'DEFAULT'
  loop
    select now() - make_interval(days => greatest(
      (select b.default_days from soren.retention_bounds(case part.parent when 'events' then 'events' else 'audit' end) b),
      coalesce((select max(r.days) from soren.retention_policies r
                where r.data_class = case part.parent when 'events' then 'events' else 'audit' end), 0)
    )) into horizon;
    if part.upper_bound < horizon then
      -- Diagnosis Evidence points at Events (FK with set null): the rows leave first,
      -- applying the FK; then the empty partition goes whole.
      if part.parent = 'events' then
        execute format('delete from soren.%I', part.relname);
      end if;
      execute format('alter table soren.%I detach partition soren.%I', part.parent, part.relname);
      execute format('drop table soren.%I', part.relname);
      dropped := dropped || part.relname::text;
    end if;
  end loop;
  return dropped;
end;
$$;


--
-- Name: drop_itsm_secret(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.drop_itsm_secret() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  delete from vault.secrets s where s.id = old.secret_id;
  return old;
end;
$$;


--
-- Name: drop_webhook_secret(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.drop_webhook_secret() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  delete from vault.secrets s where s.id = old.secret_id;
  return old;
end;
$$;


--
-- Name: due_tenant_deletions(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.due_tenant_deletions() RETURNS TABLE(tenant_id uuid)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select t.id from soren.tenants t where t.deletion_scheduled_for <= now()
$$;


--
-- Name: effective_retention(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.effective_retention(tenant uuid, data_class text) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select coalesce(
    (select p.days from soren.retention_policies p
     where p.tenant_id = tenant and p.data_class = effective_retention.data_class),
    (select b.default_days from soren.retention_bounds(effective_retention.data_class) b)
  )
$$;


--
-- Name: enable_organization(uuid, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.enable_organization(org uuid, segment text, llm_provider text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  caller uuid := auth.uid();
  caller_role text;
  member record;
begin
  select m.role into caller_role from public.organization_members m
  where m.org_id = org and m.user_id = caller;
  -- Someone outside the Organization gets the same as if it did not exist (404 from the API).
  if caller is null or caller_role is null then
    raise no_data_found using message = 'Organização não encontrada';
  end if;
  if caller_role <> 'owner' then
    raise insufficient_privilege using message = 'só o owner da Organização ativa o Soren';
  end if;
  if exists (select 1 from soren.tenants t where t.id = org) then
    raise unique_violation using message = 'o Soren já está ativo nesta Organização';
  end if;

  insert into soren.tenants (id, segment, llm_provider, dpa_accepted_at)
  values (org, segment, llm_provider, now());
  for member in
    select m.user_id, m.role from public.organization_members m
    where m.org_id = org
    order by m.user_id = caller desc,
      case m.role when 'owner' then 0 when 'maintainer' then 1 else 2 end, m.user_id
  loop
    perform soren.join_if_room(org, member.user_id, member.role);
  end loop;
  insert into soren.user_active_tenant (user_id, tenant_id) values (caller, org)
  on conflict on constraint user_active_tenant_pkey do update set tenant_id = excluded.tenant_id;
  return org;
end;
$$;


--
-- Name: enforce_batch_quota(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.enforce_batch_quota() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if soren.ingestion_over_quota(new.tenant_id, new.event_count) then
    raise exception 'Cota de Eventos do mês esgotada' using errcode = 'DR050';
  end if;
  return new;
end;
$$;


--
-- Name: enforce_import_quota(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.enforce_import_quota() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if soren.ingestion_over_quota(new.tenant_id, 0) then
    raise exception 'Cota de Eventos do mês esgotada' using errcode = 'DR050';
  end if;
  return new;
end;
$$;


--
-- Name: enforce_seat_quota(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.enforce_seat_quota() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  resource text := case when tg_table_name = 'connectors' then 'connectors_active' else 'members' end;
  quota bigint := soren.plan_limit(new.tenant_id, resource);
  used bigint;
begin
  if tg_table_name = 'memberships' then
    -- On accept the invite is still pending: count only the memberships, so it does not take
    -- the seat twice.
    used := (select count(*) from soren.memberships m where m.tenant_id = new.tenant_id);
  else
    -- Conectores ativos; ou membros com os convites pendentes (como a Tela 17 mostra).
    used := soren.current_usage(new.tenant_id, resource);
  end if;
  if quota is not null and used >= quota then
    raise exception 'Limite do plano atingido: %', resource using errcode = 'DR051';
  end if;
  return new;
end;
$$;


--
-- Name: ensure_audit_partition(date); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.ensure_audit_partition(day date) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  first_day date := date_trunc('month', day)::date;
  partition_name text := 'audit_logs_' || to_char(first_day, 'YYYY_MM');
begin
  if to_regclass(format('soren.%I', partition_name)) is not null then
    return partition_name;
  end if;
  begin
    execute format(
      'create table soren.%I partition of soren.audit_logs for values from (%L) to (%L)',
      partition_name, first_day::text || ' 00:00:00+00',
      (first_day + interval '1 month')::date::text || ' 00:00:00+00'
    );
  exception
    when duplicate_table then
      return partition_name;
    -- The month already has rows in the default partition (the job ran late): they stay
    -- there, and the creation is tried again next month, without stalling the rest of the job.
    when check_violation then
      raise warning 'audit_logs: % já tem registros na partição padrão', partition_name;
      return null;
  end;
  perform soren.lock_audit_partition(partition_name);
  return partition_name;
end;
$$;


--
-- Name: ensure_event_partition(date); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.ensure_event_partition(day date) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  first_day date := date_trunc('month', day)::date;
  partition_name text := format('events_%s', to_char(first_day, 'YYYY_MM'));
begin
  -- Partition that already exists: nothing to do, no lock at all. Only the creation
  -- locks the parent table, and the worker calls it in a short transaction, apart from the batch insert.
  if to_regclass(format('soren.%I', partition_name)) is not null then
    return partition_name;
  end if;
  begin
    execute format(
      'create table soren.%I partition of soren.events for values from (%L) to (%L)',
      partition_name, first_day::text || ' 00:00:00+00', (first_day + interval '1 month')::date::text || ' 00:00:00+00'
    );
  exception when duplicate_table then
    return partition_name;
  end;
  execute format('alter table soren.%I enable row level security', partition_name);
  execute format('revoke all on soren.%I from anon, authenticated', partition_name);
  return partition_name;
end;
$$;


--
-- Name: erase_subject_events(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.erase_subject_events(reference text) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  tenant uuid := soren.current_tenant_id();
  removed bigint;
begin
  perform soren.require_manager();
  if reference !~ '^hmac:[0-9a-f]{16,64}$' then
    raise exception 'Referência inválida' using errcode = '22023';
  end if;
  delete from soren.events e where e.tenant_id = tenant and e.business_reference = reference;
  get diagnostics removed = row_count;
  -- The Reference is also in the correlation keys of Executions and merges.
  update soren.executions x
  set correlation_keys = jsonb_set(x.correlation_keys, '{business_reference}',
    (x.correlation_keys -> 'business_reference') - reference)
  where x.tenant_id = tenant and x.correlation_keys -> 'business_reference' ? reference;
  update soren.execution_merges m
  set merged_keys = jsonb_set(m.merged_keys, '{business_reference}',
    (m.merged_keys -> 'business_reference') - reference)
  where m.tenant_id = tenant and m.merged_keys -> 'business_reference' ? reference;
  -- The row stores the amount, not the Reference (which already identifies the subject).
  perform soren.write_audit(tenant, 'subject.erased', 'subject', null, null,
    jsonb_build_object('events', removed));
  return removed;
end;
$_$;


--
-- Name: expired_raw_logs(integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.expired_raw_logs(batch integer) RETURNS TABLE(id uuid, tenant_id uuid, storage_path text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select r.id, r.tenant_id, r.storage_path
  from soren.raw_log_objects r
  where r.expires_at < now()
  order by r.expires_at
  limit batch
$$;


--
-- Name: fill_audit_request(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.fill_audit_request() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  meta jsonb;
begin
  if new.ip is not null or new.user_agent is not null or new.request_id is not null then
    return new;
  end if;
  begin
    meta := nullif(current_setting('soren.request', true), '')::jsonb;
    new.ip := (meta ->> 'ip')::inet;
  exception when others then
    new.ip := null;
  end;
  new.user_agent := left(meta ->> 'user_agent', 500);
  new.request_id := left(meta ->> 'request_id', 200);
  return new;
end;
$$;


--
-- Name: fill_outbox_traceparent(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.fill_outbox_traceparent() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $_$
declare
  current text := nullif(current_setting('soren.traceparent', true), '');
begin
  if new.traceparent is null
    and current ~ '^[0-9a-f]{2}-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}$' then
    new.traceparent := current;
  end if;
  return new;
end;
$_$;


--
-- Name: find_subject_events(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.find_subject_events(reference text) RETURNS TABLE(events bigint, first_seen timestamp with time zone, last_seen timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.require_manager();
  return query
    select count(*) + (
        select count(*) from soren.executions x
        where x.tenant_id = soren.current_tenant_id()
          and x.correlation_keys -> 'business_reference' ? reference
      ),
      min(e.timestamp), max(e.timestamp)
    from soren.events e
    where e.tenant_id = soren.current_tenant_id() and e.business_reference = reference;
end;
$$;


--
-- Name: finish_import(uuid, bigint, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.finish_import(target uuid, stored_size bigint, reason text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  pending_import soren.imports;
  previous uuid;
begin
  if tenant is null or not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'Papel não importa logs';
  end if;
  select * into pending_import from soren.imports i where i.id = target and i.tenant_id = tenant for update;
  if not found then
    raise no_data_found using message = 'Importação não encontrada';
  end if;
  if pending_import.status <> 'pending' then
    raise exception 'Importação não está pendente' using errcode = 'DR005';
  end if;
  if reason is null then
    -- Again here: another Import of the same file may have arrived while this one was uploading.
    previous := soren.imported_before(tenant, pending_import.integration_id, pending_import.sha256);
    if previous is not null then
      reason := 'Arquivo já importado nesta Integração';
    end if;
  end if;

  update soren.raw_log_objects
  set size_bytes = least(stored_size, 52428800),
      expires_at = case when reason is null then now() + interval '30 days' else now() end
  where id = pending_import.raw_log_object_id;

  update soren.imports
  set status = case when reason is null then 'uploaded' else 'rejected' end,
      error = left(reason, 500),
      duplicate_of = previous,
      size_bytes = stored_size
  where id = pending_import.id;

  if reason is null then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (
      tenant, 'ingestion.raw',
      jsonb_build_object(
        'import_id', pending_import.id,
        'raw_log_object_id', pending_import.raw_log_object_id,
        'storage_path', soren.import_storage_path(tenant, pending_import.id, pending_import.format)
      )
    );
  end if;
end;
$$;


--
-- Name: finish_itsm_oauth(text, text, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.finish_itsm_oauth(state_hash text, tokens text, sites jsonb) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  current_secret uuid;
  connection uuid;
begin
  perform soren.require_manager();
  update soren.itsm_oauth_states s set used_at = now()
  where s.state_hash = finish_itsm_oauth.state_hash and s.tenant_id = tenant
    and s.user_id = auth.uid() and s.used_at is null and s.expires_at > now();
  if not found then
    raise exception 'autorização inválida ou vencida' using errcode = 'DR081';
  end if;
  select c.id, c.secret_id into connection, current_secret
  from soren.itsm_connections c where c.tenant_id = tenant and c.provider = 'jira' for update;
  if connection is null then
    insert into soren.itsm_connections (tenant_id, sites, secret_id, created_by, status)
    values (tenant, sites, vault.create_secret(tokens, 'soren/itsm/' || tenant, 'Tokens do Jira do Soren'),
      auth.uid(), 'pending')
    returning id into connection;
  else
    perform vault.update_secret(current_secret, tokens);
    update soren.itsm_connections c set sites = finish_itsm_oauth.sites, last_error = null,
      status = case when c.project_key is null then 'pending' else 'active' end
    where c.id = connection;
  end if;
  perform soren.record_audit(tenant, 'itsm.connect', connection::text);
  return connection;
end;
$$;


--
-- Name: finish_knowledge_upload(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.finish_knowledge_upload(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  update soren.knowledge_documents d set status = 'indexing'
  where d.tenant_id = tenant and d.id = target and d.status = 'pending';
  if not found then
    raise no_data_found using message = 'Documento pendente não encontrado';
  end if;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'knowledge.index', jsonb_build_object('document_id', target));
end;
$$;


--
-- Name: finish_local_llm(text, uuid, jsonb, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.finish_local_llm(secret_hash text, request_id uuid, response jsonb, error text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  found_agent record;
begin
  select * into found_agent from soren.resolve_agent(finish_local_llm.secret_hash);
  if found_agent.agent_id is null then
    raise exception 'agente inválido ou revogado' using errcode = 'DR071';
  end if;
  update soren.local_llm_requests r
  set status = case when finish_local_llm.error is null then 'done' else 'failed' end,
    response = finish_local_llm.response, error = left(finish_local_llm.error, 500),
    completed_at = now(), request = '{}'
  where r.id = finish_local_llm.request_id and r.agent_id = found_agent.agent_id
    and r.tenant_id = found_agent.tenant_id and r.status = 'claimed';
  return found;
end;
$$;


--
-- Name: finish_report(uuid, text, bigint, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.finish_report(report uuid, path text, size bigint, digest text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid;
begin
  update soren.reports r set status = 'ready', storage_path = path, size_bytes = size,
    content_sha256 = digest, error = null, completed_at = now()
  where r.id = report and r.status = 'running'
  returning r.tenant_id into tenant;
  if tenant is not null then
    perform soren.write_audit(tenant, 'report.generated', 'report', report::text, null,
      jsonb_build_object('sha256', digest, 'size_bytes', size));
  end if;
end;
$$;


--
-- Name: forget_raw_logs(uuid[]); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.forget_raw_logs(targets uuid[]) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  removed integer;
begin
  delete from soren.raw_log_objects r where r.id = any(targets);
  get diagnostics removed = row_count;
  return removed;
end;
$$;


--
-- Name: freeze_tenant(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.freeze_tenant(tenant uuid) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  update soren.tenants t set status = 'deleted'
  where t.id = tenant and t.deletion_scheduled_for <= now()
$$;


--
-- Name: get_channel_secret(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.get_channel_secret(target uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  value text;
begin
  select s.decrypted_secret into value
  from soren.notification_channels c join vault.decrypted_secrets s on s.id = c.secret_id
  where c.id = target;
  if value is null then
    raise no_data_found using message = 'Canal sem segredo';
  end if;
  return value;
end;
$$;


--
-- Name: get_connector_secret(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.get_connector_secret(target uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid;
  value text;
begin
  select c.tenant_id, s.decrypted_secret into tenant, value
  from soren.connectors c join vault.decrypted_secrets s on s.id = c.secret_id
  where c.id = target;
  if tenant is null then
    raise no_data_found using message = 'Conector sem credencial';
  end if;
  perform soren.write_audit(tenant, 'vault.secret_read', 'connector', target::text, null, null);
  return value;
end;
$$;


--
-- Name: get_itsm_tokens(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.get_itsm_tokens(target uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select s.decrypted_secret from soren.itsm_connections c
  join vault.decrypted_secrets s on s.id = c.secret_id where c.id = target
$$;


--
-- Name: get_webhook_secret(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.get_webhook_secret(target uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  value text;
begin
  select s.decrypted_secret into value
  from soren.webhooks w join vault.decrypted_secrets s on s.id = w.secret_id
  where w.id = target;
  if value is null then
    raise no_data_found using message = 'Webhook sem segredo';
  end if;
  return value;
end;
$$;


--
-- Name: guard_audit_log(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.guard_audit_log() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'DELETE' and (
    current_setting('soren.retention', true) = 'on'
    or not exists (select 1 from soren.tenants t where t.id = old.tenant_id)
  ) then
    return old;
  end if;
  raise exception 'audit_logs é append-only' using errcode = 'DR030';
end;
$$;


--
-- Name: guard_diagnosis(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.guard_diagnosis() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  mutable text[] := array['requested_by', 'requires_human_review', 'updated_at'];
begin
  if soren.diagnosis_is_final(old.status) then
    if (to_jsonb(new) - mutable) = (to_jsonb(old) - mutable)
        and (new.requested_by is null or new.requested_by = old.requested_by)
        and (new.requires_human_review = old.requires_human_review or not new.requires_human_review) then
      return new;
    end if;
    raise exception 'Diagnóstico % já publicado: crie uma nova versão', old.id
      using errcode = 'DR020';
  end if;
  return new;
end;
$$;


--
-- Name: guard_diagnosis_child(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.guard_diagnosis_child() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  parent_status text;
  refs text[] := array['event_id', 'event_timestamp', 'raw_log_object_id', 'chunk_id',
    'global_chunk_id', 'rule_match_id', 'enrichment_id', 'updated_at'];
begin
  select d.status into parent_status from soren.diagnoses d
  where d.tenant_id = new.tenant_id and d.id = new.diagnosis_id;
  if tg_op = 'INSERT' then
    if parent_status is distinct from 'running' then
      raise exception 'Diagnóstico % não está em andamento', new.diagnosis_id using errcode = 'DR020';
    end if;
    -- Field by field only on Evidence: the other children lack the reference columns.
    if tg_table_name = 'diagnosis_evidence' then
      if num_nonnulls(new.event_id, new.raw_log_object_id, new.chunk_id, new.global_chunk_id,
          new.rule_match_id, new.enrichment_id) <> 1 then
        raise exception 'Evidência sem referência' using errcode = '23514';
      end if;
    end if;
    return new;
  end if;
  if soren.diagnosis_is_final(parent_status) then
    if tg_table_name = 'diagnosis_evidence' then
      if (to_jsonb(new) - refs) = (to_jsonb(old) - refs)
          and (new.event_id is null or new.event_id = old.event_id)
          and (new.raw_log_object_id is null or new.raw_log_object_id = old.raw_log_object_id)
          and (new.chunk_id is null or new.chunk_id = old.chunk_id)
          and (new.global_chunk_id is null or new.global_chunk_id = old.global_chunk_id)
          and (new.rule_match_id is null or new.rule_match_id = old.rule_match_id)
          and (new.enrichment_id is null or new.enrichment_id = old.enrichment_id) then
        return new;
      end if;
    end if;
    raise exception 'Diagnóstico % já publicado: crie uma nova versão', new.diagnosis_id
      using errcode = 'DR020';
  end if;
  return new;
end;
$$;


--
-- Name: has_alert_rules(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.has_alert_rules(tenant uuid, kind text) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (select 1 from soren.alert_rules r
    where r.tenant_id = has_alert_rules.tenant and r.enabled and r.conditions ->> 'type' = kind)
$$;


--
-- Name: has_member_role(text[]); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.has_member_role(VARIADIC roles text[]) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from soren.memberships m
    where m.tenant_id = soren.current_tenant_id()
      and m.user_id = auth.uid()
      and m.role = any (roles)
  )
$$;


--
-- Name: has_role(text[]); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.has_role(VARIADIC roles text[]) RETURNS boolean
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select coalesce(soren.current_tenant_role() = any (roles), false)
$$;


--
-- Name: import_auth_events(timestamp with time zone); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.import_auth_events(since timestamp with time zone) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  imported integer;
begin
  insert into soren.audit_logs (tenant_id, occurred_at, actor_type, actor_id, action, resource_type,
    resource_id, ip, request_id)
  select m.tenant_id, e.created_at, 'user', (e.payload ->> 'actor_id')::uuid,
    case e.payload ->> 'action'
      when 'login' then 'auth.login'
      when 'logout' then 'auth.logout'
      when 'user_recovery_requested' then 'auth.recovery_requested'
      when 'user_updated_password' then 'auth.password_changed'
      when 'factor_in_progress' then 'auth.mfa_enrolling'
      when 'factor_verified' then 'auth.mfa_enrolled'
      when 'factor_unenrolled' then 'auth.mfa_removed'
      when 'mfa_code_login' then 'auth.mfa_verified'
    end,
    'auth', e.payload ->> 'actor_id',
    case when e.ip_address ~ '^[0-9a-fA-F.:]+$' then e.ip_address::inet end,
    e.id::text
  from auth.audit_log_entries e
  join soren.memberships m on m.user_id = (e.payload ->> 'actor_id')::uuid
  where e.created_at > since
    and e.payload ->> 'action' in ('login', 'logout', 'user_recovery_requested',
      'user_updated_password', 'factor_in_progress', 'factor_verified', 'factor_unenrolled',
      'mfa_code_login')
    and (e.payload ->> 'actor_id') ~ '^[0-9a-f-]{36}$'
  on conflict (tenant_id, request_id, occurred_at) where action like 'auth.%' do nothing;
  get diagnostics imported = row_count;
  return imported;
end;
$_$;


--
-- Name: import_storage_path(uuid, uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.import_storage_path(tenant uuid, import_id uuid, format text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select tenant || '/imports/' || import_id || '/upload.' || format
$$;


--
-- Name: imported_before(uuid, uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.imported_before(tenant uuid, integration uuid, sha text) RETURNS uuid
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  previous uuid;
begin
  perform pg_advisory_xact_lock(hashtextextended(tenant::text || integration::text || sha, 0));
  select i.id into previous from soren.imports i
  where i.tenant_id = tenant and i.integration_id = integration and i.sha256 = sha
    and i.status in ('uploaded', 'processing', 'done')
  order by i.created_at
  limit 1;
  return previous;
end;
$$;


--
-- Name: incidents; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.incidents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    title text NOT NULL,
    category text NOT NULL,
    severity text NOT NULL,
    status text DEFAULT 'open'::text NOT NULL,
    rule_code text NOT NULL,
    rule_version text NOT NULL,
    first_seen_at timestamp with time zone NOT NULL,
    last_seen_at timestamp with time zone NOT NULL,
    execution_count integer DEFAULT 0 NOT NULL,
    assignee_id uuid,
    resolved_at timestamp with time zone,
    resolution_note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    number integer NOT NULL,
    CONSTRAINT incidents_check CHECK ((last_seen_at >= first_seen_at)),
    CONSTRAINT incidents_execution_count_check CHECK ((execution_count >= 0)),
    CONSTRAINT incidents_resolution_note CHECK (((status <> 'resolved'::text) OR ((resolved_at IS NOT NULL) AND (COALESCE(char_length(btrim(resolution_note)), 0) > 0)))),
    CONSTRAINT incidents_resolution_note_check CHECK ((char_length(resolution_note) <= 4000)),
    CONSTRAINT incidents_severity_check CHECK ((severity = ANY (ARRAY['low'::text, 'medium'::text, 'high'::text, 'critical'::text]))),
    CONSTRAINT incidents_status_check CHECK ((status = ANY (ARRAY['open'::text, 'investigating'::text, 'resolved'::text, 'dismissed'::text]))),
    CONSTRAINT incidents_title_check CHECK (((char_length(title) >= 1) AND (char_length(title) <= 200)))
);


--
-- Name: TABLE incidents; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.incidents IS 'Incidente: falha ou anomalia agrupada por Integração, categoria e janela de 30 min.';


--
-- Name: incident_snapshot(soren.incidents); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.incident_snapshot(incident soren.incidents) RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'id', incident.id, 'number', incident.number, 'title', incident.title,
    'severity', incident.severity, 'status', incident.status, 'category', incident.category,
    'environment', g.environment, 'integration', jsonb_build_object('id', g.id, 'name', g.name))
  from soren.integrations g where g.tenant_id = incident.tenant_id and g.id = incident.integration_id
$$;


--
-- Name: increment_usage(uuid, text, bigint); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.increment_usage(tenant uuid, resource text, amount bigint) RETURNS bigint
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  total bigint;
begin
  if amount <= 0 then
    return soren.current_usage(tenant, resource);
  end if;
  insert into soren.usage_records as u (tenant_id, resource, period_start, quantity)
  values (tenant, increment_usage.resource, soren.usage_period(increment_usage.resource), amount)
  on conflict on constraint usage_records_tenant_id_resource_period_start_key
  do update set quantity = u.quantity + excluded.quantity
  returning u.quantity into total;
  perform soren.usage_thresholds(tenant, resource, total - amount, total);
  return total;
end;
$$;


--
-- Name: ingestion_over_quota(uuid, bigint); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.ingestion_over_quota(tenant uuid, pending bigint) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select soren.plan_limit(tenant, 'events_ingested') is not null
    and soren.current_usage(tenant, 'events_ingested') + pending
      > soren.plan_limit(tenant, 'events_ingested')
        * (select t.quota_tolerance from soren.tenants t where t.id = tenant)
$$;


--
-- Name: integration_deletable(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.integration_deletable(target uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select soren.current_tenant_id() is not null
    and not soren.integration_in_use(soren.current_tenant_id(), target)
$$;


--
-- Name: integration_in_use(uuid, uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.integration_in_use(tenant uuid, target uuid) RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (select 1 from soren.executions x where x.tenant_id = tenant and x.integration_id = target)
    or exists (select 1 from soren.events e where e.tenant_id = tenant and e.integration_id = target)
    or exists (select 1 from soren.incidents n where n.tenant_id = tenant and n.integration_id = target)
    or exists (select 1 from soren.execution_stats_hourly s where s.tenant_id = tenant and s.integration_id = target)
    or exists (select 1 from soren.connectors c where c.tenant_id = tenant and c.integration_id = target)
    or exists (select 1 from soren.agents a where a.tenant_id = tenant and a.integration_id = target)
    or exists (select 1 from soren.ingestion_tokens k where k.tenant_id = tenant and k.integration_id = target)
    or exists (select 1 from soren.ingestion_batches b where b.tenant_id = tenant and b.integration_id = target)
    or exists (select 1 from soren.imports m where m.tenant_id = tenant and m.integration_id = target)
    or exists (
      select 1 from soren.alert_rules r
      where r.tenant_id = tenant and r.conditions -> 'integrations' ? target::text
    )
$$;


--
-- Name: integrations_keep_history(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.integrations_keep_history() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if pg_trigger_depth() = 1 and soren.integration_in_use(old.tenant_id, old.id) then
    raise exception 'a Integração tem histórico ou configuração ligada; arquive-a'
      using errcode = '23503';
  end if;
  return old;
end;
$$;


--
-- Name: invite_member(text, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.invite_member(email text, role text, token_hash text) RETURNS TABLE(id uuid, organization text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  actor_role text := soren.require_manager();
  tenant uuid := soren.current_tenant_id();
  normalized text := lower(btrim(invite_member.email));
  new_id uuid;
begin
  if invite_member.role = 'owner' and actor_role <> 'owner' then
    raise insufficient_privilege using message = 'só Owner convida Owner';
  end if;
  if exists (
    select 1 from soren.memberships m join auth.users u on u.id = m.user_id
    where m.tenant_id = tenant and lower(u.email) = normalized
  ) then
    raise exception 'já tem Papel' using errcode = 'DR004';
  end if;

  -- An expired invite does not block a new one.
  delete from soren.invitations i
  where i.tenant_id = tenant and i.email = normalized and i.accepted_at is null and i.expires_at < now();

  insert into soren.invitations (tenant_id, email, role, token_hash, invited_by)
  values (tenant, normalized, invite_member.role, invite_member.token_hash, auth.uid())
  returning invitations.id into new_id;

  return query
    select new_id, o.name from public.organizations o where o.id = tenant;
end;
$$;


--
-- Name: is_manager(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.is_manager() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select soren.current_aal() = 'aal2' and exists (
    select 1 from soren.memberships m
    where m.tenant_id = soren.current_tenant_id()
      and m.user_id = auth.uid()
      and m.role in ('owner', 'admin')
  )
$$;


--
-- Name: jira_hook(text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.jira_hook(token_hash text, issue_key text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  found soren.itsm_connections;
  wanted jsonb;
begin
  select * into found from soren.itsm_connections c
  where c.hook_token_hash = jira_hook.token_hash and c.provider = 'jira'
    and c.status = 'active' and c.sync_status;
  if found.id is null then
    return false;
  end if;
  wanted := jsonb_build_object('connection_id', found.id, 'provider', 'jira',
    'issue_key', case when jira_hook.issue_key ~ '^[A-Z][A-Z0-9_]{1,19}-[0-9]{1,10}$'
      then jira_hook.issue_key end);
  if not exists (
    select 1 from soren.outbox_messages o
    where o.published_at is null and o.tenant_id = found.tenant_id and o.topic = 'itsm.sync'
      and o.payload = wanted
  ) then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (found.tenant_id, 'itsm.sync', wanted);
  end if;
  return true;
end;
$_$;


--
-- Name: join_if_room(uuid, uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.join_if_room(tenant uuid, member uuid, coder_role text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into soren.memberships (tenant_id, user_id, role)
  values (tenant, member, soren.role_from_coder(coder_role))
  on conflict (tenant_id, user_id) do nothing;
exception when sqlstate 'DR051' then
  null;
end;
$$;


--
-- Name: join_organizations(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.join_organizations() RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  member record;
begin
  for member in
    select m.org_id, m.role
    from public.organization_members m
    join soren.tenants t on t.id = m.org_id and t.status = 'active'
    where m.user_id = auth.uid()
      and not exists (
        select 1 from soren.memberships d where d.tenant_id = m.org_id and d.user_id = m.user_id
      )
      and not exists (
        select 1 from soren.membership_removals r
        where r.tenant_id = m.org_id and r.user_id = m.user_id
      )
  loop
    perform soren.join_if_room(member.org_id, auth.uid(), member.role);
  end loop;
end;
$$;


--
-- Name: list_audit_actors(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.list_audit_actors() RETURNS TABLE(user_id uuid, email text)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.require_manager();
  return query
    select m.user_id, u.email::text
    from soren.memberships m
    join auth.users u on u.id = m.user_id
    where m.tenant_id = soren.current_tenant_id();
end;
$$;


--
-- Name: list_invitations(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.list_invitations() RETURNS TABLE(id uuid, email text, role text, expires_at timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.require_manager();
  return query
    select i.id, i.email, i.role, i.expires_at
    from soren.invitations i
    where i.tenant_id = soren.current_tenant_id() and i.accepted_at is null
    order by i.created_at;
end;
$$;


--
-- Name: list_members(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.list_members() RETURNS TABLE(id uuid, display_name text, email text, role text, mfa_enabled boolean)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.require_manager();
  return query
    select m.id, p.display_name, u.email::text, m.role, exists (
      select 1 from auth.mfa_factors f where f.user_id = m.user_id and f.status::text = 'verified'
    )
    from soren.memberships m
    join auth.users u on u.id = m.user_id
    left join public.profiles p on p.user_id = m.user_id
    where m.tenant_id = soren.current_tenant_id()
    order by coalesce(p.display_name, u.email::text);
end;
$$;


--
-- Name: list_organizations(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.list_organizations() RETURNS TABLE(id uuid, name text, slug text, role text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select t.id, o.name, o.slug, m.role
  from soren.memberships m
  join soren.tenants t on t.id = m.tenant_id
  join public.organizations o on o.id = t.id
  where m.user_id = auth.uid() and t.status = 'active'
$$;


--
-- Name: lock_audit_partition(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.lock_audit_partition(partition_name text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  execute format('alter table soren.%I enable row level security', partition_name);
  execute format('revoke all on soren.%I from public, anon, authenticated, service_role', partition_name);
end;
$$;


--
-- Name: memberships; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.memberships (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    user_id uuid NOT NULL,
    role text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT memberships_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'admin'::text, 'analyst'::text, 'viewer'::text])))
);


--
-- Name: TABLE memberships; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.memberships IS 'Papel do Usuário no Soren, sobre o Vínculo de public.organization_members.';


--
-- Name: locked_target(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.locked_target(target uuid, actor_role text) RETURNS soren.memberships
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  membership soren.memberships;
begin
  perform 1 from soren.tenants t where t.id = tenant for update;
  select * into membership from soren.memberships m where m.id = target and m.tenant_id = tenant;
  if not found then
    raise no_data_found using message = 'membro não encontrado';
  end if;
  if membership.role = 'owner' and actor_role <> 'owner' then
    raise insufficient_privilege using message = 'só Owner altera Owner';
  end if;
  return membership;
end;
$$;


--
-- Name: connectors; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.connectors (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    provider text NOT NULL,
    name text NOT NULL,
    config jsonb DEFAULT '{}'::jsonb NOT NULL,
    secret_id uuid,
    status text DEFAULT 'active'::text NOT NULL,
    consecutive_failures integer DEFAULT 0 NOT NULL,
    checkpoint jsonb,
    sync_interval_seconds integer DEFAULT 300 NOT NULL,
    last_sync_at timestamp with time zone,
    last_error text,
    next_run_at timestamp with time zone DEFAULT now() NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    paused_reason text,
    config_version integer DEFAULT 0 NOT NULL,
    CONSTRAINT connectors_config_check CHECK ((jsonb_typeof(config) = 'object'::text)),
    CONSTRAINT connectors_last_error_check CHECK ((char_length(last_error) <= 500)),
    CONSTRAINT connectors_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT connectors_paused_reason_check CHECK ((paused_reason = ANY (ARRAY['auth'::text, 'manual'::text, 'api_limit'::text]))),
    CONSTRAINT connectors_provider_check CHECK ((provider = ANY (ARRAY['fake'::text, 'gcp'::text, 'salesforce'::text, 'sap'::text, 'odata'::text]))),
    CONSTRAINT connectors_status_check CHECK ((status = ANY (ARRAY['active'::text, 'paused'::text, 'failing'::text, 'disabled'::text]))),
    CONSTRAINT connectors_sync_interval_seconds_check CHECK (((sync_interval_seconds >= 60) AND (sync_interval_seconds <= 86400)))
);


--
-- Name: TABLE connectors; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.connectors IS 'Conector: coleta autenticada de um provedor para uma Integração.';


--
-- Name: managed_connector(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.managed_connector(target uuid) RETURNS soren.connectors
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  target_row soren.connectors;
begin
  if not soren.is_manager() then
    raise insufficient_privilege using message = 'exige Owner ou Admin com MFA';
  end if;
  select * into target_row from soren.connectors c
  where c.id = target and c.tenant_id = soren.current_tenant_id() for update;
  if not found then
    raise no_data_found using message = 'Conector não encontrado';
  end if;
  return target_row;
end;
$$;


--
-- Name: mark_execution_hours(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.mark_execution_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if tg_op in ('UPDATE', 'DELETE') then
    insert into soren.execution_stats_dirty (tenant_id, integration_id, hour)
    select old.tenant_id, old.integration_id, soren.utc_hour(old.first_event_at)
    where exists (select 1 from soren.integrations i where i.id = old.integration_id)
    on conflict do nothing;
  end if;
  if tg_op in ('INSERT', 'UPDATE') then
    insert into soren.execution_stats_dirty (tenant_id, integration_id, hour)
    values (new.tenant_id, new.integration_id, soren.utc_hour(new.first_event_at))
    on conflict do nothing;
  end if;
  return null;
end;
$$;


--
-- Name: mark_incident_execution_hours(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.mark_incident_execution_hours() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  insert into soren.execution_stats_dirty (tenant_id, integration_id, hour)
  select x.tenant_id, x.integration_id, soren.utc_hour(x.first_event_at)
  from soren.executions x
  where (x.tenant_id, x.id) in (
    select old.tenant_id, old.execution_id where tg_op <> 'INSERT'
    union all
    select new.tenant_id, new.execution_id where tg_op <> 'DELETE'
  )
  on conflict do nothing;
  return null;
end;
$$;


--
-- Name: mark_sso_domain(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.mark_sso_domain(target uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  -- It only checks, never undoes: a DNS query that failed turns off no one's SSO.
  update soren.sso_domains d set verified_at = coalesce(d.verified_at, now()) where d.id = target;
  return found;
exception when unique_violation then
  -- Another Organization already proved the same domain.
  return false;
end;
$$;


--
-- Name: my_retention(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.my_retention(data_class text) RETURNS integer
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select soren.effective_retention(soren.current_tenant_id(), my_retention.data_class)
$$;


--
-- Name: my_usage(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.my_usage() RETURNS TABLE(resource text, period text, used bigint, quota bigint)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select l.resource, l.period, soren.current_usage(soren.current_tenant_id(), l.resource), l."limit"
  from soren.plan_limits l
  join soren.tenants t on t.plan = l.plan
  where t.id = soren.current_tenant_id()
  order by array_position(array['events_ingested', 'diagnoses_llm', 'storage_bytes', 'connectors_active', 'members'], l.resource)
$$;


--
-- Name: open_report_share(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.open_report_share(token_hash text) RETURNS TABLE(download_url text, format text, filename text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select s.download_url, r.format,
    'inc-' || lpad(coalesce(i.number, 0)::text, 4, '0') || '.' || r.format
  from soren.active_report_share(open_report_share.token_hash) s
  join soren.reports r on r.tenant_id = s.tenant_id and r.id = s.report_id
  join soren.incidents i on i.tenant_id = r.tenant_id and i.id = r.incident_id
  where s.id is not null
$$;


--
-- Name: pause_connector(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.pause_connector(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  connector_row soren.connectors := soren.managed_connector(target);
begin
  if connector_row.status = 'disabled' then
    raise exception 'Conector desativado' using errcode = 'DR008';
  end if;
  update soren.connectors set status = 'paused', paused_reason = 'manual' where id = connector_row.id;
  perform soren.record_audit(connector_row.tenant_id, 'connector.pause', target::text);
end;
$$;


--
-- Name: plan_limit(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.plan_limit(tenant uuid, resource text) RETURNS bigint
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select l."limit" from soren.plan_limits l
  join soren.tenants t on t.plan = l.plan
  where t.id = tenant and l.resource = plan_limit.resource
$$;


--
-- Name: platform_health(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.platform_health() RETURNS jsonb
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  with finished as (
    select d.status, d.duration_ms,
      exists (select 1 from soren.usage_llm u where u.tenant_id = d.tenant_id
        and u.diagnosis_id = d.id) as used_llm
    from soren.diagnoses d
    where d.status in ('published', 'inconclusive', 'failed_llm', 'failed')
      and d.updated_at > now() - interval '1 hour'
  )
  select jsonb_build_object(
    'outbox_pending', (select count(*) from soren.outbox_messages
      where published_at is null and attempts < 10),
    'outbox_lag_seconds', coalesce((select extract(epoch from now() - min(created_at))
      from soren.outbox_messages where published_at is null and attempts < 10), 0),
    'outbox_stuck', (select count(*) from soren.outbox_messages
      where published_at is null and attempts >= 10),
    'ingestion_batches_pending', (select count(*) from soren.ingestion_batches
      where processed_at is null and failed_at is null),
    'ingestion_lag_seconds', coalesce((select extract(epoch from now() - min(created_at))
      from soren.ingestion_batches where processed_at is null and failed_at is null), 0),
    'ingestion_batches_failed_1h', (select count(*) from soren.ingestion_batches
      where failed_at > now() - interval '1 hour'),
    'connectors_failing', (select count(*) from soren.connectors where status = 'failing'),
    'sync_p95_seconds_1h', coalesce((select percentile_cont(0.95) within group (
      order by extract(epoch from finished_at - started_at)) from soren.connector_syncs
      where finished_at > now() - interval '1 hour'), 0),
    'diagnoses_queued', (select count(*) from soren.diagnoses where status = 'queued'),
    'diagnosis_queue_seconds', coalesce((select extract(epoch from now() - min(created_at))
      from soren.diagnoses where status = 'queued'), 0),
    'diagnosis_p95_seconds_1h', coalesce((select percentile_cont(0.95) within group (
      order by duration_ms / 1000.0) from finished where duration_ms is not null), 0),
    'diagnoses_failed_1h', (select count(*) from finished where status = 'failed'),
    -- LLM failure on the Diagnoses that called the LLM (Quota reservation, #31).
    'llm_error_rate_1h', coalesce((select (count(*) filter (where status = 'failed_llm'))::float
      / nullif(count(*), 0) from finished where used_llm), 0),
    'llm_tokens_1h', coalesce((select sum(input_tokens + output_tokens) from soren.usage_llm
      where created_at > now() - interval '1 hour'), 0),
    'db_connections', (select count(*) from pg_stat_activity),
    'db_max_connections', current_setting('max_connections')::int
  )
$$;


--
-- Name: promote_incident_to_knowledge(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.promote_incident_to_knowledge(incident uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  found_incident soren.incidents;
  latest soren.diagnoses;
  review soren.diagnosis_feedback;
  evidence text;
  content text;
  created uuid;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  select * into found_incident from soren.incidents i where i.tenant_id = tenant and i.id = incident;
  if found_incident.id is null then
    raise no_data_found using message = 'Incidente não encontrado';
  end if;
  if found_incident.status <> 'resolved' then
    raise exception 'Incidente ainda não resolvido' using errcode = 'DR022';
  end if;
  select * into latest from soren.diagnoses d
  where d.tenant_id = tenant and d.incident_id = incident
    and d.status in ('published', 'inconclusive', 'failed_llm')
  order by d.version desc limit 1;
  select * into review from soren.diagnosis_feedback f
  where f.tenant_id = tenant and f.diagnosis_id = latest.id and f.verdict in ('accepted', 'corrected')
  order by (f.verdict = 'corrected') desc, f.created_at desc limit 1;
  if review.id is null then
    raise exception 'Sem Diagnóstico aceito ou corrigido' using errcode = 'DR023';
  end if;
  select string_agg('- ' || e.label || ': ' || e.finding, E'\n' order by e.rank) into evidence
  from soren.diagnosis_evidence e where e.tenant_id = tenant and e.diagnosis_id = latest.id;
  content := '# INC-' || lpad(found_incident.number::text, 4, '0') || ' · ' || found_incident.title || E'\n\n'
    || '## Classificação' || E'\n\n' || coalesce(review.correct_category, latest.classification, found_incident.category) || E'\n\n'
    || '## Causa' || E'\n\n' || coalesce(review.correct_cause, latest.probable_cause, 'Não registrada.') || E'\n\n'
    || '## Evidências' || E'\n\n' || coalesce(evidence, 'Nenhuma.') || E'\n\n'
    || '## Resolução' || E'\n\n' || coalesce(found_incident.resolution_note, 'Não registrada.');
  insert into soren.knowledge_documents (tenant_id, title, source, incident_id, content_type,
    size_bytes, status, body)
  values (tenant, left('INC-' || lpad(found_incident.number::text, 4, '0') || ' · ' || found_incident.title, 200),
    'incident', incident, 'text/markdown', octet_length(content), 'indexing', content)
  on conflict (tenant_id, incident_id) where source = 'incident' do nothing
  returning id into created;
  if created is null then
    raise exception 'Incidente já promovido' using errcode = '23505';
  end if;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'knowledge.index', jsonb_build_object('document_id', created));
  perform soren.record_audit(tenant, 'knowledge.promoted', created::text);
  return created;
end;
$$;


--
-- Name: purge_tenant(uuid, integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.purge_tenant(tenant uuid, storage_objects integer) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  found_tenant soren.tenants;
  secrets integer;
  receipt uuid;
  counts jsonb;
begin
  select * into found_tenant from soren.tenants t
  where t.id = tenant and t.deletion_scheduled_for <= now() for update;
  if found_tenant.id is null then
    raise exception 'Organização sem exclusão vencida' using errcode = 'DR042';
  end if;
  delete from vault.secrets s
  where s.id in (select c.secret_id from soren.connectors c where c.tenant_id = tenant and c.secret_id is not null)
    or s.id in (select n.secret_id from soren.notification_channels n
      where n.tenant_id = tenant and n.secret_id is not null);
  get diagnostics secrets = row_count;
  counts := jsonb_build_object(
    'storage_objects', storage_objects,
    'vault_secrets', secrets,
    -- So the check can look in the Vault later (the secret name carries the Connector id).
    'connectors', (select coalesce(jsonb_agg(c.id), '[]') from soren.connectors c where c.tenant_id = tenant),
    -- Slack and Teams webhooks (#41): the secret name carries the channel id.
    'notification_channels', (select coalesce(jsonb_agg(n.id), '[]') from soren.notification_channels n
      where n.tenant_id = tenant),
    'events', (select count(*) from soren.events e where e.tenant_id = tenant),
    'incidents', (select count(*) from soren.incidents i where i.tenant_id = tenant),
    'knowledge_documents', (select count(*) from soren.knowledge_documents k where k.tenant_id = tenant),
    'ingestion_tokens', (select count(*) from soren.ingestion_tokens k where k.tenant_id = tenant),
    'memberships', (select count(*) from soren.memberships m where m.tenant_id = tenant)
  );
  delete from soren.user_active_tenant u where u.tenant_id = tenant;
  -- The Dashboard queue (#21) has no FK on purpose; it is cleared by hand.
  delete from soren.execution_stats_dirty d where d.tenant_id = tenant;
  delete from soren.tenants t where t.id = tenant;
  insert into soren.deletion_receipts (tenant_id, requested_by, requested_at, removed)
  values (tenant, found_tenant.deletion_requested_by, found_tenant.deletion_requested_at, counts)
  returning id into receipt;
  return receipt;
end;
$$;


--
-- Name: purge_tenant_data(uuid, integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.purge_tenant_data(tenant uuid, raw_logs integer DEFAULT 0) RETURNS jsonb
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  events_cutoff timestamptz := now() - make_interval(days => soren.effective_retention(tenant, 'events'));
  incidents_cutoff timestamptz := now() - make_interval(days => soren.effective_retention(tenant, 'incidents'));
  audit_cutoff timestamptz := now() - make_interval(days => soren.effective_retention(tenant, 'audit'));
  counts jsonb := jsonb_build_object('raw_logs', raw_logs);
  removed integer;
begin
  delete from soren.incidents i
  where i.tenant_id = tenant and i.status in ('resolved', 'dismissed')
    and coalesce(i.resolved_at, i.last_seen_at) < incidents_cutoff;
  get diagnostics removed = row_count;
  counts := counts || jsonb_build_object('incidents', removed);

  delete from soren.events e where e.tenant_id = tenant and e.timestamp < events_cutoff;
  get diagnostics removed = row_count;
  counts := counts || jsonb_build_object('events', removed);

  -- The survivor takes the merged ones along (cascade): neither may sit in an Incident.
  delete from soren.executions x
  where x.tenant_id = tenant and x.merged_into is null and x.last_event_at < events_cutoff
    and not exists (
      select 1 from soren.incident_executions ie
      where ie.tenant_id = x.tenant_id and ie.execution_id = x.id
    )
    and not exists (
      select 1 from soren.executions m
      join soren.incident_executions ie on ie.tenant_id = m.tenant_id and ie.execution_id = m.id
      where m.tenant_id = x.tenant_id and m.merged_into = x.id
    );
  get diagnostics removed = row_count;
  counts := counts || jsonb_build_object('executions', removed);

  perform set_config('soren.retention', 'on', true);
  delete from soren.audit_logs a where a.tenant_id = tenant and a.occurred_at < audit_cutoff;
  get diagnostics removed = row_count;
  perform set_config('soren.retention', 'off', true);
  counts := counts || jsonb_build_object('audit', removed);

  perform soren.write_audit(tenant, 'retention.purge', 'retention', null, null, counts);
  return counts;
end;
$$;


--
-- Name: put_connector_secret(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.put_connector_secret(target uuid, secret text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  connector_row soren.connectors := soren.managed_connector(target);
begin
  if connector_row.secret_id is null then
    update soren.connectors
    set secret_id = vault.create_secret(secret, 'soren/connector/' || target, 'Credencial de Conector do Soren')
    where id = target;
  else
    perform vault.update_secret(connector_row.secret_id, secret);
  end if;
  update soren.connectors
  set consecutive_failures = 0, last_error = null,
      next_run_at = case when paused_reason = 'api_limit' then next_run_at else now() end,
      status = case when status = 'paused' and paused_reason = 'auth' then 'active' else status end,
      paused_reason = case when status = 'paused' and paused_reason = 'auth' then null else paused_reason end
  where id = target;
  perform soren.record_audit(connector_row.tenant_id, 'connector.secret.update', target::text);
end;
$$;


--
-- Name: put_itsm_tokens(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.put_itsm_tokens(target uuid, tokens text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select vault.update_secret(c.secret_id, tokens) from soren.itsm_connections c where c.id = target
$$;


--
-- Name: queue_alert_from_connector(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.queue_alert_from_connector() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if soren.has_alert_rules(new.tenant_id, 'connector_failing') then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (new.tenant_id, 'alert.evaluate',
      jsonb_build_object('source', 'connector.failing', 'connector_id', new.id));
  end if;
  return new;
end;
$$;


--
-- Name: queue_alert_from_outbox(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.queue_alert_from_outbox() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if soren.has_alert_rules(new.tenant_id, 'incident') then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (new.tenant_id, 'alert.evaluate', new.payload || jsonb_build_object('source', new.topic));
  end if;
  return new;
end;
$$;


--
-- Name: queue_comment_to_jira(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.queue_comment_to_jira() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if new.external_id is null and new.body_md ~* '^#jira\s' and exists (
      select 1 from soren.incident_tickets t
      where t.tenant_id = new.tenant_id and t.incident_id = new.incident_id and t.provider = 'jira'
        and t.status in ('open', 'done')) then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (new.tenant_id, 'itsm.comment', jsonb_build_object('comment_id', new.id));
  end if;
  return new;
end;
$$;


--
-- Name: queue_ticket(uuid, uuid, uuid, uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.queue_ticket(tenant uuid, incident uuid, requester uuid, rule uuid, provider text DEFAULT 'jira'::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  created uuid;
begin
  if not exists (select 1 from soren.itsm_connections c
      where c.tenant_id = tenant and c.provider = queue_ticket.provider and c.status = 'active'
        and (c.project_key is not null or c.instance_url is not null)) then
    raise exception 'ITSM não configurado' using errcode = 'DR080';
  end if;
  insert into soren.incident_tickets (tenant_id, incident_id, provider, requested_by, rule_id)
  values (tenant, incident, queue_ticket.provider, requester, rule)
  on conflict on constraint incident_tickets_tenant_id_incident_id_provider_key do nothing
  returning id into created;
  if created is null then
    -- Falhou antes: pedir de novo tenta outra vez.
    update soren.incident_tickets t set status = 'creating', error = null, claimed_at = null
    where t.tenant_id = tenant and t.incident_id = incident and t.provider = queue_ticket.provider
      and t.status = 'failed'
    returning id into created;
  end if;
  if created is not null then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (tenant, 'itsm.ticket', jsonb_build_object('ticket_id', created));
  end if;
  return created;
end;
$$;


--
-- Name: queue_webhooks(uuid, text, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.queue_webhooks(tenant uuid, event text, subject jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  with created as (
    insert into soren.webhook_deliveries (tenant_id, webhook_id, event, subject)
    select w.tenant_id, w.id, queue_webhooks.event, queue_webhooks.subject
    from soren.webhooks w
    where w.tenant_id = queue_webhooks.tenant and w.enabled and queue_webhooks.event = any(w.events)
    returning id
  )
  insert into soren.outbox_messages (tenant_id, topic, payload)
  select queue_webhooks.tenant, 'webhook.deliver', jsonb_build_object('delivery_id', created.id)
  from created;
end;
$$;


--
-- Name: quota_recipients(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.quota_recipients(tenant uuid) RETURNS TABLE(organization text, email text)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select o.name, u.email::text
  from soren.memberships m
  join auth.users u on u.id = m.user_id
  join public.organizations o on o.id = m.tenant_id
  where m.tenant_id = tenant and m.role in ('owner', 'admin') and u.email is not null
$$;


--
-- Name: raw_log_expiry(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.raw_log_expiry() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if new.expires_at > now() + interval '2 days' then
    new.expires_at := new.created_at
      + make_interval(days => soren.effective_retention(new.tenant_id, 'raw_logs'));
  end if;
  return new;
end;
$$;


--
-- Name: read_change(numeric, numeric); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_change(current_value numeric, previous_value numeric) RETURNS numeric
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case when current_value is null or previous_value is null or previous_value = 0 then null
    else (current_value - previous_value) / previous_value end
$$;


--
-- Name: read_cursor(timestamp with time zone, uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_cursor(cursor_at timestamp with time zone, cursor_id uuid) RETURNS void
    LANGUAGE plpgsql IMMUTABLE
    SET search_path TO ''
    AS $$
begin
  if (cursor_at is null) <> (cursor_id is null) then
    raise exception 'cursor pela metade' using errcode = 'DR111';
  end if;
end;
$$;


--
-- Name: read_diagnoses(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_diagnoses(incident uuid) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select coalesce(jsonb_agg(soren.read_diagnosis_summary(d) order by d.version desc), '[]'::jsonb)
  from soren.diagnoses d where d.incident_id = incident
$$;


--
-- Name: read_diagnosis(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_diagnosis(target uuid) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select soren.read_diagnosis_summary(d) || jsonb_build_object(
    'probable_cause', d.probable_cause, 'responsible_system', d.responsible_system,
    'include_knowledge_base', d.include_knowledge_base,
    'verification_notes', d.verification_notes, 'provider', d.provider, 'model', d.model,
    'ruleset_version', d.ruleset_version, 'input_tokens', d.input_tokens,
    'output_tokens', d.output_tokens, 'duration_ms', d.duration_ms, 'error', d.error,
    'hypotheses', coalesce((
      select jsonb_agg(jsonb_build_object(
        'rank', h.rank, 'statement', h.statement, 'confidence', h.confidence::float8
      ) order by h.rank)
      from soren.diagnosis_hypotheses h where h.diagnosis_id = d.id
    ), '[]'::jsonb),
    -- From the Rule, the first Event it pointed at, with the instant: the link takes the query
    -- of the Event straight to its partition.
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
      from soren.diagnosis_evidence e
      left join soren.rule_matches m on m.tenant_id = e.tenant_id and m.id = e.rule_match_id
      left join soren.executions x on x.tenant_id = m.tenant_id and x.id = m.execution_id
      left join soren.events me on me.tenant_id = m.tenant_id and me.id = m.matched_event_ids[1]
        and me.timestamp between x.first_event_at and x.last_event_at
      left join soren.events ev on ev.tenant_id = e.tenant_id and ev.id = e.event_id
        and ev.timestamp = e.event_timestamp
      where e.diagnosis_id = d.id
    ), '[]'::jsonb),
    'recommendations', coalesce((
      select jsonb_agg(jsonb_build_object('rank', r.rank, 'text', r.text, 'kind', r.kind) order by r.rank)
      from soren.diagnosis_recommendations r where r.diagnosis_id = d.id
    ), '[]'::jsonb),
    'feedback', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', f.id, 'verdict', f.verdict, 'correct_category', f.correct_category,
        'correct_cause', f.correct_cause, 'responsible_system', f.responsible_system,
        'comment', f.comment, 'reviewer_id', f.reviewer_id,
        'time_to_review_s', f.time_to_review_s, 'created_at', f.created_at
      ) order by f.created_at)
      from soren.diagnosis_feedback f where f.diagnosis_id = d.id
    ), '[]'::jsonb)
  )
  from soren.diagnoses d where d.id = target
$$;


--
-- Name: diagnoses; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.diagnoses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    incident_id uuid NOT NULL,
    version integer NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    stage text DEFAULT 'queued'::text NOT NULL,
    requested_mode text NOT NULL,
    mode text NOT NULL,
    include_knowledge_base boolean DEFAULT true NOT NULL,
    processing_key text NOT NULL,
    classification text,
    probable_cause text,
    confidence numeric(3,2),
    responsible_system text,
    requires_human_review boolean DEFAULT true NOT NULL,
    verification_notes jsonb DEFAULT '[]'::jsonb NOT NULL,
    provider text,
    model text,
    ruleset_version text,
    input_tokens integer DEFAULT 0 NOT NULL,
    output_tokens integer DEFAULT 0 NOT NULL,
    duration_ms integer,
    error text,
    attempts integer DEFAULT 0 NOT NULL,
    requested_by uuid,
    started_at timestamp with time zone,
    published_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT diagnoses_attempts_check CHECK ((attempts >= 0)),
    CONSTRAINT diagnoses_classification_check CHECK ((char_length(classification) <= 80)),
    CONSTRAINT diagnoses_confidence_check CHECK (((confidence >= (0)::numeric) AND (confidence <= (1)::numeric))),
    CONSTRAINT diagnoses_duration_ms_check CHECK ((duration_ms >= 0)),
    CONSTRAINT diagnoses_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT diagnoses_input_tokens_check CHECK ((input_tokens >= 0)),
    CONSTRAINT diagnoses_mode_check CHECK ((mode = ANY (ARRAY['hybrid'::text, 'rules_only'::text]))),
    CONSTRAINT diagnoses_output_tokens_check CHECK ((output_tokens >= 0)),
    CONSTRAINT diagnoses_probable_cause_check CHECK ((char_length(probable_cause) <= 2000)),
    CONSTRAINT diagnoses_processing_key_check CHECK (((char_length(processing_key) >= 1) AND (char_length(processing_key) <= 200))),
    CONSTRAINT diagnoses_requested_mode_check CHECK ((requested_mode = ANY (ARRAY['hybrid'::text, 'rules_only'::text]))),
    CONSTRAINT diagnoses_responsible_system_check CHECK ((responsible_system = ANY (ARRAY['sap'::text, 'salesforce'::text, 'gcp'::text, 'other'::text]))),
    CONSTRAINT diagnoses_stage_check CHECK ((stage = ANY (ARRAY['queued'::text, 'validation'::text, 'correlation'::text, 'rules'::text, 'knowledge'::text, 'llm'::text, 'verification'::text, 'done'::text]))),
    CONSTRAINT diagnoses_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'running'::text, 'published'::text, 'inconclusive'::text, 'failed_llm'::text, 'failed'::text]))),
    CONSTRAINT diagnoses_verification_notes_check CHECK ((jsonb_typeof(verification_notes) = 'array'::text)),
    CONSTRAINT diagnoses_version_check CHECK ((version > 0))
);


--
-- Name: TABLE diagnoses; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.diagnoses IS 'Diagnóstico versionado de um Incidente; imutável depois de publicado.';


--
-- Name: read_diagnosis_summary(soren.diagnoses); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_diagnosis_summary(d soren.diagnoses) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'id', d.id, 'incident_id', d.incident_id, 'version', d.version, 'status', d.status,
    'stage', d.stage, 'requested_mode', d.requested_mode, 'mode', d.mode,
    'classification', d.classification, 'confidence', d.confidence::float8,
    'requires_human_review', d.requires_human_review, 'created_at', d.created_at,
    'published_at', d.published_at
  )
$$;


--
-- Name: integrations; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.integrations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid DEFAULT soren.current_tenant_id() NOT NULL,
    name text NOT NULL,
    description text,
    source_system text NOT NULL,
    target_system text NOT NULL,
    owner_team text,
    environment text NOT NULL,
    archived_at timestamp with time zone,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT integrations_description_check CHECK ((char_length(description) <= 500)),
    CONSTRAINT integrations_environment_check CHECK ((environment = ANY (ARRAY['dev'::text, 'hml'::text, 'prd'::text]))),
    CONSTRAINT integrations_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT integrations_owner_team_check CHECK (((char_length(btrim(owner_team)) >= 1) AND (char_length(btrim(owner_team)) <= 80))),
    CONSTRAINT integrations_source_system_check CHECK ((source_system = ANY (ARRAY['sap'::text, 'salesforce'::text, 'gcp'::text, 'other'::text]))),
    CONSTRAINT integrations_target_system_check CHECK ((target_system = ANY (ARRAY['sap'::text, 'salesforce'::text, 'gcp'::text, 'other'::text])))
);


--
-- Name: TABLE integrations; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.integrations IS 'Integração: fluxo de negócio monitorado entre origem e destino, em um Ambiente.';


--
-- Name: read_incident(soren.incidents, soren.integrations); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_incident(n soren.incidents, i soren.integrations) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select jsonb_build_object(
    'id', n.id, 'number', n.number, 'title', n.title, 'category', n.category,
    'severity', n.severity, 'status', n.status, 'rule_code', n.rule_code,
    'rule_version', n.rule_version, 'integration_id', n.integration_id,
    'integration_name', i.name, 'environment', i.environment,
    'first_seen_at', n.first_seen_at, 'last_seen_at', n.last_seen_at,
    'execution_count', n.execution_count, 'assignee_id', n.assignee_id,
    'resolved_at', n.resolved_at
  )
$$;


--
-- Name: read_incident_detail(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_incident_detail(target uuid) RETURNS jsonb
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select soren.read_incident(n, i) || jsonb_build_object(
    'resolution_note', n.resolution_note,
    'executions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', x.id, 'status', x.status, 'first_event_at', x.first_event_at,
        'duration_ms', x.duration_ms, 'event_count', x.event_count,
        'correlation_keys', x.correlation_keys
      ) order by x.first_event_at desc)
      from (
        select x.* from soren.incident_executions ie
        join soren.executions x on x.tenant_id = ie.tenant_id and x.id = ie.execution_id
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
        from soren.incident_executions ie
        join soren.rule_matches m on m.tenant_id = ie.tenant_id and m.execution_id = ie.execution_id
        join soren.rule_definitions d on d.code = m.rule_code and d.version = m.rule_version
        where ie.tenant_id = n.tenant_id and ie.incident_id = n.id
        order by m.created_at desc, m.rule_code limit 50
      ) m
    ), '[]'::jsonb),
    'history', coalesce((
      select jsonb_agg(jsonb_build_object(
        'action', h.action, 'from_value', h.from_value, 'to_value', h.to_value, 'note', h.note,
        'actor_id', h.actor_id, 'created_at', h.created_at
      ) order by h.created_at)
      from soren.incident_history h
      where h.tenant_id = n.tenant_id and h.incident_id = n.id
    ), '[]'::jsonb),
    'knowledge_document_id', k.document,
    -- The rule of soren.promote_incident_to_knowledge: once resolved, the newest final version
    -- accepted or corrected, and still out of the Knowledge base.
    'promotable', k.document is null and n.status = 'resolved' and exists (
      select 1 from soren.diagnosis_feedback f
      where f.diagnosis_id = (
        select d.id from soren.diagnoses d
        where d.tenant_id = n.tenant_id and d.incident_id = n.id
          and d.status in ('published', 'inconclusive', 'failed_llm')
        order by d.version desc limit 1
      ) and f.verdict in ('accepted', 'corrected')
    )
  )
  from soren.incidents n
  join soren.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
  cross join lateral (
    select (
      select kd.id from soren.knowledge_documents kd
      where kd.tenant_id = n.tenant_id and kd.incident_id = n.id and kd.source = 'incident'
      limit 1
    ) as document
  ) k
  where n.id = target
$$;


--
-- Name: read_tenant(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.read_tenant() RETURNS uuid
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  if tenant is null then
    if soren.access_problem() is not distinct from 'mfa_required' then
      raise exception 'a Organização exige verificação em duas etapas' using errcode = 'DR112';
    end if;
    raise exception 'sem Organização ativa' using errcode = 'DR110';
  end if;
  return tenant;
end;
$$;


--
-- Name: record_audit(uuid, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.record_audit(tenant uuid, action text, target text) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select soren.write_audit(tenant, action, split_part(action, '.', 1), target, null, null)
  where action not in ('connector.create', 'connector.update', 'connector.pause', 'connector.resume')
$$;


--
-- Name: record_audit_export(jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.record_audit_export(filters jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.require_manager();
  perform soren.write_audit(soren.current_tenant_id(), 'audit.exported', 'audit', null, null, filters);
end;
$$;


--
-- Name: record_membership_removal(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.record_membership_removal() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if exists (select 1 from soren.tenants t where t.id = old.tenant_id)
     and exists (
       select 1 from public.organization_members m
       where m.org_id = old.tenant_id and m.user_id = old.user_id
     ) then
    insert into soren.membership_removals (tenant_id, user_id)
    values (old.tenant_id, old.user_id)
    on conflict (tenant_id, user_id) do update set removed_at = now();
  end if;
  return old;
end;
$$;


--
-- Name: record_report_share_access(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.record_report_share_access(token_hash text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  share soren.report_shares := soren.active_report_share(token_hash);
begin
  if share.id is null then
    return;
  end if;
  update soren.report_shares s set access_count = s.access_count + 1, last_accessed_at = now()
  where s.id = share.id;
  perform soren.write_audit(share.tenant_id, 'report.share_accessed', 'report',
    share.report_id::text, null, jsonb_build_object('share_id', share.id));
end;
$$;


--
-- Name: refresh_execution_stats(integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.refresh_execution_stats(batch integer DEFAULT 5000) RETURNS integer
    LANGUAGE sql
    SET search_path TO ''
    AS $$
  with taken as (
    delete from soren.execution_stats_dirty d
    using (
      select tenant_id, integration_id, hour from soren.execution_stats_dirty
      order by queued_at limit batch for update skip locked
    ) picked
    where d.tenant_id = picked.tenant_id and d.integration_id = picked.integration_id
      and d.hour = picked.hour
    returning d.tenant_id, d.integration_id, d.hour
  ),
  categorized as (
    select t.tenant_id, t.integration_id, t.hour, x.status,
      coalesce(inc.category, 'UNCLASSIFIED') as category
    from taken t
    join soren.executions x
      on x.tenant_id = t.tenant_id and x.integration_id = t.integration_id
      and x.first_event_at >= t.hour and x.first_event_at < t.hour + interval '1 hour'
      and x.merged_into is null
    left join soren.incident_executions ie on ie.tenant_id = x.tenant_id and ie.execution_id = x.id
    left join soren.incidents inc on inc.tenant_id = ie.tenant_id and inc.id = ie.incident_id
  ),
  per_category as (
    select tenant_id, integration_id, hour, category, count(*)::int as n
    from categorized where status = 'failed'
    group by tenant_id, integration_id, hour, category
  ),
  counts as (
    select tenant_id, integration_id, hour, count(*)::int as total,
      (count(*) filter (where status = 'failed'))::int as failed
    from categorized
    group by tenant_id, integration_id, hour
  ),
  categories as (
    select tenant_id, integration_id, hour, jsonb_object_agg(category, n) as by_category
    from per_category
    group by tenant_id, integration_id, hour
  ),
  -- An hour with no Execution at all (all merged or moved) stays at zero, it does not vanish.
  hourly as (
    select t.tenant_id, t.integration_id, t.hour,
      coalesce(c.total, 0) as total, coalesce(c.failed, 0) as failed,
      coalesce(k.by_category, '{}') as by_category
    from taken t
    left join counts c using (tenant_id, integration_id, hour)
    left join categories k using (tenant_id, integration_id, hour)
  ),
  upserted as (
    insert into soren.execution_stats_hourly (tenant_id, integration_id, hour, total, failed, by_category)
    select h.tenant_id, h.integration_id, h.hour, h.total, h.failed, h.by_category from hourly h
    where exists (
      select 1 from soren.integrations i where i.tenant_id = h.tenant_id and i.id = h.integration_id
    )
    on conflict (tenant_id, integration_id, hour) do update
      set total = excluded.total, failed = excluded.failed, by_category = excluded.by_category
    returning 1
  )
  select count(*)::int from upserted
$$;


--
-- Name: register_agent(text, text, text, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.register_agent(token_hash text, secret_hash text, public_key text, fingerprint text, version text) RETURNS TABLE(agent_id uuid, tenant_id uuid, integration_id uuid)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  found_agent soren.agents;
begin
  select * into found_agent from soren.agents a
  where a.registration_token_hash = register_agent.token_hash and a.status = 'pending'
    and a.registration_expires_at > now()
  for update;
  if found_agent.id is null then
    raise exception 'token de registro inválido ou vencido' using errcode = 'DR070';
  end if;
  update soren.agents a set status = 'active', secret_hash = register_agent.secret_hash,
    public_key = register_agent.public_key, cert_fingerprint = fingerprint,
    version = left(register_agent.version, 40), registered_at = now(), last_seen_at = now(),
    registration_token_hash = null, registration_expires_at = null
  where a.id = found_agent.id;
  perform soren.write_audit(found_agent.tenant_id, 'agent.registered', 'agent', found_agent.id::text,
    null, jsonb_build_object('fingerprint', fingerprint, 'version', left(register_agent.version, 40)));
  return query select found_agent.id, found_agent.tenant_id, found_agent.integration_id;
end;
$$;


--
-- Name: remove_member(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.remove_member(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  actor_role text := soren.require_manager();
  membership soren.memberships := soren.locked_target(target, actor_role);
begin
  perform soren.require_other_owner(membership);
  delete from soren.memberships m where m.id = target;
end;
$$;


--
-- Name: remove_sso_domain(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.remove_sso_domain(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.require_sso_owner();
begin
  delete from soren.sso_domains d where d.id = target and d.tenant_id = tenant;
  if not found then
    raise no_data_found using message = 'domínio não encontrado';
  end if;
  -- With no verified domain, "Require SSO" has no one to apply to.
  update soren.sso_connections c set require_sso = false
  where c.tenant_id = tenant and not exists (
    select 1 from soren.sso_domains d where d.tenant_id = tenant and d.verified_at is not null);
  insert into soren.outbox_messages (tenant_id, topic, payload)
  select tenant, 'sso.sync', jsonb_build_object('connection_id', c.id)
  from soren.sso_connections c where c.tenant_id = tenant;
  perform soren.record_audit(tenant, 'sso.domain_removed', target::text);
end;
$$;


--
-- Name: report_reviews(uuid, uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.report_reviews(tenant uuid, diagnosis uuid) RETURNS TABLE(verdict text, reviewer text, comment text, created_at timestamp with time zone)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select f.verdict,
    coalesce(nullif(btrim(u.raw_user_meta_data ->> 'full_name'), ''), 'Revisor da Organização'),
    f.comment, f.created_at
  from soren.diagnosis_feedback f
  left join auth.users u on u.id = f.reviewer_id
  where f.tenant_id = tenant and f.diagnosis_id = diagnosis
  order by f.created_at
$$;


--
-- Name: request_connector_sync(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.request_connector_sync(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  connector_row soren.connectors := soren.managed_connector(target);
begin
  if connector_row.status in ('paused', 'disabled') then
    raise exception 'Conector pausado ou desativado' using errcode = 'DR007';
  end if;
  -- With a Sync in progress the worker would drop the request: better to say so now.
  if exists (
    select 1 from soren.connector_syncs s
    where s.tenant_id = connector_row.tenant_id and s.connector_id = connector_row.id
      and s.status = 'running' and s.started_at > now() - interval '10 minutes'
  ) then
    raise exception 'Sincronização em andamento' using errcode = 'DR009';
  end if;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (connector_row.tenant_id, 'connector.sync', jsonb_build_object('connector_id', connector_row.id));
end;
$$;


--
-- Name: request_diagnosis(uuid, text, boolean, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.request_diagnosis(incident uuid, requested_mode text, include_knowledge_base boolean, processing_key text) RETURNS TABLE(id uuid, status text, version integer, created boolean)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  current soren.diagnoses;
  next_version integer;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  if requested_mode not in ('hybrid', 'rules_only') then
    raise exception 'modo inválido' using errcode = '22023';
  end if;
  perform 1 from soren.incidents i where i.tenant_id = tenant and i.id = incident for update;
  if not found then
    raise no_data_found using message = 'Incidente não encontrado';
  end if;
  select * into current from soren.diagnoses d
  where d.tenant_id = tenant and d.processing_key = request_diagnosis.processing_key;
  if current.id is not null then
    if current.incident_id <> incident then
      raise exception 'chave de idempotência já usada' using errcode = '23505';
    end if;
    return query select current.id, current.status, current.version, false;
    return;
  end if;
  select coalesce(max(d.version), 0) + 1 into next_version from soren.diagnoses d
  where d.tenant_id = tenant and d.incident_id = incident;
  insert into soren.diagnoses (tenant_id, incident_id, version, requested_mode, mode,
    include_knowledge_base, processing_key, requested_by)
  values (tenant, incident, next_version, requested_mode, requested_mode,
    request_diagnosis.include_knowledge_base, request_diagnosis.processing_key, auth.uid())
  returning * into current;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'diagnosis.requested', jsonb_build_object('diagnosis_id', current.id));
  perform soren.record_audit(tenant, 'diagnosis.requested', current.id::text);
  return query select current.id, current.status, current.version, true;
end;
$$;


--
-- Name: request_raw_log_download(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.request_raw_log_download(target uuid) RETURNS text
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  path text;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  if not soren.can_export('raw_log') then
    raise exception 'a política da Organização bloqueia o download do Log bruto' using errcode = 'DR113';
  end if;
  select r.storage_path into path
  from soren.raw_log_objects r
  where r.tenant_id = tenant and r.id = target and r.expires_at > now();
  if path is null then
    raise no_data_found using message = 'Log bruto não encontrado ou vencido';
  end if;
  perform soren.record_audit(tenant, 'raw_log.downloaded', target::text);
  return path;
end;
$$;


--
-- Name: request_report(uuid, text, boolean, boolean, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.request_report(incident uuid, format text, include_timeline boolean, include_event_excerpts boolean, processing_key text) RETURNS TABLE(id uuid, status text, created boolean)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  current soren.reports;
  diagnosis uuid;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  if format not in ('pdf', 'md') then
    raise exception 'formato inválido' using errcode = '22023';
  end if;
  perform 1 from soren.incidents i where i.tenant_id = tenant and i.id = incident;
  if not found then
    raise no_data_found using message = 'Incidente não encontrado';
  end if;
  select * into current from soren.reports r
  where r.tenant_id = tenant and r.processing_key = request_report.processing_key;
  if current.id is not null then
    if current.incident_id <> incident then
      raise exception 'chave de idempotência já usada' using errcode = '23505';
    end if;
    return query select current.id, current.status, false;
    return;
  end if;
  select d.id into diagnosis from soren.diagnoses d
  where d.tenant_id = tenant and d.incident_id = incident
    and d.status in ('published', 'inconclusive', 'failed_llm')
  order by d.version desc limit 1;
  insert into soren.reports (tenant_id, incident_id, diagnosis_id, format, include_timeline,
    include_event_excerpts, processing_key, requested_by)
  values (tenant, incident, diagnosis, request_report.format, request_report.include_timeline,
    request_report.include_event_excerpts, request_report.processing_key, auth.uid())
  returning * into current;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'report.requested', jsonb_build_object('report_id', current.id));
  perform soren.record_audit(tenant, 'report.requested', current.id::text);
  return query select current.id, current.status, true;
end;
$$;


--
-- Name: request_tenant_deletion(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.request_tenant_deletion(confirmation text) RETURNS timestamp with time zone
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  role text := soren.require_manager();
  slug text;
  scheduled timestamptz := now() + interval '7 days';
begin
  if role <> 'owner' then
    raise insufficient_privilege using message = 'exige o Owner com MFA';
  end if;
  select o.slug into slug from public.organizations o where o.id = tenant;
  if slug is null or confirmation is distinct from slug then
    raise exception 'confirmação não confere com o slug da Organização' using errcode = 'DR041';
  end if;
  update soren.tenants t
  set deletion_requested_at = now(), deletion_requested_by = auth.uid(), deletion_scheduled_for = scheduled
  where t.id = tenant and t.deletion_requested_at is null;
  if not found then
    select t.deletion_scheduled_for into scheduled from soren.tenants t where t.id = tenant;
  end if;
  perform soren.write_audit(tenant, 'org.deletion_requested', 'org', tenant::text, null,
    jsonb_build_object('scheduled_for', scheduled));
  return scheduled;
end;
$$;


--
-- Name: request_ticket(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.request_ticket(target uuid, provider text DEFAULT 'jira'::text) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  -- Role read from the table, not the JWT (the claim can lag after a demotion).
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  if not exists (select 1 from soren.incidents i where i.id = target and i.tenant_id = tenant) then
    raise no_data_found using message = 'Incidente não encontrado';
  end if;
  perform soren.record_audit(tenant, 'itsm.ticket.request', target::text);
  return soren.queue_ticket(tenant, target, auth.uid(), null, request_ticket.provider);
end;
$$;


--
-- Name: require_manager(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.require_manager() RETURNS text
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  actor_role text;
begin
  select m.role into actor_role
  from soren.memberships m
  where m.tenant_id = soren.current_tenant_id() and m.user_id = auth.uid();

  if actor_role is null or actor_role not in ('owner', 'admin') or soren.current_aal() is distinct from 'aal2' then
    raise insufficient_privilege using message = 'exige Owner ou Admin com MFA';
  end if;
  return actor_role;
end;
$$;


--
-- Name: require_other_owner(soren.memberships); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.require_other_owner(membership soren.memberships) RETURNS void
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if membership.role = 'owner' and not exists (
    select 1 from soren.memberships m
    where m.tenant_id = membership.tenant_id and m.role = 'owner' and m.id <> membership.id
  ) then
    raise exception 'último Owner' using errcode = 'DR001';
  end if;
end;
$$;


--
-- Name: require_sso_owner(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.require_sso_owner() RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if soren.require_manager() <> 'owner' then
    raise insufficient_privilege using message = 'exige o Owner com MFA';
  end if;
  return soren.current_tenant_id();
end;
$$;


--
-- Name: resend_invitation(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.resend_invitation(target uuid, token_hash text) RETURNS TABLE(email text, organization text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  actor_role text := soren.require_manager();
  tenant uuid := soren.current_tenant_id();
begin
  update soren.invitations i
  set token_hash = resend_invitation.token_hash, expires_at = now() + interval '7 days'
  where i.id = target and i.tenant_id = tenant and i.accepted_at is null
    and (i.role <> 'owner' or actor_role = 'owner');
  if not found then
    raise no_data_found using message = 'convite não encontrado';
  end if;

  return query
    select i.email, o.name
    from soren.invitations i join public.organizations o on o.id = i.tenant_id
    where i.id = target;
end;
$$;


--
-- Name: resend_webhook_delivery(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.resend_webhook_delivery(target uuid) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  original soren.webhook_deliveries;
  new_id uuid;
begin
  perform soren.require_manager();
  select * into original from soren.webhook_deliveries d where d.id = target and d.tenant_id = tenant;
  if original.id is null then
    raise no_data_found using message = 'Entrega não encontrada';
  end if;
  insert into soren.webhook_deliveries (tenant_id, webhook_id, event, subject, body, resent_from)
  values (tenant, original.webhook_id, original.event, original.subject, original.body, original.id)
  returning id into new_id;
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'webhook.deliver', jsonb_build_object('delivery_id', new_id));
  perform soren.record_audit(tenant, 'webhook.resend', new_id::text);
  return new_id;
end;
$$;


--
-- Name: reserve_llm_quota(uuid, uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.reserve_llm_quota(tenant uuid, diagnosis uuid, provider text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  quota bigint := soren.plan_limit(tenant, 'diagnoses_llm');
  period date := soren.usage_period('diagnoses_llm');
  total bigint;
begin
  if exists (select 1 from soren.usage_llm u where u.tenant_id = tenant and u.diagnosis_id = diagnosis) then
    return true;
  end if;
  insert into soren.usage_records as u (tenant_id, resource, period_start, quantity)
  values (tenant, 'diagnoses_llm', period, 1)
  on conflict on constraint usage_records_tenant_id_resource_period_start_key
  do update set quantity = u.quantity + 1 where quota is null or u.quantity < quota
  returning u.quantity into total;
  if total is null then
    return false;
  end if;
  insert into soren.usage_llm (tenant_id, diagnosis_id, provider) values (tenant, diagnosis, provider);
  perform soren.usage_thresholds(tenant, 'diagnoses_llm', total - 1, total);
  return true;
end;
$$;


--
-- Name: resolve_agent(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.resolve_agent(secret_hash text) RETURNS TABLE(agent_id uuid, tenant_id uuid, integration_id uuid, public_key text, config jsonb, config_version integer)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select a.id, a.tenant_id, a.integration_id, a.public_key, a.config, a.config_version
  from soren.agents a
  join soren.tenants t on t.id = a.tenant_id and t.status = 'active'
  join soren.integrations i on i.tenant_id = a.tenant_id and i.id = a.integration_id
    and i.archived_at is null
  where a.secret_hash = resolve_agent.secret_hash and a.status = 'active'
$$;


--
-- Name: resolve_ingestion_token(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.resolve_ingestion_token(token_hash text) RETURNS TABLE(token_id uuid, tenant_id uuid, integration_id uuid)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  return query
  select t.id, t.tenant_id, t.integration_id
  from soren.ingestion_tokens t
  join soren.integrations i on i.tenant_id = t.tenant_id and i.id = t.integration_id
  join soren.tenants o on o.id = t.tenant_id
  where t.token_hash = resolve_ingestion_token.token_hash
    and t.revoked_at is null and i.archived_at is null and o.status = 'active';
  if not found then
    raise exception 'token de ingestão inválido' using errcode = 'DR006';
  end if;
end;
$$;


--
-- Name: resume_connector(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.resume_connector(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  connector_row soren.connectors := soren.managed_connector(target);
begin
  if connector_row.status = 'disabled' then
    raise exception 'Conector desativado' using errcode = 'DR008';
  end if;
  update soren.connectors
  set status = 'active', paused_reason = null, consecutive_failures = 0, next_run_at = now()
  where id = connector_row.id;
  perform soren.record_audit(connector_row.tenant_id, 'connector.resume', target::text);
end;
$$;


--
-- Name: retention_bounds(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.retention_bounds(data_class text) RETURNS TABLE(default_days integer, min_days integer, max_days integer)
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select b.default_days, b.min_days, b.max_days from (values
    ('raw_logs', 30, 7, 90),
    ('events', 90, 30, 365),
    ('incidents', 180, 90, 730),
    ('audit', 365, 365, 1825)
  ) as b(data_class, default_days, min_days, max_days)
  where b.data_class = retention_bounds.data_class
$$;


--
-- Name: revoke_agent(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.revoke_agent(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  update soren.agents a set status = 'revoked', revoked_at = now(), secret_hash = null,
    registration_token_hash = null, registration_expires_at = null
  where a.tenant_id = tenant and a.id = target and a.status <> 'revoked';
  if not found then
    raise no_data_found using message = 'Agente não encontrado';
  end if;
  perform soren.write_audit(tenant, 'agent.revoked', 'agent', target::text, null, null);
end;
$$;


--
-- Name: revoke_ingestion_token(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.revoke_ingestion_token(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if not soren.is_manager() then
    raise insufficient_privilege using message = 'exige Owner ou Admin com MFA';
  end if;
  update soren.ingestion_tokens set revoked_at = coalesce(revoked_at, now())
  where id = target and tenant_id = soren.current_tenant_id();
  if not found then
    raise no_data_found using message = 'token não encontrado';
  end if;
end;
$$;


--
-- Name: revoke_invitation(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.revoke_invitation(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  actor_role text := soren.require_manager();
begin
  delete from soren.invitations i
  where i.id = target and i.tenant_id = soren.current_tenant_id() and i.accepted_at is null
    and (i.role <> 'owner' or actor_role = 'owner');
  if not found then
    raise no_data_found using message = 'convite não encontrado';
  end if;
end;
$$;


--
-- Name: revoke_report_share(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.revoke_report_share(share uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  report uuid;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  update soren.report_shares s set revoked_at = coalesce(s.revoked_at, now()),
    revoked_by = coalesce(s.revoked_by, auth.uid())
  where s.tenant_id = tenant and s.id = share
  returning s.report_id into report;
  if report is null then
    raise no_data_found using message = 'Link não encontrado';
  end if;
  perform soren.write_audit(tenant, 'report.share_revoked', 'report', report::text, null,
    jsonb_build_object('share_id', share));
end;
$$;


--
-- Name: role_from_coder(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.role_from_coder(coder_role text) RETURNS text
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case coder_role when 'owner' then 'owner' when 'maintainer' then 'admin' else 'viewer' end
$$;


--
-- Name: rollup_usage(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.rollup_usage() RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  item record;
  rolled integer := 0;
  after bigint;
begin
  for item in
    with taken as (delete from soren.usage_deltas returning tenant_id, resource, period_start, amount)
    select tenant_id, resource, period_start, sum(amount)::bigint as amount
    from taken group by 1, 2, 3 order by 1, 2, 3
  loop
    insert into soren.usage_records as u (tenant_id, resource, period_start, quantity)
    values (item.tenant_id, item.resource, item.period_start, item.amount)
    on conflict on constraint usage_records_tenant_id_resource_period_start_key
    do update set quantity = u.quantity + excluded.quantity;
    if item.period_start = soren.usage_period(item.resource) then
      after := soren.current_usage(item.tenant_id, item.resource);
      perform soren.usage_thresholds(item.tenant_id, item.resource, after - item.amount, after);
    end if;
    rolled := rolled + 1;
  end loop;
  return rolled;
end;
$$;


--
-- Name: rotate_agent(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.rotate_agent(target uuid, token_hash text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  update soren.agents a set status = 'pending', secret_hash = null, public_key = null,
    cert_fingerprint = null, registration_token_hash = rotate_agent.token_hash,
    registration_expires_at = now() + interval '24 hours'
  where a.tenant_id = tenant and a.id = target and a.status <> 'revoked';
  if not found then
    raise no_data_found using message = 'Agente não encontrado';
  end if;
  perform soren.write_audit(tenant, 'agent.rotated', 'agent', target::text, null, null);
end;
$$;


--
-- Name: rotate_webhook_secret(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.rotate_webhook_secret(target uuid, secret text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  current_secret uuid;
begin
  perform soren.require_manager();
  select w.secret_id into current_secret from soren.webhooks w
  where w.id = target and w.tenant_id = tenant for update;
  if not found then
    raise no_data_found using message = 'Webhook não encontrado';
  end if;
  perform vault.update_secret(current_secret, secret);
  perform soren.record_audit(tenant, 'webhook.secret.rotate', target::text);
end;
$$;


--
-- Name: scim_connection(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.scim_connection(token_hash text) RETURNS uuid
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select c.tenant_id from soren.sso_connections c where c.scim_token_hash = scim_connection.token_hash
$$;


--
-- Name: scim_delete_user(text, uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.scim_delete_user(token_hash text, target uuid) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.scim_connection(token_hash);
  name text;
begin
  if tenant is null then
    raise exception 'token SCIM inválido' using errcode = 'DR106';
  end if;
  delete from soren.sso_scim_users s where s.id = target and s.tenant_id = tenant returning s.user_name into name;
  if name is null then
    return false;
  end if;
  perform soren.scim_revoke(tenant, name);
  return true;
end;
$$;


--
-- Name: scim_revoke(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.scim_revoke(tenant uuid, user_name text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  target uuid;
  owned boolean := exists (
    select 1 from soren.sso_domains d
    where d.tenant_id = tenant and d.verified_at is not null
      and d.domain = split_part(scim_revoke.user_name, '@', 2));
begin
  -- Through the Auth `users_instance_id_email_idx` index: the table belongs to the whole project.
  for target in
    select u.id from auth.users u
    where u.instance_id = '00000000-0000-0000-0000-000000000000' and lower(u.email) = scim_revoke.user_name
  loop
    delete from soren.memberships m
    where m.tenant_id = tenant and m.user_id = target and m.role <> 'owner';
    if not found then
      continue;
    end if;
    if owned then
      begin
        delete from auth.sessions s where s.user_id = target;
      exception when insufficient_privilege then
        raise warning 'soren.scim_revoke: sem permissão em auth.sessions';
      end;
    end if;
    perform soren.write_audit(tenant, 'sso.scim_deprovisioned', 'membership', target::text, null, null);
  end loop;
end;
$$;


--
-- Name: scim_set_active(text, uuid, boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.scim_set_active(token_hash text, target uuid, active boolean) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.scim_connection(token_hash);
  name text;
begin
  if tenant is null then
    raise exception 'token SCIM inválido' using errcode = 'DR106';
  end if;
  update soren.sso_scim_users s set active = scim_set_active.active
  where s.id = target and s.tenant_id = tenant returning s.user_name into name;
  if name is null then
    return false;
  end if;
  if not scim_set_active.active then
    perform soren.scim_revoke(tenant, name);
  end if;
  return true;
end;
$$;


--
-- Name: scim_upsert_user(text, text, text, boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.scim_upsert_user(token_hash text, user_name text, external_id text, active boolean) RETURNS uuid
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.scim_connection(token_hash);
  found_id uuid;
begin
  if tenant is null then
    raise exception 'token SCIM inválido' using errcode = 'DR106';
  end if;
  insert into soren.sso_scim_users (tenant_id, user_name, external_id, active)
  values (tenant, lower(btrim(scim_upsert_user.user_name)), scim_upsert_user.external_id, scim_upsert_user.active)
  on conflict on constraint sso_scim_users_tenant_id_user_name_key do update
  set external_id = coalesce(excluded.external_id, soren.sso_scim_users.external_id), active = excluded.active
  returning id into found_id;
  if not scim_upsert_user.active then
    perform soren.scim_revoke(tenant, lower(btrim(scim_upsert_user.user_name)));
  end if;
  return found_id;
end;
$$;


--
-- Name: scim_user_count(text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.scim_user_count(token_hash text, filter_name text) RETURNS bigint
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.scim_connection(token_hash);
begin
  if tenant is null then
    raise exception 'token SCIM inválido' using errcode = 'DR106';
  end if;
  return (
    select count(*) from soren.sso_scim_users s
    where s.tenant_id = tenant
      and (scim_user_count.filter_name is null or s.user_name = lower(scim_user_count.filter_name)));
end;
$$;


--
-- Name: scim_users(text, text, uuid, integer, integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.scim_users(token_hash text, filter_name text, target uuid, page_offset integer, page_size integer) RETURNS TABLE(id uuid, user_name text, external_id text, active boolean, created_at timestamp with time zone, updated_at timestamp with time zone)
    LANGUAGE plpgsql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.scim_connection(token_hash);
begin
  if tenant is null then
    raise exception 'token SCIM inválido' using errcode = 'DR106';
  end if;
  return query
  select s.id, s.user_name, s.external_id, s.active, s.created_at, s.updated_at
  from soren.sso_scim_users s
  where s.tenant_id = tenant
    and (scim_users.filter_name is null or s.user_name = lower(scim_users.filter_name))
    and (scim_users.target is null or s.id = scim_users.target)
  order by s.created_at, s.id
  offset greatest(page_offset, 0) limit least(greatest(page_size, 0), 200);
end;
$$;


--
-- Name: servicenow_hook(text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.servicenow_hook(token_hash text, number text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  found soren.itsm_connections;
  wanted jsonb;
begin
  select * into found from soren.itsm_connections c
  where c.hook_token_hash = servicenow_hook.token_hash and c.provider = 'servicenow'
    and c.status = 'active' and c.sync_status;
  if found.id is null then
    return false;
  end if;
  wanted := jsonb_build_object('connection_id', found.id, 'provider', 'servicenow',
    'issue_key', case when servicenow_hook.number ~ '^[A-Z]{2,8}[0-9]{7,12}$'
      then servicenow_hook.number end);
  if not exists (
    select 1 from soren.outbox_messages o
    where o.published_at is null and o.tenant_id = found.tenant_id and o.topic = 'itsm.sync'
      and o.payload = wanted
  ) then
    insert into soren.outbox_messages (tenant_id, topic, payload)
    values (found.tenant_id, 'itsm.sync', wanted);
  end if;
  return true;
end;
$_$;


--
-- Name: set_ai_profile(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_ai_profile(profile text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  role text := soren.require_manager();
  previous text;
begin
  if role <> 'owner' then
    raise insufficient_privilege using message = 'exige o Owner com MFA';
  end if;
  if profile not in ('standard', 'br_region') then
    raise exception 'o perfil dedicado é contratado com a plataforma' using errcode = 'DR090';
  end if;
  select t.ai_profile into previous from soren.tenants t where t.id = tenant for update;
  if previous = profile then
    return;
  end if;
  update soren.tenants t set ai_profile = profile where t.id = tenant;
  perform soren.write_audit(tenant, 'org.ai_profile_changed', 'org', tenant::text,
    jsonb_build_object('ai_profile', previous), jsonb_build_object('ai_profile', profile));
end;
$$;


--
-- Name: set_auto_diagnosis(boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_auto_diagnosis(enabled boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  update soren.tenants t set auto_diagnose_critical = enabled where t.id = tenant;
  perform soren.record_audit(tenant, 'diagnosis.auto_changed', enabled::text);
end;
$$;


--
-- Name: set_dedicated_ai(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_dedicated_ai(tenant uuid, project text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  previous text;
begin
  select t.ai_profile into previous from soren.tenants t where t.id = tenant for update;
  if previous is null then
    raise no_data_found using message = 'Organização não encontrada';
  end if;
  update soren.tenants t set ai_profile = 'dedicated', ai_project = project where t.id = tenant;
  perform soren.write_audit(tenant, 'org.ai_profile_changed', 'org', tenant::text,
    jsonb_build_object('ai_profile', previous),
    jsonb_build_object('ai_profile', 'dedicated', 'ai_project', project));
end;
$$;


--
-- Name: set_export_policy(text[], text[]); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_export_policy(raw_log_roles text[], report_roles text[]) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.require_manager();
  update soren.tenants t set
    raw_log_download_roles = coalesce(raw_log_roles, t.raw_log_download_roles),
    report_download_roles = coalesce(report_roles, t.report_download_roles)
  where t.id = soren.current_tenant_id();
end;
$$;


--
-- Name: set_import_mapping(uuid, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_import_mapping(integration uuid, columns jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  item record;
begin
  -- Who imports (the Role read from the table, not the JWT).
  if tenant is null or not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'Papel não importa logs';
  end if;
  if not exists (
      select 1 from soren.integrations i
      where i.id = integration and i.tenant_id = tenant and i.archived_at is null) then
    raise no_data_found using message = 'Integração não encontrada';
  end if;
  if jsonb_typeof(columns) is distinct from 'object' then
    raise exception 'mapeamento: objeto campo → coluna' using errcode = '22023';
  end if;
  for item in select key, value from jsonb_each(columns) loop
    if item.key not in ('timestamp', 'severity', 'operation', 'execution_id', 'trace_id', 'message',
        'http_status', 'error_code') then
      raise exception 'campo fora do Contrato de evento: %', left(item.key, 40) using errcode = '22023';
    end if;
    if jsonb_typeof(item.value) <> 'string' or char_length(btrim(item.value #>> '{}')) not between 1 and 200 then
      raise exception 'coluna de % com 1 a 200 caracteres', item.key using errcode = '22023';
    end if;
  end loop;
  insert into soren.import_mappings (tenant_id, integration_id, columns, updated_by)
  values (tenant, integration, columns, auth.uid())
  on conflict (tenant_id, integration_id) do update
  set columns = excluded.columns, updated_by = excluded.updated_by;
end;
$$;


--
-- Name: set_llm_enabled(boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_llm_enabled(enabled boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  update soren.tenants t set llm_enabled = enabled where t.id = tenant;
end;
$$;


--
-- Name: set_local_ai(uuid, text, uuid, text, text, integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_local_ai(tenant uuid, transport text, agent uuid, endpoint_url text, model text, timeout_seconds integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  previous text;
begin
  select t.ai_profile into previous from soren.tenants t where t.id = tenant for update;
  if previous is null then
    raise no_data_found using message = 'Organização não encontrada';
  end if;
  insert into soren.local_ai_settings (tenant_id, transport, agent_id, endpoint_url, model, timeout_seconds)
  values (tenant, set_local_ai.transport, agent, set_local_ai.endpoint_url, set_local_ai.model,
    coalesce(set_local_ai.timeout_seconds, 120))
  on conflict (tenant_id) do update set transport = excluded.transport, agent_id = excluded.agent_id,
    endpoint_url = excluded.endpoint_url, model = excluded.model,
    timeout_seconds = excluded.timeout_seconds;
  update soren.tenants t set ai_profile = 'local' where t.id = tenant;
  perform soren.write_audit(tenant, 'org.ai_profile_changed', 'org', tenant::text,
    jsonb_build_object('ai_profile', previous),
    jsonb_build_object('ai_profile', 'local', 'transport', set_local_ai.transport));
end;
$$;


--
-- Name: set_require_mfa(boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_require_mfa(enabled boolean) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  saved boolean;
begin
  perform soren.require_manager();
  update soren.tenants t set require_mfa = enabled where t.id = soren.current_tenant_id()
  returning t.require_mfa into saved;
  return saved;
end;
$$;


--
-- Name: set_retention_policy(text, integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_retention_policy(data_class text, days integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  bounds record;
begin
  perform soren.require_manager();
  select * into bounds from soren.retention_bounds(set_retention_policy.data_class);
  if bounds.default_days is null then
    raise exception 'classe de dado inválida' using errcode = '22023';
  end if;
  if days < bounds.min_days or days > bounds.max_days then
    raise exception 'retenção fora dos limites (% a % dias)', bounds.min_days, bounds.max_days
      using errcode = 'DR040';
  end if;
  insert into soren.retention_policies (tenant_id, data_class, days, updated_by)
  values (tenant, set_retention_policy.data_class, days, auth.uid())
  on conflict on constraint retention_policies_tenant_id_data_class_key
  do update set days = excluded.days, updated_by = excluded.updated_by;
  -- Raw Logs already accepted now expire under the new policy (the pending upload, of 1 day,
  -- and the rejected one do not change).
  if set_retention_policy.data_class = 'raw_logs' then
    update soren.raw_log_objects r set expires_at = r.created_at + make_interval(days => days)
    where r.tenant_id = tenant and r.expires_at > r.created_at + interval '2 days';
  end if;
end;
$$;


--
-- Name: set_sanitization_rules(jsonb, boolean, boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_sanitization_rules(patterns jsonb, detect_ips boolean, allow_private_ips boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $_$
declare
  tenant uuid;
  previous jsonb;
  item record;
begin
  perform soren.require_manager();
  tenant := soren.current_tenant_id();
  if jsonb_typeof(patterns) is distinct from 'object' then
    raise exception 'padrões: objeto tipo → padrão' using errcode = '22023';
  end if;
  if (select count(*) from jsonb_object_keys(patterns)) > 20 then
    raise exception 'até 20 padrões' using errcode = '22023';
  end if;
  for item in select key, value from jsonb_each(patterns) loop
    if item.key !~ '^[a-z][a-z0-9_]{1,30}$' then
      raise exception 'tipo inválido: %', left(item.key, 40) using errcode = '22023';
    end if;
    if jsonb_typeof(item.value) <> 'string' or char_length(item.value #>> '{}') not between 1 and 200 then
      raise exception 'padrão de % com 1 a 200 caracteres', item.key using errcode = '22023';
    end if;
  end loop;

  select to_jsonb(r) - 'id' - 'tenant_id' - 'created_at' - 'updated_at' - 'updated_by' into previous
  from soren.sanitization_rules r where r.tenant_id = tenant;
  insert into soren.sanitization_rules (tenant_id, extra_patterns, detect_ips, allow_private_ips, updated_by)
  values (tenant, patterns, set_sanitization_rules.detect_ips, set_sanitization_rules.allow_private_ips, auth.uid())
  on conflict (tenant_id) do update
  set extra_patterns = excluded.extra_patterns, detect_ips = excluded.detect_ips,
    allow_private_ips = excluded.allow_private_ips, updated_by = excluded.updated_by;
  perform soren.write_audit(tenant, 'org.sanitization_rules_changed', 'org', tenant::text, previous,
    jsonb_build_object('extra_patterns', patterns, 'detect_ips', set_sanitization_rules.detect_ips,
      'allow_private_ips', set_sanitization_rules.allow_private_ips));
end;
$_$;


--
-- Name: set_scim_token(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_scim_token(token_hash text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.require_sso_owner();
begin
  update soren.sso_connections c set scim_token_hash = set_scim_token.token_hash where c.tenant_id = tenant;
  if not found then
    raise exception 'configure o SSO antes' using errcode = 'DR102';
  end if;
  perform soren.record_audit(tenant, 'sso.scim_token_rotated', tenant::text);
end;
$$;


--
-- Name: set_sso_groups(jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_sso_groups(mapping jsonb) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.require_sso_owner();
begin
  if jsonb_typeof(mapping) <> 'object' then
    raise exception 'mapeamento inválido' using errcode = '22023';
  end if;
  delete from soren.sso_group_roles g where g.tenant_id = tenant;
  insert into soren.sso_group_roles (tenant_id, group_name, role)
  select tenant, btrim(m.key), m.value #>> '{}' from jsonb_each(mapping) m;
  perform soren.record_audit(tenant, 'sso.groups_changed', tenant::text);
end;
$$;


--
-- Name: set_sso_provider(uuid, uuid, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_sso_provider(connection uuid, provider uuid, status text, error text) RETURNS boolean
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  update soren.sso_connections c
  set provider_id = coalesce(set_sso_provider.provider, c.provider_id), status = set_sso_provider.status,
    last_error = left(set_sso_provider.error, 500)
  where c.id = connection;
  -- False: the Owner turned the SSO off while the platform was recording. The caller removes the provider.
  return found;
end;
$$;


--
-- Name: set_updated_at(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_updated_at() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  new.updated_at := now();
  return new;
end;
$$;


--
-- Name: set_usage(uuid, text, bigint); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.set_usage(tenant uuid, resource text, value bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  before bigint := soren.current_usage(tenant, resource);
begin
  insert into soren.usage_records as u (tenant_id, resource, period_start, quantity)
  values (tenant, set_usage.resource, soren.usage_period(set_usage.resource), greatest(value, 0))
  on conflict on constraint usage_records_tenant_id_resource_period_start_key
  do update set quantity = excluded.quantity;
  perform soren.usage_thresholds(tenant, resource, before, greatest(value, 0));
end;
$$;


--
-- Name: sso_discover(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.sso_discover(email text) RETURNS TABLE(domain text, required boolean)
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select d.domain, c.require_sso
  from soren.sso_domains d
  join soren.sso_connections c on c.tenant_id = d.tenant_id and c.status = 'active'
  where d.verified_at is not null and d.domain = lower(split_part(sso_discover.email, '@', 2))
$$;


--
-- Name: sso_provision(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.sso_provision() RETURNS TABLE(tenant_id uuid, role text)
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  me uuid := auth.uid();
  idp uuid;
  found_connection soren.sso_connections;
  email text;
  groups jsonb;
  chosen text;
  existing text;
  has_mapping boolean;
begin
  select (a ->> 'provider')::uuid into idp
  from jsonb_array_elements(coalesce(auth.jwt() -> 'amr', '[]')) a
  where a ->> 'method' like 'sso%' and a ->> 'provider' is not null
  limit 1;
  if me is null or idp is null then
    raise exception 'entre pelo SSO antes' using errcode = 'DR103';
  end if;
  select * into found_connection from soren.sso_connections c
  where c.provider_id = idp and c.status = 'active';
  if found_connection.id is null then
    raise exception 'SSO não ativo' using errcode = 'DR103';
  end if;
  select lower(u.email) into email from auth.users u where u.id = me;
  if exists (select 1 from soren.sso_scim_users s
      where s.tenant_id = found_connection.tenant_id and s.user_name = email and not s.active) then
    raise exception 'desativado no IdP' using errcode = 'DR104';
  end if;
  -- The groups come from the provider identity, which only Auth writes on IdP sign-in. The
  -- `raw_user_meta_data` stays out: the User writes in it themselves (`auth.updateUser`).
  select coalesce(
      (select i.identity_data -> 'custom_claims' -> 'groups' from auth.identities i
        where i.user_id = me and i.provider = 'sso:' || idp::text limit 1),
      '[]'::jsonb)
  into groups;
  if jsonb_typeof(groups) = 'string' then
    groups := jsonb_build_array(groups);
  end if;
  select m.role into existing from soren.memberships m
  where m.tenant_id = found_connection.tenant_id and m.user_id = me;
  has_mapping := exists (
    select 1 from soren.sso_group_roles g where g.tenant_id = found_connection.tenant_id);
  if not has_mapping and existing is not null then
    -- With no group mapped the IdP does not rule the Roles: what was set on screen stays.
    chosen := existing;
  else
    select g.role into chosen
    from soren.sso_group_roles g
    where g.tenant_id = found_connection.tenant_id
      and jsonb_typeof(groups) = 'array' and groups ? g.group_name
    order by soren.sso_rank(g.role) desc limit 1;
    chosen := coalesce(chosen, found_connection.default_role);
  end if;
  if chosen is null then
    -- Gone from the mapped groups: loses the membership (the Owner, set on screen, stays).
    -- No exception here: it would undo the removal. The caller reads "no rows" as no access.
    delete from soren.memberships m
    where m.tenant_id = found_connection.tenant_id and m.user_id = me and m.role <> 'owner';
    return query
    select m.tenant_id, m.role from soren.memberships m
    where m.tenant_id = found_connection.tenant_id and m.user_id = me;
    return;
  end if;
  if existing is null then
    -- New people take a seat: the plan quota trigger applies here (DR051).
    insert into public.organization_members (org_id, user_id, role)
    values (found_connection.tenant_id, me, 'member') on conflict do nothing;
    insert into soren.memberships (tenant_id, user_id, role)
    values (found_connection.tenant_id, me, chosen);
  elsif existing not in ('owner', chosen) then
    -- `update`, not `insert ... on conflict`: the latter would fire the quota trigger for
    -- whoever already has a seat, and no one would join with the Organization at the limit.
    update soren.memberships m set role = chosen
    where m.tenant_id = found_connection.tenant_id and m.user_id = me;
  end if;
  insert into soren.user_active_tenant (user_id, tenant_id)
  values (me, found_connection.tenant_id)
  on conflict on constraint user_active_tenant_pkey do update set tenant_id = excluded.tenant_id;
  return query
  select m.tenant_id, m.role from soren.memberships m
  where m.tenant_id = found_connection.tenant_id and m.user_id = me;
end;
$$;


--
-- Name: sso_rank(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.sso_rank(role text) RETURNS integer
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$
  select case role when 'admin' then 3 when 'analyst' then 2 when 'viewer' then 1 else 0 end
$$;


--
-- Name: sso_scim_enabled(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.sso_scim_enabled() RETURNS boolean
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select exists (
    select 1 from soren.sso_connections c
    where c.tenant_id = soren.current_tenant_id() and c.scim_token_hash is not null)
$$;


--
-- Name: start_itsm_oauth(text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.start_itsm_oauth(state_hash text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.require_manager();
  insert into soren.itsm_oauth_states (tenant_id, user_id, state_hash)
  values (soren.current_tenant_id(), auth.uid(), start_itsm_oauth.state_hash);
end;
$$;


--
-- Name: diagnosis_feedback; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.diagnosis_feedback (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    diagnosis_id uuid NOT NULL,
    reviewer_id uuid,
    verdict text NOT NULL,
    correct_category text,
    correct_cause text,
    responsible_system text,
    comment text,
    time_to_review_s integer,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT diagnosis_feedback_check CHECK (((verdict <> 'corrected'::text) OR (correct_category IS NOT NULL) OR (correct_cause IS NOT NULL))),
    CONSTRAINT diagnosis_feedback_comment_check CHECK ((char_length(comment) <= 2000)),
    CONSTRAINT diagnosis_feedback_correct_category_check CHECK ((correct_category ~ '^[A-Z][A-Z0-9_]{2,59}$'::text)),
    CONSTRAINT diagnosis_feedback_correct_cause_check CHECK (((char_length(btrim(correct_cause)) >= 1) AND (char_length(btrim(correct_cause)) <= 2000))),
    CONSTRAINT diagnosis_feedback_responsible_system_check CHECK ((responsible_system = ANY (ARRAY['sap'::text, 'salesforce'::text, 'gcp'::text, 'other'::text]))),
    CONSTRAINT diagnosis_feedback_time_to_review_s_check CHECK ((time_to_review_s >= 0)),
    CONSTRAINT diagnosis_feedback_verdict_check CHECK ((verdict = ANY (ARRAY['accepted'::text, 'corrected'::text, 'rejected'::text])))
);


--
-- Name: TABLE diagnosis_feedback; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.diagnosis_feedback IS 'Revisão humana de uma versão do Diagnóstico.';


--
-- Name: submit_diagnosis_feedback(uuid, text, text, text, text, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.submit_diagnosis_feedback(target uuid, verdict text, correct_category text, correct_cause text, responsible_system text, comment text) RETURNS soren.diagnosis_feedback
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  current soren.diagnoses;
  created soren.diagnosis_feedback;
  category text := nullif(btrim(submit_diagnosis_feedback.correct_category), '');
  cause text := nullif(btrim(submit_diagnosis_feedback.correct_cause), '');
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  select * into current from soren.diagnoses d where d.tenant_id = tenant and d.id = target for update;
  if current.id is null then
    raise no_data_found using message = 'Diagnóstico não encontrado';
  end if;
  if current.status not in ('published', 'inconclusive', 'failed_llm') then
    raise exception 'Diagnóstico ainda não publicado' using errcode = 'DR021';
  end if;
  -- Only the newest published version: reviewing a superseded one skews the pilot metrics.
  if exists (
    select 1 from soren.diagnoses d
    where d.tenant_id = tenant and d.incident_id = current.incident_id
      and d.version > current.version and d.status in ('published', 'inconclusive', 'failed_llm')
  ) then
    raise exception 'Versão superada' using errcode = 'DR024';
  end if;
  if submit_diagnosis_feedback.verdict = 'corrected' and category is null and cause is null then
    raise exception 'Corrigir exige a categoria ou a causa certa' using errcode = 'DR025';
  end if;
  begin
    insert into soren.diagnosis_feedback (tenant_id, diagnosis_id, reviewer_id, verdict,
      correct_category, correct_cause, responsible_system, comment, time_to_review_s)
    values (tenant, target, auth.uid(), submit_diagnosis_feedback.verdict, category, cause,
      submit_diagnosis_feedback.responsible_system,
      nullif(btrim(submit_diagnosis_feedback.comment), ''),
      greatest(0, extract(epoch from now() - coalesce(current.published_at, now()))::int))
    returning * into created;
  exception when unique_violation then
    raise exception 'Versão já revisada por este Usuário' using errcode = 'DR026';
  end;
  if submit_diagnosis_feedback.verdict in ('accepted', 'corrected') then
    update soren.diagnoses d set requires_human_review = false where d.id = target;
  end if;
  -- Who (actor_id), the verdict and the version.
  insert into soren.audit_logs (tenant_id, actor_type, actor_id, action, resource_type, resource_id, after)
  values (tenant, 'user', auth.uid(), 'diagnosis.reviewed', 'diagnosis', target::text,
    jsonb_build_object('verdict', submit_diagnosis_feedback.verdict, 'version', current.version,
      'incident_id', current.incident_id));
  return created;
end;
$$;


--
-- Name: switch_organization(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.switch_organization(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  user_id uuid := auth.uid();
begin
  if not exists (
    select 1 from soren.memberships m
    join soren.tenants t on t.id = m.tenant_id
    where m.tenant_id = target and m.user_id = auth.uid() and t.status = 'active'
  ) then
    raise insufficient_privilege using message = 'sem Vínculo com a Organização';
  end if;
  insert into soren.user_active_tenant (user_id, tenant_id) values (user_id, target)
  on conflict on constraint user_active_tenant_pkey do update set tenant_id = excluded.tenant_id;
  perform soren.write_audit(target, 'org.switched', 'org', target::text, null, null);
end;
$$;


--
-- Name: sync_ai_profile(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.sync_ai_profile() RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
begin
  if tg_op = 'INSERT' and new.ai_profile = 'standard' and new.llm_provider = 'vertex' then
    new.ai_profile := 'br_region';
  elsif tg_op = 'UPDATE' and new.ai_profile is not distinct from old.ai_profile
      and new.llm_provider is distinct from old.llm_provider then
    new.ai_profile := case new.llm_provider
      when 'anthropic' then 'standard' when 'vertex' then 'br_region'
      when 'vertex_dedicated' then 'dedicated' when 'local' then 'local'
      else new.ai_profile end;
  elsif tg_op = 'INSERT' or new.ai_profile is distinct from old.ai_profile then
    new.llm_provider := case new.ai_profile
      when 'standard' then case when tg_op = 'UPDATE' or new.llm_provider in ('vertex', 'vertex_dedicated', 'local')
        then 'anthropic' else new.llm_provider end
      when 'br_region' then 'vertex' when 'dedicated' then 'vertex_dedicated' else 'local' end;
  end if;
  if new.ai_profile <> 'dedicated' then
    new.ai_project := null;
  end if;
  return new;
end;
$$;


--
-- Name: tenant_access(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.tenant_access(tenant uuid) RETURNS text
    LANGUAGE sql STABLE SECURITY DEFINER
    SET search_path TO ''
    AS $$
  select case
    when not exists (
      select 1 from soren.memberships m where m.tenant_id = tenant and m.user_id = auth.uid()
    ) then 'no_membership'
    when soren.current_aal() is distinct from 'aal2' and exists (
      select 1 from soren.tenants t where t.id = tenant and t.require_mfa
    ) then 'mfa_required'
  end
$$;


--
-- Name: update_agent_config(uuid, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.update_agent_config(target uuid, config jsonb) RETURNS integer
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  next_version integer;
begin
  perform soren.require_manager();
  update soren.agents a set config = update_agent_config.config, config_version = a.config_version + 1
  where a.tenant_id = tenant and a.id = target and a.status <> 'revoked'
  returning a.config_version into next_version;
  if next_version is null then
    raise no_data_found using message = 'Agente não encontrado';
  end if;
  perform soren.write_audit(tenant, 'agent.config_updated', 'agent', target::text, null,
    jsonb_build_object('config_version', next_version));
  return next_version;
end;
$$;


--
-- Name: update_connector(uuid, text, jsonb, integer); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.update_connector(target uuid, name text, config jsonb, sync_interval_seconds integer) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  connector_row soren.connectors := soren.managed_connector(target);
begin
  update soren.connectors c
  set name = coalesce(update_connector.name, c.name),
      config = coalesce(update_connector.config, c.config),
      sync_interval_seconds = coalesce(update_connector.sync_interval_seconds, c.sync_interval_seconds),
      -- New config: the next collection starts over from zero (deduplication covers repeats).
      checkpoint = case when update_connector.config is null then c.checkpoint end,
      config_version = c.config_version + case when update_connector.config is null then 0 else 1 end
  where c.id = connector_row.id;
  perform soren.record_audit(connector_row.tenant_id, 'connector.update', target::text);
end;
$$;


--
-- Name: update_incident(uuid, text, text, uuid, boolean, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.update_incident(target uuid, new_status text, new_severity text, new_assignee uuid, set_assignee boolean, note text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
  current_row soren.incidents;
begin
  if not soren.has_member_role('owner', 'admin', 'analyst') then
    raise insufficient_privilege using message = 'exige Analyst ou acima';
  end if;
  select * into current_row from soren.incidents i
  where i.tenant_id = tenant and i.id = target for update;
  if not found then
    raise no_data_found using message = 'Incidente não encontrado';
  end if;
  if set_assignee and new_assignee is not null and not exists (
    select 1 from soren.memberships m where m.tenant_id = tenant and m.user_id = new_assignee
  ) then
    raise exception 'responsável não é membro da Organização' using errcode = 'DR011';
  end if;

  update soren.incidents i set
    status = coalesce(new_status, i.status),
    severity = coalesce(new_severity, i.severity),
    assignee_id = case when set_assignee then new_assignee else i.assignee_id end,
    resolution_note = case when new_status = 'resolved' then note else i.resolution_note end
  where i.id = current_row.id;

  if new_status is not null and new_status <> current_row.status then
    insert into soren.incident_history (tenant_id, incident_id, actor_id, action, from_value, to_value, note)
    values (tenant, target, auth.uid(), 'status', current_row.status, new_status, note);
  end if;
  if new_severity is not null and new_severity <> current_row.severity then
    insert into soren.incident_history (tenant_id, incident_id, actor_id, action, from_value, to_value)
    values (tenant, target, auth.uid(), 'severity', current_row.severity, new_severity);
  end if;
  if set_assignee and new_assignee is distinct from current_row.assignee_id then
    insert into soren.incident_history (tenant_id, incident_id, actor_id, action, from_value, to_value)
    values (tenant, target, auth.uid(), 'assignee', current_row.assignee_id::text, new_assignee::text);
  end if;
  perform soren.record_audit(tenant, 'incident.update', target::text);
end;
$$;


--
-- Name: update_member_role(uuid, text); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.update_member_role(target uuid, role text) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  actor_role text := soren.require_manager();
  membership soren.memberships := soren.locked_target(target, actor_role);
begin
  if update_member_role.role = 'owner' and actor_role <> 'owner' then
    raise insufficient_privilege using message = 'só Owner promove a Owner';
  end if;
  if update_member_role.role <> 'owner' then
    perform soren.require_other_owner(membership);
  end if;
  update soren.memberships m set role = update_member_role.role where m.id = target;
end;
$$;


--
-- Name: update_webhook(uuid, text, text[], boolean); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.update_webhook(target uuid, url text, events text[], enabled boolean) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.current_tenant_id();
begin
  perform soren.require_manager();
  update soren.webhooks w set
    url = coalesce(update_webhook.url, w.url),
    events = coalesce(update_webhook.events, w.events),
    enabled = coalesce(update_webhook.enabled, w.enabled),
    -- Turning it back on resets the failures and the switch-off reason.
    failure_count = case when update_webhook.enabled then 0 else w.failure_count end,
    disabled_reason = case when update_webhook.enabled then null else w.disabled_reason end
  where w.id = target and w.tenant_id = tenant;
  if not found then
    raise no_data_found using message = 'Webhook não encontrado';
  end if;
  perform soren.record_audit(tenant, 'webhook.update', target::text);
end;
$$;


--
-- Name: usage_period(text, timestamp with time zone); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.usage_period(resource text, at timestamp with time zone DEFAULT now()) RETURNS date
    LANGUAGE sql STABLE
    SET search_path TO ''
    AS $$
  select case when resource = 'storage_bytes' then date '1970-01-01'
    else date_trunc('month', at at time zone 'UTC')::date end
$$;


--
-- Name: usage_thresholds(uuid, text, bigint, bigint); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.usage_thresholds(tenant uuid, resource text, before bigint, after bigint) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  quota bigint := soren.plan_limit(tenant, resource);
  threshold integer;
begin
  if quota is null then
    return;
  end if;
  foreach threshold in array array[80, 100] loop
    if after * 100 >= quota * threshold and before * 100 < quota * threshold then
      insert into soren.usage_alerts (tenant_id, resource, period_start, threshold)
      values (tenant, usage_thresholds.resource, soren.usage_period(usage_thresholds.resource), threshold)
      on conflict do nothing;
      if found then
        insert into soren.outbox_messages (tenant_id, topic, payload)
        values (tenant, 'usage.threshold', jsonb_build_object(
          'tenant_id', tenant, 'resource', usage_thresholds.resource, 'threshold', threshold,
          'used', after, 'limit', quota));
      end if;
    end if;
  end loop;
end;
$$;


--
-- Name: utc_hour(timestamp with time zone); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.utc_hour(moment timestamp with time zone) RETURNS timestamp with time zone
    LANGUAGE sql IMMUTABLE
    SET search_path TO ''
    AS $$ select date_trunc('hour', moment, 'UTC') $$;


--
-- Name: verify_sso_domain(uuid); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.verify_sso_domain(target uuid) RETURNS void
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.require_sso_owner();
begin
  if not exists (select 1 from soren.sso_domains d where d.id = target and d.tenant_id = tenant) then
    raise no_data_found using message = 'domínio não encontrado';
  end if;
  -- The DNS query belongs to the platform (worker): the Organization does not claim its own domain.
  insert into soren.outbox_messages (tenant_id, topic, payload)
  values (tenant, 'sso.domain', jsonb_build_object('domain_id', target));
end;
$$;


--
-- Name: webhook_from_diagnosis(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.webhook_from_diagnosis() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  if new.status in ('published', 'inconclusive', 'failed_llm')
      and old.status is distinct from new.status then
    perform soren.queue_webhooks(new.tenant_id, 'diagnosis.published',
      jsonb_build_object('diagnosis_id', new.id, 'incident_id', new.incident_id,
        'diagnosis', soren.diagnosis_snapshot(new.id)));
  end if;
  return new;
end;
$$;


--
-- Name: webhook_from_incident(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.webhook_from_incident() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
declare
  subject jsonb := jsonb_build_object('incident_id', new.id, 'incident', soren.incident_snapshot(new));
begin
  if tg_op = 'INSERT' then
    perform soren.queue_webhooks(new.tenant_id, 'incident.opened', subject);
  elsif new.status = 'resolved' and old.status is distinct from 'resolved' then
    perform soren.queue_webhooks(new.tenant_id, 'incident.resolved', subject);
  elsif (new.status, new.severity, new.assignee_id, new.title)
      is distinct from (old.status, old.severity, old.assignee_id, old.title) then
    perform soren.queue_webhooks(new.tenant_id, 'incident.updated', subject);
  end if;
  return new;
end;
$$;


--
-- Name: webhook_from_review(); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.webhook_from_review() RETURNS trigger
    LANGUAGE plpgsql SECURITY DEFINER
    SET search_path TO ''
    AS $$
begin
  perform soren.queue_webhooks(new.tenant_id, 'diagnosis.reviewed',
    jsonb_build_object('diagnosis_id', new.diagnosis_id, 'feedback_id', new.id,
      'diagnosis', soren.diagnosis_snapshot(new.diagnosis_id),
      'review', jsonb_build_object('verdict', new.verdict)));
  return new;
end;
$$;


--
-- Name: write_audit(uuid, text, text, text, jsonb, jsonb); Type: FUNCTION; Schema: soren; Owner: -
--

CREATE FUNCTION soren.write_audit(tenant uuid, action text, resource_type text, resource_id text, before jsonb, after jsonb) RETURNS void
    LANGUAGE sql SECURITY DEFINER
    SET search_path TO ''
    AS $$
  insert into soren.audit_logs (tenant_id, actor_type, actor_id, action, resource_type, resource_id,
    before, after)
  values (
    tenant,
    case
      when auth.uid() is not null then 'user'
      when current_setting('role', true) = 'service_role' then 'worker'
      else 'system'
    end,
    auth.uid(), action, resource_type, resource_id, before, after
  )
$$;


--
-- Name: agents(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.agents() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', a.id, 'integration_id', a.integration_id, 'name', a.name, 'status', a.status,
      'config', a.config, 'config_version', a.config_version,
      'cert_fingerprint', a.cert_fingerprint, 'version', a.version,
      'last_seen_at', a.last_seen_at, 'registered_at', a.registered_at,
      'revoked_at', a.revoked_at, 'registration_expires_at', a.registration_expires_at,
      'created_at', a.created_at
    ) order by a.created_at desc)
    from soren.agents a
  ), '[]'::jsonb);
end;
$$;


--
-- Name: alerts(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.alerts() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return jsonb_build_object(
    'rules', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', r.id, 'name', r.name, 'enabled', r.enabled, 'conditions', r.conditions,
        'channels', r.channels, 'quiet_hours', r.quiet_hours,
        'created_at', r.created_at, 'updated_at', r.updated_at
      ) order by r.name)
      from soren.alert_rules r
    ), '[]'::jsonb),
    -- The Slack and Teams webhook lives in the Vault; `config` does not carry it.
    'channels', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'type', c.type, 'name', c.name, 'config', c.config, 'created_at', c.created_at
      ) order by c.name)
      from soren.notification_channels c
    ), '[]'::jsonb),
    'subscriptions', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', s.id, 'endpoint', s.endpoint, 'user_agent', s.user_agent,
        'last_success_at', s.last_success_at, 'created_at', s.created_at
      ) order by s.created_at)
      from soren.push_subscriptions s
    ), '[]'::jsonb),
    'preferences', jsonb_build_object(
      'quiet_hours', (select p.quiet_hours from soren.alert_preferences p limit 1)
    )
  );
end;
$$;


--
-- Name: connector(uuid); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.connector(target uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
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
          select s.records from soren.connector_syncs s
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
          from soren.connector_syncs s
          where s.tenant_id = c.tenant_id and s.connector_id = c.id
          order by s.started_at desc limit 50
        ) s
      ), '[]'::jsonb)
    )
    from soren.connectors c where c.id = target
  );
end;
$$;


--
-- Name: connectors(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.connectors() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', c.id, 'integration_id', c.integration_id, 'provider', c.provider, 'name', c.name,
      'config', c.config, 'status', c.status, 'paused_reason', c.paused_reason,
      'consecutive_failures', c.consecutive_failures,
      'sync_interval_seconds', c.sync_interval_seconds, 'checkpoint', c.checkpoint,
      'last_sync_at', c.last_sync_at, 'last_error', c.last_error,
      'next_run_at', c.next_run_at, 'created_at', c.created_at,
      'last_sync_records', (
        select s.records from soren.connector_syncs s
        where s.tenant_id = c.tenant_id and s.connector_id = c.id and s.finished_at is not null
        order by s.started_at desc limit 1
      )
    ) order by c.created_at desc)
    from soren.connectors c
  ), '[]'::jsonb);
end;
$$;


--
-- Name: correlation_mappings(uuid); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.correlation_mappings(integration uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  if not exists (select 1 from soren.integrations i where i.id = correlation_mappings.integration) then
    return null;
  end if;
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', m.id, 'integration_id', m.integration_id, 'name', m.name, 'keys', m.keys,
      'window_minutes', m.window_minutes, 'reconcile', m.reconcile, 'lookup', m.lookup,
      'created_at', m.created_at, 'updated_at', m.updated_at
    ) order by m.name)
    from soren.correlation_mappings m
    where m.integration_id = correlation_mappings.integration
  ), '[]'::jsonb);
end;
$$;


--
-- Name: dashboard(text, text, uuid); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.dashboard(period text DEFAULT '24h'::text, environment text DEFAULT NULL::text, integration uuid DEFAULT NULL::uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  tenant uuid := soren.read_tenant();
  span interval;
  bucket text;
  step interval;
  until_at timestamptz := now();
  start_at timestamptz;
  previous_at timestamptz;
  totals record;
  mttr record;
  rate numeric;
  before_rate numeric;
  baseline integer;
begin
  span := case period when '24h' then interval '24 hours' when '7d' then interval '7 days'
    when '30d' then interval '30 days' end;
  if span is null then
    raise invalid_parameter_value using message = 'período inválido';
  end if;
  bucket := case when period = '24h' then 'hour' else 'day' end;
  step := case when bucket = 'hour' then interval '1 hour' else interval '1 day' end;
  start_at := until_at - span;
  previous_at := until_at - 2 * span;

  select
    coalesce(sum(s.total) filter (where s.hour >= start_at), 0)::int as total,
    coalesce(sum(s.failed) filter (where s.hour >= start_at), 0)::int as failed,
    coalesce(sum(s.total) filter (where s.hour < start_at), 0)::int as before_total,
    coalesce(sum(s.failed) filter (where s.hour < start_at), 0)::int as before_failed
  into totals
  from soren.execution_stats_hourly s
  join soren.integrations i on i.tenant_id = s.tenant_id and i.id = s.integration_id
  where s.hour >= previous_at and s.hour < until_at
    and (dashboard.environment is null or i.environment = dashboard.environment)
    and (dashboard.integration is null or i.id = dashboard.integration);

  select
    round((avg(extract(epoch from (n.resolved_at - n.first_seen_at)) / 60)
      filter (where n.resolved_at >= start_at))::numeric, 1) as current_value,
    round((avg(extract(epoch from (n.resolved_at - n.first_seen_at)) / 60)
      filter (where n.resolved_at < start_at))::numeric, 1) as before_value
  into mttr
  from soren.incidents n
  join soren.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
  where n.status = 'resolved' and n.resolved_at >= previous_at and n.resolved_at < until_at
    and (dashboard.environment is null or i.environment = dashboard.environment)
    and (dashboard.integration is null or i.id = dashboard.integration);

  rate := case when totals.total > 0 then totals.failed::numeric / totals.total end;
  before_rate := case when totals.before_total > 0
    then totals.before_failed::numeric / totals.before_total end;
  select t.mttr_baseline_minutes into baseline from soren.tenants t where t.id = tenant;

  return jsonb_build_object(
    'period', period,
    'bucket', bucket,
    'executions', jsonb_build_object('value', totals.total, 'previous', totals.before_total,
      'change', soren.read_change(totals.total, totals.before_total)),
    'error_rate', jsonb_build_object('value', rate, 'previous', before_rate,
      'change', soren.read_change(rate, before_rate)),
    'mttr_minutes', jsonb_build_object('value', mttr.current_value, 'previous', mttr.before_value,
      'change', soren.read_change(mttr.current_value, mttr.before_value)),
    'open_incidents', (
      select count(*)::int from soren.incidents n
      join soren.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
      where n.status in ('open', 'investigating')
        and (dashboard.environment is null or i.environment = dashboard.environment)
        and (dashboard.integration is null or i.id = dashboard.integration)
    ),
    'mttr_baseline_minutes', baseline,
    'mttr_vs_baseline', soren.read_change(mttr.current_value, baseline),
    -- Full series, in UTC: an interval with no failure shows as zero, it does not vanish.
    'failures', coalesce((
      with series as (
        select generate_series(
          date_trunc(bucket, start_at, 'UTC'), date_trunc(bucket, until_at, 'UTC'), step
        ) as start
      ),
      sums as (
        select date_trunc(bucket, s.hour, 'UTC') as start, sum(s.total)::int as total,
          sum(s.failed)::int as failed
        from soren.execution_stats_hourly s
        join soren.integrations i on i.tenant_id = s.tenant_id and i.id = s.integration_id
        where s.hour >= start_at and s.hour < until_at
          and (dashboard.environment is null or i.environment = dashboard.environment)
          and (dashboard.integration is null or i.id = dashboard.integration)
        group by 1
      )
      select jsonb_agg(jsonb_build_object('start', series.start, 'total', coalesce(sums.total, 0),
        'failed', coalesce(sums.failed, 0)) order by series.start)
      from series left join sums using (start)
    ), '[]'::jsonb),
    'failures_by_category', coalesce((
      select jsonb_agg(jsonb_build_object('category', c.category, 'count', c.count)
        order by c.count desc, c.category)
      from (
        select k.key as category, sum(k.value::int)::int as count
        from soren.execution_stats_hourly s
        join soren.integrations i on i.tenant_id = s.tenant_id and i.id = s.integration_id
        cross join lateral jsonb_each_text(s.by_category) k
        where s.hour >= start_at and s.hour < until_at
          and (dashboard.environment is null or i.environment = dashboard.environment)
          and (dashboard.integration is null or i.id = dashboard.integration)
        group by k.key
      ) c
    ), '[]'::jsonb),
    'critical_incident', (
      select soren.read_incident(n, i) from soren.incidents n
      join soren.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
      where n.status in ('open', 'investigating') and n.severity = 'critical'
        and (dashboard.environment is null or i.environment = dashboard.environment)
        and (dashboard.integration is null or i.id = dashboard.integration)
      order by n.last_seen_at desc limit 1
    ),
    'recent_incidents', coalesce((
      select jsonb_agg(soren.read_incident(r.n, r.i) order by (r.n).last_seen_at desc)
      from (
        select n, i from soren.incidents n
        join soren.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
        where (dashboard.environment is null or i.environment = dashboard.environment)
          and (dashboard.integration is null or i.id = dashboard.integration)
        order by n.last_seen_at desc limit 5
      ) r
    ), '[]'::jsonb)
  );
end;
$$;


--
-- Name: event(uuid, timestamp with time zone); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.event(target uuid, at timestamp with time zone DEFAULT NULL::timestamp with time zone) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    SET plan_cache_mode TO 'force_custom_plan'
    AS $$
begin
  perform soren.read_tenant();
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
    from soren.events e
    left join soren.raw_log_objects r on r.tenant_id = e.tenant_id and r.id = e.raw_log_object_id
    left join soren.imports imp on imp.tenant_id = r.tenant_id and imp.raw_log_object_id = r.id
    where e.id = target
      and (event.at is null or e.timestamp between event.at - interval '1 second' and event.at + interval '1 second')
    limit 1
  );
end;
$$;


--
-- Name: execution(uuid); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.execution(target uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  x soren.executions;
  summary jsonb;
  rules jsonb;
begin
  perform soren.read_tenant();
  select e.* into x from soren.executions e
  where e.id = coalesce((select m.merged_into from soren.executions m where m.id = target), target);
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
  from soren.integrations i
  left join soren.incident_executions ie on ie.tenant_id = x.tenant_id and ie.execution_id = x.id
  left join soren.incidents inc on inc.tenant_id = ie.tenant_id and inc.id = ie.incident_id
  where i.tenant_id = x.tenant_id and i.id = x.integration_id
  limit 1;

  select coalesce(jsonb_agg(jsonb_build_object(
    'rule_code', h.rule_code, 'rule_version', h.rule_version, 'category', h.category,
    'description', h.description, 'matched_event_ids', to_jsonb(h.matched_event_ids)
  ) order by h.rule_code), '[]'::jsonb) into rules
  from (
    select distinct on (m.rule_code) m.rule_code, m.rule_version, d.category, d.description,
      m.matched_event_ids::text[] as matched_event_ids
    from soren.rule_matches m
    join soren.rule_definitions d on d.code = m.rule_code and d.version = m.rule_version
    where m.tenant_id = x.tenant_id and m.execution_id = x.id
    order by m.rule_code, m.created_at desc
  ) h;

  return summary || jsonb_build_object(
    'rules', rules,
    -- The Execution interval takes Postgres only to its partitions.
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
      from soren.events e
      where e.tenant_id = x.tenant_id and e.execution_ref = x.id
        and e.timestamp between x.first_event_at and x.last_event_at
    ), '[]'::jsonb)
  );
end;
$$;


--
-- Name: executions(text, uuid, text, timestamp with time zone, timestamp with time zone, timestamp with time zone, uuid, integer); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.executions(status text DEFAULT NULL::text, integration uuid DEFAULT NULL::uuid, environment text DEFAULT NULL::text, since timestamp with time zone DEFAULT NULL::timestamp with time zone, until timestamp with time zone DEFAULT NULL::timestamp with time zone, cursor_at timestamp with time zone DEFAULT NULL::timestamp with time zone, cursor_id uuid DEFAULT NULL::uuid, lim integer DEFAULT 50) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    SET plan_cache_mode TO 'force_custom_plan'
    AS $$
declare
  size integer := least(greatest(coalesce(lim, 50), 1), 50);
  rows jsonb;
  more boolean;
  last_item jsonb;
begin
  perform soren.read_tenant();
  perform soren.read_cursor(cursor_at, cursor_id);
  select coalesce(jsonb_agg(r.item order by r.first_event_at desc, r.id desc), '[]'::jsonb)
  into rows
  from (
    select x.first_event_at, x.id, jsonb_build_object(
      'id', x.id, 'integration_id', x.integration_id, 'integration_name', i.name,
      'environment', i.environment, 'status', x.status, 'low_confidence', x.low_confidence,
      'first_event_at', x.first_event_at, 'last_event_at', x.last_event_at,
      'duration_ms', x.duration_ms, 'event_count', x.event_count, 'closed_at', x.closed_at,
      'correlation_keys', x.correlation_keys,
      'incident', case when inc.id is null then null else jsonb_build_object(
        'id', inc.id, 'title', inc.title, 'severity', inc.severity, 'status', inc.status) end
    ) as item
    from soren.executions x
    join soren.integrations i on i.tenant_id = x.tenant_id and i.id = x.integration_id
    left join soren.incident_executions ie on ie.tenant_id = x.tenant_id and ie.execution_id = x.id
    left join soren.incidents inc on inc.tenant_id = ie.tenant_id and inc.id = ie.incident_id
    where x.merged_into is null
      and (executions.status is null or x.status = executions.status)
      and (executions.integration is null or x.integration_id = executions.integration)
      and (executions.environment is null or i.environment = executions.environment)
      and (executions.since is null or x.last_event_at >= executions.since)
      and (executions.until is null or x.first_event_at <= executions.until)
      and (executions.cursor_at is null or (x.first_event_at, x.id) < (executions.cursor_at, executions.cursor_id))
    order by x.first_event_at desc, x.id desc
    limit size + 1
  ) r;

  more := jsonb_array_length(rows) > size;
  if more then
    rows := rows - size;
  end if;
  last_item := rows -> (jsonb_array_length(rows) - 1);
  return jsonb_build_object(
    'items', rows,
    'next_cursor', case when more then jsonb_build_object('at', last_item -> 'first_event_at', 'id', last_item -> 'id') end
  );
end;
$$;


--
-- Name: imports(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.imports() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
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
      from soren.imports i
      order by i.created_at desc limit 50
    ) i
  ), '[]'::jsonb);
end;
$$;


--
-- Name: incident(uuid, integer, boolean); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.incident(target uuid, wanted integer DEFAULT NULL::integer, itsm boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  detail jsonb;
  shown soren.diagnoses;
  previous uuid;
  running uuid;
begin
  perform soren.read_tenant();
  detail := soren.read_incident_detail(target);
  if detail is null then
    return null;
  end if;

  select d.* into shown from soren.diagnoses d where d.incident_id = target
  order by (d.version = wanted) is true desc,
    d.status in ('published', 'inconclusive', 'failed_llm') desc, d.version desc
  limit 1;
  if shown.status in ('published', 'inconclusive', 'failed_llm') then
    select d.id into previous from soren.diagnoses d
    where d.incident_id = target and d.version < shown.version
      and d.status in ('published', 'inconclusive', 'failed_llm')
    order by d.version desc limit 1;
  end if;
  select d.id into running from soren.diagnoses d
  where d.incident_id = target and d.status in ('queued', 'running') and d.id is distinct from shown.id
  order by d.version desc limit 1;

  return jsonb_build_object(
    'incident', detail,
    'comments', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', c.id, 'author_id', c.author_id, 'external_author', c.external_author,
        'body_md', c.body_md, 'mentions', to_jsonb(c.mentions::text[]), 'created_at', c.created_at
      ) order by c.created_at)
      from soren.incident_comments c where c.incident_id = target
    ), '[]'::jsonb),
    'diagnoses', soren.read_diagnoses(target),
    'details', coalesce((
      select jsonb_object_agg(ids.id, soren.read_diagnosis(ids.id))
      from (select distinct id from unnest(array[shown.id, previous, running]) as id where id is not null) ids
    ), '{}'::jsonb),
    'tickets', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', t.id, 'provider', t.provider, 'status', t.status, 'external_key', t.external_key,
        'url', t.url, 'external_status', t.external_status, 'error', t.error,
        'assignment_group', t.assignment_group, 'created_at', t.created_at,
        'last_synced_at', t.last_synced_at
      ) order by t.created_at)
      from soren.incident_tickets t where t.incident_id = target
    ), '[]'::jsonb),
    -- The credential (Vault) and the webhook secret stay out: the columns are the GRANT's.
    'jira', case when itsm then (
      select jsonb_build_object(
        'status', c.status, 'sites', c.sites, 'cloud_id', c.cloud_id, 'site_url', c.site_url,
        'project_key', c.project_key, 'issue_type', c.issue_type, 'priority_map', c.priority_map,
        'custom_fields', c.custom_fields, 'sync_status', c.sync_status,
        'jira_webhook_expires_at', c.jira_webhook_expires_at, 'last_error', c.last_error
      ) from soren.itsm_connections c where c.provider = 'jira'
    ) end,
    'servicenow', case when itsm then (
      select jsonb_build_object(
        'status', c.status, 'instance_url', c.instance_url, 'client_id', c.client_id,
        'impact_map', c.impact_map, 'assignment_groups', c.assignment_groups,
        'default_group', c.default_group, 'sync_status', c.sync_status, 'last_error', c.last_error
      ) from soren.itsm_connections c where c.provider = 'servicenow'
    ) end
  );
end;
$$;


--
-- Name: incident_report(uuid); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.incident_report(target uuid) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
declare
  detail jsonb;
  newest uuid;
begin
  perform soren.read_tenant();
  detail := soren.read_incident_detail(target);
  if detail is null then
    return null;
  end if;
  select d.id into newest from soren.diagnoses d
  where d.incident_id = target and d.status in ('published', 'inconclusive', 'failed_llm')
  order by d.version desc limit 1;

  return jsonb_build_object(
    'incident', detail,
    'diagnoses', soren.read_diagnoses(target),
    'diagnosis', case when newest is not null then soren.read_diagnosis(newest) end,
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
            from soren.report_shares s
            where s.report_id = r.id and s.revoked_at is null and s.expires_at > now()
          ), '[]'::jsonb)
        ) as item
        from soren.reports r
        left join soren.diagnoses d on d.tenant_id = r.tenant_id and d.id = r.diagnosis_id
        where r.incident_id = target
        order by r.created_at desc limit 50
      ) r
    ), '[]'::jsonb)
  );
end;
$$;


--
-- Name: incidents(text[], text[], text, uuid, text, uuid, timestamp with time zone, timestamp with time zone, timestamp with time zone, uuid, integer); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.incidents(status text[] DEFAULT NULL::text[], severity text[] DEFAULT NULL::text[], category text DEFAULT NULL::text, integration uuid DEFAULT NULL::uuid, environment text DEFAULT NULL::text, assignee uuid DEFAULT NULL::uuid, since timestamp with time zone DEFAULT NULL::timestamp with time zone, until timestamp with time zone DEFAULT NULL::timestamp with time zone, cursor_at timestamp with time zone DEFAULT NULL::timestamp with time zone, cursor_id uuid DEFAULT NULL::uuid, lim integer DEFAULT 20) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    SET plan_cache_mode TO 'force_custom_plan'
    AS $$
declare
  tenant uuid := soren.read_tenant();
  size integer := least(greatest(coalesce(lim, 20), 1), 50);
  rows jsonb;
  more boolean;
  last_item jsonb;
begin
  perform soren.read_cursor(cursor_at, cursor_id);
  select coalesce(jsonb_agg(soren.read_incident(r.n, r.i) order by (r.n).last_seen_at desc, (r.n).id desc), '[]'::jsonb)
  into rows
  from (
    select n, i from soren.incidents n
    join soren.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
    where (incidents.status is null or n.status = any(incidents.status))
      and (incidents.severity is null or n.severity = any(incidents.severity))
      and (incidents.category is null or n.category = incidents.category)
      and (incidents.integration is null or n.integration_id = incidents.integration)
      and (incidents.environment is null or i.environment = incidents.environment)
      and (incidents.assignee is null or n.assignee_id = incidents.assignee)
      and (incidents.since is null or n.last_seen_at >= incidents.since)
      and (incidents.until is null or n.first_seen_at <= incidents.until)
      and (incidents.cursor_at is null or (n.last_seen_at, n.id) < (incidents.cursor_at, incidents.cursor_id))
    order by n.last_seen_at desc, n.id desc
    limit size + 1
  ) r;

  more := jsonb_array_length(rows) > size;
  if more then
    rows := rows - size;
  end if;
  last_item := rows -> (jsonb_array_length(rows) - 1);

  return jsonb_build_object(
    'items', rows,
    'next_cursor', case when more then jsonb_build_object('at', last_item -> 'last_seen_at', 'id', last_item -> 'id') end,
    -- The chips use only the first page counts.
    'counts', case when incidents.cursor_at is null then coalesce((
      select jsonb_object_agg(c.status, c.total) from (
        select n.status, count(*)::int as total from soren.incidents n
        join soren.integrations i on i.tenant_id = n.tenant_id and i.id = n.integration_id
        where (incidents.severity is null or n.severity = any(incidents.severity))
          and (incidents.category is null or n.category = incidents.category)
          and (incidents.integration is null or n.integration_id = incidents.integration)
          and (incidents.environment is null or i.environment = incidents.environment)
          and (incidents.assignee is null or n.assignee_id = incidents.assignee)
          and (incidents.since is null or n.last_seen_at >= incidents.since)
          and (incidents.until is null or n.first_seen_at <= incidents.until)
        group by n.status
      ) c
    ), '{}'::jsonb) else '{}'::jsonb end
  );
end;
$$;


--
-- Name: integrations(boolean); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.integrations(include_archived boolean DEFAULT false) RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return coalesce((
    select jsonb_agg(jsonb_build_object(
      'id', i.id, 'name', i.name, 'description', i.description,
      'source_system', i.source_system, 'target_system', i.target_system,
      'owner_team', i.owner_team, 'environment', i.environment,
      'archived_at', i.archived_at, 'created_at', i.created_at,
      'deletable', soren.integration_deletable(i.id),
      'error_rate_24h', (
        select sum(s.failed)::float8 / nullif(sum(s.total), 0)
        from soren.execution_stats_hourly s
        where s.tenant_id = i.tenant_id and s.integration_id = i.id
          and s.hour >= date_trunc('hour', now() - interval '24 hours')
      )
    ) order by i.name, i.environment)
    from soren.integrations i
    where integrations.include_archived or i.archived_at is null
  ), '[]'::jsonb);
end;
$$;


--
-- Name: knowledge(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.knowledge() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return jsonb_build_object(
    'documents', coalesce((
      select jsonb_agg(k.item order by k.created_at desc)
      from (
        select k.created_at, jsonb_build_object(
          'id', k.id, 'title', k.title, 'source', k.source, 'status', k.status,
          'content_type', k.content_type, 'size_bytes', k.size_bytes,
          'chunk_count', k.chunk_count, 'error', k.error, 'created_at', k.created_at
        ) as item
        from soren.knowledge_documents k
        order by k.created_at desc limit 200
      ) k
    ), '[]'::jsonb),
    'global', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', g.id, 'slug', g.slug, 'title', g.title, 'chunk_count', g.chunk_count
      ) order by g.title)
      from soren.global_knowledge_documents g
    ), '[]'::jsonb)
  );
end;
$$;


--
-- Name: me(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.me() RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO ''
    AS $$
declare
  active uuid;
begin
  if auth.uid() is null then
    raise insufficient_privilege using message = 'sessão obrigatória';
  end if;
  begin
    perform soren.join_organizations();
  exception when others then
    raise warning 'soren_read.me: acesso automático falhou: %', sqlstate;
  end;
  active := soren.current_tenant_id();
  return jsonb_build_object(
    'id', auth.uid(),
    'email', auth.jwt() ->> 'email',
    'aal', auth.jwt() ->> 'aal',
    'profile', (
      select jsonb_build_object('full_name', p.display_name, 'avatar_url', p.avatar_url, 'locale', 'pt-BR')
      from public.profiles p where p.user_id = auth.uid()
    ),
    'organizations', coalesce((
      select jsonb_agg(jsonb_build_object('id', o.id, 'name', o.name, 'slug', o.slug, 'role', o.role) order by o.name)
      from soren.list_organizations() o
    ), '[]'::jsonb),
    'available_organizations', coalesce((
      select jsonb_agg(jsonb_build_object('id', a.id, 'name', a.name, 'slug', a.slug, 'coder_role', a.coder_role) order by a.name)
      from soren.available_organizations() a
    ), '[]'::jsonb),
    'active_tenant_id', active,
    'active_role', case when active is not null then auth.jwt() ->> 'tenant_role' end,
    -- The JWT Organization requires MFA and this session lacks it: the site sends them to set it up.
    'mfa_required', soren.access_problem() is not distinct from 'mfa_required'
  );
end;
$$;


--
-- Name: members(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.members() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return jsonb_build_object(
    'members', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', m.id, 'display_name', m.display_name, 'email', m.email, 'role', m.role,
        'mfa_enabled', m.mfa_enabled
      ) order by m.n)
      from soren.list_members() with ordinality m(id, display_name, email, role, mfa_enabled, n)
    ), '[]'::jsonb),
    'invitations', coalesce((
      select jsonb_agg(jsonb_build_object(
        'id', i.id, 'email', i.email, 'role', i.role, 'expires_at', i.expires_at
      ) order by i.n)
      from soren.list_invitations() with ordinality i(id, email, role, expires_at, n)
    ), '[]'::jsonb)
  );
end;
$$;


--
-- Name: sanitization(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.sanitization() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return coalesce((
    select jsonb_build_object(
      'extra_patterns', r.extra_patterns, 'detect_ips', r.detect_ips,
      'allow_private_ips', r.allow_private_ips
    )
    from soren.sanitization_rules r limit 1
  ), jsonb_build_object('extra_patterns', '{}'::jsonb, 'detect_ips', true, 'allow_private_ips', false));
end;
$$;


--
-- Name: usage(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.usage() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  return jsonb_build_object(
    'plan', coalesce((select t.plan from soren.tenants t where t.id = soren.current_tenant_id()), 'pilot'),
    'tolerance', coalesce((select t.quota_tolerance::float8 from soren.tenants t where t.id = soren.current_tenant_id()), 1.1),
    'resources', coalesce((
      select jsonb_agg(jsonb_build_object(
        'resource', u.resource, 'period', u.period, 'used', u.used::bigint,
        'quota', u.quota::bigint,
        'ratio', case when u.quota::bigint = 0 then 0 else round(u.used::numeric / u.quota::numeric, 4)::float8 end
      ))
      from soren.my_usage() u
    ), '[]'::jsonb),
    'llm', (
      select jsonb_build_object(
        'input_tokens', coalesce(sum(l.input_tokens), 0)::bigint,
        'output_tokens', coalesce(sum(l.output_tokens), 0)::bigint,
        'cost_estimate', sum(l.cost_estimate)::float8
      )
      from soren.usage_llm l
      where l.created_at >= date_trunc('month', now(), 'UTC')
    )
  );
end;
$$;


--
-- Name: webhooks(); Type: FUNCTION; Schema: soren_read; Owner: -
--

CREATE FUNCTION soren_read.webhooks() RETURNS jsonb
    LANGUAGE plpgsql STABLE
    SET search_path TO ''
    AS $$
begin
  perform soren.read_tenant();
  if not soren.is_manager() then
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
          from soren.webhook_deliveries d
          where d.tenant_id = w.tenant_id and d.webhook_id = w.id
          order by d.created_at desc limit 50
        ) d
      ), '[]'::jsonb)
    ) order by w.name)
    from soren.webhooks w
  ), '[]'::jsonb);
end;
$$;


--
-- Name: admins; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.admins (
    user_id uuid NOT NULL
);


--
-- Name: organization_members; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.organization_members (
    org_id uuid NOT NULL,
    user_id uuid NOT NULL,
    role text NOT NULL,
    joined_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT organization_members_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'maintainer'::text, 'member'::text])))
);


--
-- Name: organizations; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.organizations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    name text NOT NULL,
    slug text NOT NULL,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT organizations_name_check CHECK (((char_length(btrim(name)) >= 1) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT organizations_slug_check CHECK ((slug ~ '^[a-z0-9][a-z0-9-]{1,38}[a-z0-9]$'::text))
);


--
-- Name: profiles; Type: TABLE; Schema: public; Owner: -
--

CREATE TABLE public.profiles (
    user_id uuid NOT NULL,
    display_name text NOT NULL,
    sex text,
    gender text,
    gender_custom text,
    pronouns text,
    pronouns_custom text,
    birth_date date,
    country text,
    timezone text,
    role text,
    company text,
    completed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    username text NOT NULL,
    avatar_url text,
    username_set_at timestamp with time zone,
    avatar_custom boolean DEFAULT false NOT NULL,
    CONSTRAINT profiles_avatar_url_check CHECK ((char_length(avatar_url) <= 500)),
    CONSTRAINT profiles_birth_date_check CHECK (((birth_date >= '1900-01-01'::date) AND (birth_date <= CURRENT_DATE))),
    CONSTRAINT profiles_check CHECK (((gender_custom IS NULL) OR (gender = 'other'::text))),
    CONSTRAINT profiles_check1 CHECK (((pronouns_custom IS NULL) OR (pronouns = 'custom'::text))),
    CONSTRAINT profiles_company_check CHECK ((char_length(company) <= 120)),
    CONSTRAINT profiles_country_check CHECK ((country ~ '^[A-Z]{2}$'::text)),
    CONSTRAINT profiles_display_name_check CHECK (((char_length(btrim(display_name)) >= 1) AND (char_length(btrim(display_name)) <= 60))),
    CONSTRAINT profiles_gender_check CHECK ((gender = ANY (ARRAY['woman'::text, 'man'::text, 'non_binary'::text, 'other'::text, 'undisclosed'::text]))),
    CONSTRAINT profiles_gender_custom_check CHECK ((char_length(gender_custom) <= 40)),
    CONSTRAINT profiles_pronouns_check CHECK ((pronouns = ANY (ARRAY['she'::text, 'he'::text, 'they'::text, 'custom'::text, 'undisclosed'::text]))),
    CONSTRAINT profiles_pronouns_custom_check CHECK ((char_length(pronouns_custom) <= 40)),
    CONSTRAINT profiles_role_check CHECK ((role = ANY (ARRAY['developer'::text, 'tech_lead'::text, 'qa'::text, 'devops'::text, 'designer'::text, 'manager'::text, 'data'::text, 'other'::text]))),
    CONSTRAINT profiles_sex_check CHECK ((sex = ANY (ARRAY['female'::text, 'male'::text, 'intersex'::text, 'undisclosed'::text]))),
    CONSTRAINT profiles_timezone_check CHECK ((char_length(timezone) <= 64)),
    CONSTRAINT profiles_username_format CHECK (public.username_ok(username))
);


--
-- Name: agents; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.agents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    name text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    config jsonb DEFAULT '{"collections": []}'::jsonb NOT NULL,
    config_version integer DEFAULT 1 NOT NULL,
    registration_token_hash text,
    registration_expires_at timestamp with time zone,
    secret_hash text,
    public_key text,
    cert_fingerprint text,
    version text,
    last_seen_at timestamp with time zone,
    registered_at timestamp with time zone,
    revoked_at timestamp with time zone,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT agents_cert_fingerprint_check CHECK ((cert_fingerprint ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT agents_check CHECK (((status <> 'active'::text) OR ((secret_hash IS NOT NULL) AND (public_key IS NOT NULL)))),
    CONSTRAINT agents_check1 CHECK (((status <> 'pending'::text) OR (registration_token_hash IS NOT NULL))),
    CONSTRAINT agents_config_check CHECK ((jsonb_typeof(config) = 'object'::text)),
    CONSTRAINT agents_config_version_check CHECK ((config_version > 0)),
    CONSTRAINT agents_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT agents_public_key_check CHECK ((public_key ~ '^[A-Za-z0-9+/]{43}=$'::text)),
    CONSTRAINT agents_registration_token_hash_check CHECK ((registration_token_hash ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT agents_secret_hash_check CHECK ((secret_hash ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT agents_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'active'::text, 'revoked'::text]))),
    CONSTRAINT agents_version_check CHECK ((char_length(version) <= 40))
);


--
-- Name: TABLE agents; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.agents IS 'Agente local na rede do cliente (SAP on-premises), só de saída.';


--
-- Name: ai_profile_checks; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.ai_profile_checks (
    id bigint NOT NULL,
    profile text NOT NULL,
    target text DEFAULT 'platform'::text NOT NULL,
    checked_at timestamp with time zone DEFAULT now() NOT NULL,
    ok boolean NOT NULL,
    in_region boolean DEFAULT true NOT NULL,
    hosts text[] DEFAULT '{}'::text[] NOT NULL,
    region text,
    detail text,
    CONSTRAINT ai_profile_checks_detail_check CHECK ((char_length(detail) <= 500)),
    CONSTRAINT ai_profile_checks_profile_check CHECK ((profile = ANY (ARRAY['standard'::text, 'br_region'::text, 'dedicated'::text]))),
    CONSTRAINT ai_profile_checks_region_check CHECK ((char_length(region) <= 64)),
    CONSTRAINT ai_profile_checks_target_check CHECK ((char_length(target) <= 64))
);


--
-- Name: TABLE ai_profile_checks; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.ai_profile_checks IS 'Verificação diária do endpoint e da região efetivos de cada perfil de IA (ADR-0018).';


--
-- Name: ai_profile_checks_id_seq; Type: SEQUENCE; Schema: soren; Owner: -
--

ALTER TABLE soren.ai_profile_checks ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME soren.ai_profile_checks_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: alert_preferences; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.alert_preferences (
    tenant_id uuid DEFAULT soren.current_tenant_id() NOT NULL,
    user_id uuid DEFAULT auth.uid() NOT NULL,
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    quiet_hours jsonb,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT alert_preferences_quiet_hours_check CHECK (((quiet_hours IS NULL) OR (jsonb_typeof(quiet_hours) = 'object'::text)))
);


--
-- Name: TABLE alert_preferences; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.alert_preferences IS 'Preferências de alerta do Usuário na Organização.';


--
-- Name: alert_rules; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.alert_rules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid DEFAULT soren.current_tenant_id() NOT NULL,
    name text NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    conditions jsonb NOT NULL,
    channels jsonb DEFAULT '[]'::jsonb NOT NULL,
    quiet_hours jsonb,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT alert_rules_channels_check CHECK ((jsonb_typeof(channels) = 'array'::text)),
    CONSTRAINT alert_rules_conditions_check CHECK (((jsonb_typeof(conditions) = 'object'::text) AND (conditions ? 'type'::text))),
    CONSTRAINT alert_rules_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT alert_rules_quiet_hours_check CHECK (((quiet_hours IS NULL) OR (jsonb_typeof(quiet_hours) = 'object'::text)))
);


--
-- Name: TABLE alert_rules; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.alert_rules IS 'Regra de alerta: condição, canais e horário de silêncio.';


--
-- Name: audit_logs; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs (
    id bigint NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
)
PARTITION BY RANGE (occurred_at);


--
-- Name: TABLE audit_logs; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.audit_logs IS 'Trilha de auditoria (append-only, particionada por mês, retida por 365 dias).';


--
-- Name: audit_log_ids; Type: SEQUENCE; Schema: soren; Owner: -
--

CREATE SEQUENCE soren.audit_log_ids
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1;


--
-- Name: audit_log_ids; Type: SEQUENCE OWNED BY; Schema: soren; Owner: -
--

ALTER SEQUENCE soren.audit_log_ids OWNED BY soren.audit_logs.id;


--
-- Name: audit_logs_2026_10; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2026_10 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2026_11; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2026_11 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2026_12; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2026_12 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_01; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_01 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_02; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_02 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_03; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_03 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_04; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_04 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_05; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_05 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_06; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_06 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_07; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_07 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_08; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_08 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_09; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_09 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_10; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_10 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_11; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_11 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_2027_12; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_2027_12 (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: audit_logs_default; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.audit_logs_default (
    id bigint DEFAULT nextval('soren.audit_log_ids'::regclass) NOT NULL,
    tenant_id uuid NOT NULL,
    occurred_at timestamp with time zone DEFAULT now() NOT NULL,
    actor_type text NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    resource_type text,
    resource_id text,
    before jsonb,
    after jsonb,
    ip inet,
    user_agent text,
    request_id text,
    CONSTRAINT audit_logs_action_check CHECK ((action ~ '^[a-z_]+(\.[a-z_]+)+$'::text)),
    CONSTRAINT audit_logs_actor_type_check1 CHECK ((actor_type = ANY (ARRAY['user'::text, 'system'::text, 'worker'::text]))),
    CONSTRAINT audit_logs_request_id_check CHECK ((char_length(request_id) <= 200)),
    CONSTRAINT audit_logs_user_agent_check CHECK ((char_length(user_agent) <= 500))
);


--
-- Name: connector_syncs; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.connector_syncs (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    connector_id uuid NOT NULL,
    started_at timestamp with time zone DEFAULT now() NOT NULL,
    finished_at timestamp with time zone,
    status text DEFAULT 'running'::text NOT NULL,
    checkpoint_from jsonb,
    checkpoint_to jsonb,
    records integer DEFAULT 0 NOT NULL,
    error text,
    CONSTRAINT connector_syncs_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT connector_syncs_status_check CHECK ((status = ANY (ARRAY['running'::text, 'succeeded'::text, 'failed'::text])))
);


--
-- Name: TABLE connector_syncs; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.connector_syncs IS 'Sincronização: uma execução de coleta de um Conector.';


--
-- Name: correlation_mappings; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.correlation_mappings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid DEFAULT soren.current_tenant_id() NOT NULL,
    integration_id uuid NOT NULL,
    name text NOT NULL,
    keys jsonb NOT NULL,
    window_minutes integer DEFAULT 60 NOT NULL,
    reconcile boolean DEFAULT false NOT NULL,
    lookup jsonb,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT correlation_mappings_keys_check CHECK (((jsonb_typeof(keys) = 'array'::text) AND ((jsonb_array_length(keys) >= 1) AND (jsonb_array_length(keys) <= 6)))),
    CONSTRAINT correlation_mappings_lookup_check CHECK (((lookup IS NULL) OR (jsonb_typeof(lookup) = 'object'::text))),
    CONSTRAINT correlation_mappings_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT correlation_mappings_window_minutes_check CHECK (((window_minutes >= 1) AND (window_minutes <= 1440)))
);


--
-- Name: TABLE correlation_mappings; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.correlation_mappings IS 'Mapa de identificadores entre sistemas de uma Integração.';


--
-- Name: deletion_receipts; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.deletion_receipts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    requested_by uuid,
    requested_at timestamp with time zone NOT NULL,
    completed_at timestamp with time zone DEFAULT now() NOT NULL,
    removed jsonb DEFAULT '{}'::jsonb NOT NULL,
    CONSTRAINT deletion_receipts_removed_check CHECK ((jsonb_typeof(removed) = 'object'::text))
);


--
-- Name: TABLE deletion_receipts; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.deletion_receipts IS 'Comprovante da exclusão total de uma Organização (LGPD).';


--
-- Name: diagnosis_evidence; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.diagnosis_evidence (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    diagnosis_id uuid NOT NULL,
    rank integer NOT NULL,
    kind text NOT NULL,
    event_id uuid,
    event_timestamp timestamp with time zone,
    raw_log_object_id uuid,
    chunk_id uuid,
    global_chunk_id uuid,
    rule_match_id uuid,
    label text NOT NULL,
    finding text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    enrichment_id uuid,
    CONSTRAINT diagnosis_evidence_check CHECK (((event_id IS NULL) = (event_timestamp IS NULL))),
    CONSTRAINT diagnosis_evidence_finding_check CHECK (((char_length(finding) >= 1) AND (char_length(finding) <= 1000))),
    CONSTRAINT diagnosis_evidence_kind_check CHECK ((kind = ANY (ARRAY['event'::text, 'raw_log'::text, 'chunk'::text, 'global_chunk'::text, 'rule_match'::text, 'enrichment'::text]))),
    CONSTRAINT diagnosis_evidence_label_check CHECK (((char_length(label) >= 1) AND (char_length(label) <= 300))),
    CONSTRAINT diagnosis_evidence_one_ref CHECK ((num_nonnulls(event_id, raw_log_object_id, chunk_id, global_chunk_id, rule_match_id, enrichment_id) <= 1)),
    CONSTRAINT diagnosis_evidence_rank_check CHECK ((rank > 0))
);


--
-- Name: TABLE diagnosis_evidence; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.diagnosis_evidence IS 'Evidência de um Diagnóstico: aponta para um Evento, Log bruto, Fragmento ou match de Regra do mesmo tenant.';


--
-- Name: diagnosis_hypotheses; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.diagnosis_hypotheses (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    diagnosis_id uuid NOT NULL,
    rank integer NOT NULL,
    statement text NOT NULL,
    confidence numeric(3,2),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT diagnosis_hypotheses_confidence_check CHECK (((confidence >= (0)::numeric) AND (confidence <= (1)::numeric))),
    CONSTRAINT diagnosis_hypotheses_rank_check CHECK ((rank > 0)),
    CONSTRAINT diagnosis_hypotheses_statement_check CHECK (((char_length(statement) >= 1) AND (char_length(statement) <= 1000)))
);


--
-- Name: TABLE diagnosis_hypotheses; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.diagnosis_hypotheses IS 'Hipóteses ordenadas de um Diagnóstico.';


--
-- Name: diagnosis_recommendations; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.diagnosis_recommendations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    diagnosis_id uuid NOT NULL,
    rank integer NOT NULL,
    text text NOT NULL,
    kind text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT diagnosis_recommendations_kind_check CHECK ((kind = ANY (ARRAY['investigate'::text, 'fix'::text, 'verify'::text]))),
    CONSTRAINT diagnosis_recommendations_rank_check CHECK ((rank > 0)),
    CONSTRAINT diagnosis_recommendations_text_check CHECK (((char_length(text) >= 1) AND (char_length(text) <= 1000)))
);


--
-- Name: TABLE diagnosis_recommendations; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.diagnosis_recommendations IS 'Recomendações de um Diagnóstico: sempre ações humanas.';


--
-- Name: enrichments; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.enrichments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    diagnosis_id uuid NOT NULL,
    mapping_id uuid,
    connector_id uuid,
    reference text NOT NULL,
    system text NOT NULL,
    entity text NOT NULL,
    field text NOT NULL,
    outcome text DEFAULT 'pending'::text NOT NULL,
    record_id text,
    record_status text,
    error text,
    checked_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT enrichments_check CHECK (((outcome = 'pending'::text) OR (checked_at IS NOT NULL))),
    CONSTRAINT enrichments_entity_check CHECK ((entity ~ '^[A-Za-z][A-Za-z0-9_]{0,79}$'::text)),
    CONSTRAINT enrichments_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT enrichments_field_check CHECK ((field ~ '^[A-Za-z][A-Za-z0-9_]{0,79}$'::text)),
    CONSTRAINT enrichments_outcome_check CHECK ((outcome = ANY (ARRAY['pending'::text, 'found'::text, 'not_found'::text, 'failed'::text]))),
    CONSTRAINT enrichments_record_id_check CHECK ((char_length(record_id) <= 256)),
    CONSTRAINT enrichments_record_status_check CHECK ((char_length(record_status) <= 128)),
    CONSTRAINT enrichments_reference_check CHECK (((char_length(reference) >= 1) AND (char_length(reference) <= 256))),
    CONSTRAINT enrichments_system_check CHECK (((char_length(system) >= 1) AND (char_length(system) <= 32)))
);


--
-- Name: TABLE enrichments; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.enrichments IS 'Consulta de leitura no sistema de origem ou destino feita para um Diagnóstico.';


--
-- Name: events; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.events (
    id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    raw_log_object_id uuid,
    "timestamp" timestamp with time zone NOT NULL,
    schema_version text NOT NULL,
    execution_id text,
    trace_id text,
    source jsonb NOT NULL,
    operation text NOT NULL,
    severity text NOT NULL,
    error jsonb,
    business_context jsonb,
    business_reference text,
    attributes jsonb,
    sanitization_report jsonb,
    dedup_key text NOT NULL,
    ingested_at timestamp with time zone DEFAULT now() NOT NULL,
    execution_ref uuid,
    correlated_by text,
    cross_keys text[],
    CONSTRAINT events_correlated_by_check CHECK ((correlated_by = ANY (ARRAY['execution_id'::text, 'trace_id'::text, 'cross_system'::text, 'business_reference'::text, 'temporal_proximity'::text]))),
    CONSTRAINT events_severity_check CHECK ((severity = ANY (ARRAY['DEBUG'::text, 'INFO'::text, 'WARNING'::text, 'ERROR'::text, 'CRITICAL'::text])))
)
PARTITION BY RANGE ("timestamp");


--
-- Name: TABLE events; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.events IS 'Evento normalizado no Contrato v1, já sanitizado. Particionada por mês.';


--
-- Name: execution_merges; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.execution_merges (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    survivor_id uuid NOT NULL,
    merged_id uuid NOT NULL,
    merged_keys jsonb DEFAULT '{}'::jsonb NOT NULL,
    merged_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT execution_merges_merged_keys_check CHECK ((jsonb_typeof(merged_keys) = 'object'::text))
);


--
-- Name: TABLE execution_merges; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.execution_merges IS 'Histórico de fusões de Execuções pela correlação.';


--
-- Name: execution_stats_dirty; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.execution_stats_dirty (
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    hour timestamp with time zone NOT NULL,
    queued_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE execution_stats_dirty; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.execution_stats_dirty IS 'Fila de horas do agregado do Dashboard a recalcular.';


--
-- Name: execution_stats_hourly; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.execution_stats_hourly (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    hour timestamp with time zone NOT NULL,
    total integer DEFAULT 0 NOT NULL,
    failed integer DEFAULT 0 NOT NULL,
    by_category jsonb DEFAULT '{}'::jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT execution_stats_hourly_by_category_check CHECK ((jsonb_typeof(by_category) = 'object'::text)),
    CONSTRAINT execution_stats_hourly_check CHECK (((failed >= 0) AND (failed <= total))),
    CONSTRAINT execution_stats_hourly_hour_check CHECK ((date_trunc('hour'::text, hour, 'UTC'::text) = hour)),
    CONSTRAINT execution_stats_hourly_total_check CHECK ((total >= 0))
);


--
-- Name: TABLE execution_stats_hourly; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.execution_stats_hourly IS 'Execuções e falhas por Integração e hora (pelo primeiro Evento).';


--
-- Name: executions; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.executions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    status text DEFAULT 'pending_confirmation'::text NOT NULL,
    low_confidence boolean DEFAULT false NOT NULL,
    first_event_at timestamp with time zone NOT NULL,
    last_event_at timestamp with time zone NOT NULL,
    duration_ms bigint DEFAULT 0 NOT NULL,
    event_count integer DEFAULT 0 NOT NULL,
    correlation_keys jsonb DEFAULT '{}'::jsonb NOT NULL,
    last_activity_at timestamp with time zone DEFAULT now() NOT NULL,
    closed_at timestamp with time zone,
    merged_into uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    reconciled_at timestamp with time zone,
    CONSTRAINT executions_check CHECK ((last_event_at >= first_event_at)),
    CONSTRAINT executions_check1 CHECK (((merged_into IS NULL) OR (merged_into <> id))),
    CONSTRAINT executions_correlation_keys_check CHECK ((jsonb_typeof(correlation_keys) = 'object'::text)),
    CONSTRAINT executions_duration_ms_check CHECK ((duration_ms >= 0)),
    CONSTRAINT executions_event_count_check CHECK ((event_count >= 0)),
    CONSTRAINT executions_status_check CHECK ((status = ANY (ARRAY['success'::text, 'failed'::text, 'pending_confirmation'::text, 'unknown'::text])))
);


--
-- Name: TABLE executions; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.executions IS 'Execução: ocorrência de ponta a ponta de um fluxo, reconstruída pela correlação.';


--
-- Name: global_knowledge_chunks; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.global_knowledge_chunks (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    document_id uuid NOT NULL,
    ordinal integer NOT NULL,
    content text NOT NULL,
    tokens integer NOT NULL,
    heading text,
    embedding extensions.vector,
    embedding_model text,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    search_text tsvector GENERATED ALWAYS AS (to_tsvector('portuguese'::regconfig, ((COALESCE(heading, ''::text) || ' '::text) || content))) STORED,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT global_knowledge_chunks_check CHECK (((embedding IS NULL) = (embedding_model IS NULL))),
    CONSTRAINT global_knowledge_chunks_metadata_check CHECK ((jsonb_typeof(metadata) = 'object'::text)),
    CONSTRAINT global_knowledge_chunks_ordinal_check CHECK ((ordinal >= 0)),
    CONSTRAINT global_knowledge_chunks_tokens_check CHECK ((tokens > 0))
);


--
-- Name: TABLE global_knowledge_chunks; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.global_knowledge_chunks IS 'Fragmento da Base global.';


--
-- Name: global_knowledge_documents; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.global_knowledge_documents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    slug text NOT NULL,
    title text NOT NULL,
    version text NOT NULL,
    chunk_count integer DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT global_knowledge_documents_slug_check CHECK ((slug ~ '^[a-z0-9-]{3,80}$'::text)),
    CONSTRAINT global_knowledge_documents_title_check CHECK (((char_length(btrim(title)) >= 1) AND (char_length(btrim(title)) <= 200)))
);


--
-- Name: TABLE global_knowledge_documents; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.global_knowledge_documents IS 'Documento da Base global curada (comum a todas as Organizações).';


--
-- Name: idempotency_keys; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.idempotency_keys (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    user_id uuid DEFAULT auth.uid() NOT NULL,
    key text NOT NULL,
    request_hash text NOT NULL,
    response_status integer,
    response_body text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT idempotency_keys_key_check CHECK (((char_length(key) >= 1) AND (char_length(key) <= 255)))
);


--
-- Name: TABLE idempotency_keys; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.idempotency_keys IS 'Resposta de escritas repetidas com a mesma chave, por 24 h.';


--
-- Name: import_mappings; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.import_mappings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    columns jsonb DEFAULT '{}'::jsonb NOT NULL,
    updated_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT import_mappings_columns_check CHECK ((jsonb_typeof(columns) = 'object'::text))
);


--
-- Name: TABLE import_mappings; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.import_mappings IS 'Coluna do arquivo para cada campo do Contrato de evento, por Integração (#11).';


--
-- Name: import_rejections; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.import_rejections (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    import_id uuid NOT NULL,
    line_number integer NOT NULL,
    reason text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT import_rejections_line_number_check CHECK ((line_number > 0)),
    CONSTRAINT import_rejections_reason_check CHECK ((char_length(reason) <= 500))
);


--
-- Name: imports; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.imports (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    raw_log_object_id uuid,
    filename text NOT NULL,
    size_bytes bigint NOT NULL,
    sha256 text NOT NULL,
    format text,
    status text DEFAULT 'pending'::text NOT NULL,
    duplicate_of uuid,
    total_lines integer DEFAULT 0 NOT NULL,
    accepted integer DEFAULT 0 NOT NULL,
    rejected integer DEFAULT 0 NOT NULL,
    duplicates integer DEFAULT 0 NOT NULL,
    secrets_removed integer DEFAULT 0 NOT NULL,
    error text,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    processing_started_at timestamp with time zone,
    CONSTRAINT imports_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT imports_filename_check CHECK (((char_length(filename) >= 1) AND (char_length(filename) <= 255))),
    CONSTRAINT imports_format_check CHECK ((format = ANY (ARRAY['json'::text, 'ndjson'::text, 'csv'::text]))),
    CONSTRAINT imports_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT imports_size_bytes_check CHECK ((size_bytes >= 0)),
    CONSTRAINT imports_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'uploaded'::text, 'processing'::text, 'done'::text, 'failed'::text, 'rejected'::text])))
);


--
-- Name: TABLE imports; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.imports IS 'Importação manual: um arquivo de logs enviado para uma Integração.';


--
-- Name: incident_comments; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.incident_comments (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    incident_id uuid NOT NULL,
    author_id uuid,
    body_md text NOT NULL,
    mentions uuid[] DEFAULT '{}'::uuid[] NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    edited_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    external_author text,
    external_id text,
    CONSTRAINT incident_comments_body_md_check CHECK (((char_length(btrim(body_md)) >= 1) AND (char_length(btrim(body_md)) <= 4000))),
    CONSTRAINT incident_comments_external_author_check CHECK ((char_length(external_author) <= 120)),
    CONSTRAINT incident_comments_external_id_check CHECK ((char_length(external_id) <= 64))
);


--
-- Name: TABLE incident_comments; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.incident_comments IS 'Comentários de um Incidente, com menções a membros.';


--
-- Name: incident_counters; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.incident_counters (
    tenant_id uuid NOT NULL,
    last_number integer DEFAULT 0 NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE incident_counters; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.incident_counters IS 'Último número de Incidente de cada Organização (INC-0001…).';


--
-- Name: incident_executions; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.incident_executions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    incident_id uuid NOT NULL,
    execution_id uuid NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE incident_executions; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.incident_executions IS 'Execuções agrupadas em cada Incidente.';


--
-- Name: incident_history; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.incident_history (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    incident_id uuid NOT NULL,
    actor_id uuid,
    action text NOT NULL,
    from_value text,
    to_value text,
    note text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT incident_history_action_check CHECK ((action = ANY (ARRAY['status'::text, 'severity'::text, 'assignee'::text, 'reopened'::text]))),
    CONSTRAINT incident_history_note_check CHECK ((char_length(note) <= 4000))
);


--
-- Name: TABLE incident_history; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.incident_history IS 'Mudanças de status, severidade e responsável de um Incidente.';


--
-- Name: incident_tickets; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.incident_tickets (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    incident_id uuid NOT NULL,
    provider text DEFAULT 'jira'::text NOT NULL,
    status text DEFAULT 'creating'::text NOT NULL,
    external_key text,
    external_id text,
    url text,
    external_status text,
    error text,
    requested_by uuid,
    rule_id uuid,
    claimed_at timestamp with time zone,
    last_synced_at timestamp with time zone,
    comments_synced_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    assignment_group text,
    CONSTRAINT incident_tickets_assignment_group_check CHECK ((char_length(assignment_group) <= 100)),
    CONSTRAINT incident_tickets_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT incident_tickets_external_id_check CHECK ((char_length(external_id) <= 32)),
    CONSTRAINT incident_tickets_external_key_check CHECK (((external_key ~ '^[A-Z][A-Z0-9_]{1,19}-[0-9]{1,10}$'::text) OR (external_key ~ '^[A-Z]{2,8}[0-9]{7,12}$'::text))),
    CONSTRAINT incident_tickets_external_status_check CHECK ((char_length(external_status) <= 80)),
    CONSTRAINT incident_tickets_provider_check CHECK ((provider = ANY (ARRAY['jira'::text, 'servicenow'::text]))),
    CONSTRAINT incident_tickets_status_check CHECK ((status = ANY (ARRAY['creating'::text, 'open'::text, 'done'::text, 'failed'::text]))),
    CONSTRAINT incident_tickets_url_check CHECK (((url ~ '^https://'::text) AND (char_length(url) <= 300)))
);


--
-- Name: TABLE incident_tickets; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.incident_tickets IS 'Chamado de ITSM de um Incidente, com o status que vem do Jira ou do ServiceNow.';


--
-- Name: ingestion_batches; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.ingestion_batches (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    integration_id uuid NOT NULL,
    token_id uuid,
    events jsonb NOT NULL,
    event_count integer NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    processed_at timestamp with time zone,
    failed_at timestamp with time zone,
    error text,
    skipped integer DEFAULT 0 NOT NULL,
    expires_at timestamp with time zone DEFAULT (now() + '7 days'::interval) NOT NULL,
    connector_id uuid,
    agent_id uuid,
    CONSTRAINT ingestion_batches_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT ingestion_batches_events_check CHECK ((jsonb_typeof(events) = 'array'::text)),
    CONSTRAINT ingestion_batches_one_source CHECK ((num_nonnulls(token_id, connector_id, agent_id) = 1))
);


--
-- Name: TABLE ingestion_batches; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.ingestion_batches IS 'Lote de Eventos recebido por POST /ingestion/events, antes do worker.';


--
-- Name: ingestion_tokens; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.ingestion_tokens (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    name text NOT NULL,
    integration_id uuid NOT NULL,
    token_hash text NOT NULL,
    prefix text NOT NULL,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    last_used_at timestamp with time zone,
    revoked_at timestamp with time zone,
    CONSTRAINT ingestion_tokens_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT ingestion_tokens_prefix_check CHECK (((char_length(prefix) >= 8) AND (char_length(prefix) <= 16))),
    CONSTRAINT ingestion_tokens_token_hash_check CHECK ((token_hash ~ '^[0-9a-f]{64}$'::text))
);


--
-- Name: TABLE ingestion_tokens; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.ingestion_tokens IS 'Token de ingestão (aid_ing_…) de um sistema externo, preso a uma Integração.';


--
-- Name: invitations; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.invitations (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    email text NOT NULL,
    role text NOT NULL,
    token_hash text NOT NULL,
    invited_by uuid,
    expires_at timestamp with time zone DEFAULT (now() + '7 days'::interval) NOT NULL,
    accepted_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT invitations_email_check CHECK (((email = lower(email)) AND (email ~ '^[^@\s]+@[^@\s]+$'::text))),
    CONSTRAINT invitations_role_check CHECK ((role = ANY (ARRAY['owner'::text, 'admin'::text, 'analyst'::text, 'viewer'::text])))
);


--
-- Name: TABLE invitations; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.invitations IS 'Convites: só o hash do token é guardado.';


--
-- Name: itsm_connections; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.itsm_connections (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    provider text DEFAULT 'jira'::text NOT NULL,
    status text DEFAULT 'pending'::text NOT NULL,
    sites jsonb DEFAULT '[]'::jsonb NOT NULL,
    cloud_id text,
    site_url text,
    project_key text,
    issue_type text,
    priority_map jsonb DEFAULT '{"low": "Low", "high": "High", "medium": "Medium", "critical": "Highest"}'::jsonb NOT NULL,
    custom_fields jsonb DEFAULT '{}'::jsonb NOT NULL,
    sync_status boolean DEFAULT true NOT NULL,
    secret_id uuid,
    jira_webhook_id bigint,
    jira_webhook_expires_at timestamp with time zone,
    hook_token_hash text,
    last_error text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    instance_url text,
    client_id text,
    impact_map jsonb DEFAULT '{"low": {"impact": 3, "urgency": 3}, "high": {"impact": 2, "urgency": 1}, "medium": {"impact": 2, "urgency": 2}, "critical": {"impact": 1, "urgency": 1}}'::jsonb NOT NULL,
    assignment_groups jsonb DEFAULT '{}'::jsonb NOT NULL,
    default_group text,
    CONSTRAINT itsm_connections_assignment_groups_check CHECK ((jsonb_typeof(assignment_groups) = 'object'::text)),
    CONSTRAINT itsm_connections_client_id_check CHECK (((char_length(client_id) >= 1) AND (char_length(client_id) <= 200))),
    CONSTRAINT itsm_connections_cloud_id_check CHECK ((char_length(cloud_id) <= 64)),
    CONSTRAINT itsm_connections_custom_fields_check CHECK ((jsonb_typeof(custom_fields) = 'object'::text)),
    CONSTRAINT itsm_connections_default_group_check CHECK (((char_length(btrim(default_group)) >= 1) AND (char_length(btrim(default_group)) <= 100))),
    CONSTRAINT itsm_connections_hook_token_hash_check CHECK ((hook_token_hash ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT itsm_connections_impact_map_check CHECK ((jsonb_typeof(impact_map) = 'object'::text)),
    CONSTRAINT itsm_connections_instance_url_check CHECK ((instance_url ~ '^https://[a-z0-9][a-z0-9-]{0,62}\.service-now\.com$'::text)),
    CONSTRAINT itsm_connections_issue_type_check CHECK (((char_length(btrim(issue_type)) >= 1) AND (char_length(btrim(issue_type)) <= 60))),
    CONSTRAINT itsm_connections_last_error_check CHECK ((char_length(last_error) <= 500)),
    CONSTRAINT itsm_connections_priority_map_check CHECK ((jsonb_typeof(priority_map) = 'object'::text)),
    CONSTRAINT itsm_connections_project_key_check CHECK ((project_key ~ '^[A-Z][A-Z0-9_]{1,19}$'::text)),
    CONSTRAINT itsm_connections_provider_check CHECK ((provider = ANY (ARRAY['jira'::text, 'servicenow'::text]))),
    CONSTRAINT itsm_connections_site_url_check CHECK (((site_url ~ '^https://'::text) AND (char_length(site_url) <= 200))),
    CONSTRAINT itsm_connections_sites_check CHECK ((jsonb_typeof(sites) = 'array'::text)),
    CONSTRAINT itsm_connections_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'active'::text, 'needs_reauth'::text])))
);


--
-- Name: TABLE itsm_connections; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.itsm_connections IS 'Conexão da Organização com um ITSM (Jira Service Management ou ServiceNow).';


--
-- Name: itsm_oauth_states; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.itsm_oauth_states (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    user_id uuid NOT NULL,
    state_hash text NOT NULL,
    expires_at timestamp with time zone DEFAULT (now() + '00:10:00'::interval) NOT NULL,
    used_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT itsm_oauth_states_state_hash_check CHECK ((state_hash ~ '^[0-9a-f]{64}$'::text))
);


--
-- Name: knowledge_chunks; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.knowledge_chunks (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    document_id uuid NOT NULL,
    ordinal integer NOT NULL,
    content text NOT NULL,
    tokens integer NOT NULL,
    heading text,
    embedding extensions.vector,
    embedding_model text,
    metadata jsonb DEFAULT '{}'::jsonb NOT NULL,
    search_text tsvector GENERATED ALWAYS AS (to_tsvector('portuguese'::regconfig, ((COALESCE(heading, ''::text) || ' '::text) || content))) STORED,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT knowledge_chunks_check CHECK (((embedding IS NULL) = (embedding_model IS NULL))),
    CONSTRAINT knowledge_chunks_metadata_check CHECK ((jsonb_typeof(metadata) = 'object'::text)),
    CONSTRAINT knowledge_chunks_ordinal_check CHECK ((ordinal >= 0)),
    CONSTRAINT knowledge_chunks_tokens_check CHECK ((tokens > 0))
);


--
-- Name: TABLE knowledge_chunks; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.knowledge_chunks IS 'Fragmento de um documento da Base de conhecimento, com embedding e texto indexado.';


--
-- Name: knowledge_documents; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.knowledge_documents (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    title text NOT NULL,
    source text NOT NULL,
    storage_path text,
    incident_id uuid,
    content_type text,
    size_bytes bigint,
    status text DEFAULT 'pending'::text NOT NULL,
    chunk_count integer DEFAULT 0 NOT NULL,
    embedding_model text,
    reindex_queued_at timestamp with time zone,
    error text,
    created_by uuid DEFAULT auth.uid(),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    body text,
    CONSTRAINT knowledge_documents_body_check CHECK ((char_length(body) <= 100000)),
    CONSTRAINT knowledge_documents_check CHECK (((storage_path IS NULL) OR (split_part(storage_path, '/'::text, 1) = (tenant_id)::text))),
    CONSTRAINT knowledge_documents_check1 CHECK (((source = 'upload'::text) = (storage_path IS NOT NULL))),
    CONSTRAINT knowledge_documents_chunk_count_check CHECK ((chunk_count >= 0)),
    CONSTRAINT knowledge_documents_content_type_check CHECK ((content_type = ANY (ARRAY['application/pdf'::text, 'text/markdown'::text, 'text/plain'::text, 'application/vnd.openxmlformats-officedocument.wordprocessingml.document'::text]))),
    CONSTRAINT knowledge_documents_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT knowledge_documents_incident_body CHECK (((source = 'incident'::text) = (body IS NOT NULL))),
    CONSTRAINT knowledge_documents_size_bytes_check CHECK (((size_bytes >= 0) AND (size_bytes <= 20971520))),
    CONSTRAINT knowledge_documents_source_check CHECK ((source = ANY (ARRAY['upload'::text, 'incident'::text]))),
    CONSTRAINT knowledge_documents_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'indexing'::text, 'ready'::text, 'failed'::text]))),
    CONSTRAINT knowledge_documents_title_check CHECK (((char_length(btrim(title)) >= 1) AND (char_length(btrim(title)) <= 200)))
);


--
-- Name: TABLE knowledge_documents; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.knowledge_documents IS 'Documento da Base de conhecimento de uma Organização.';


--
-- Name: local_ai_settings; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.local_ai_settings (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    transport text NOT NULL,
    agent_id uuid,
    endpoint_url text,
    model text NOT NULL,
    timeout_seconds integer DEFAULT 120 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT local_ai_settings_check CHECK (((transport = 'agent'::text) = (agent_id IS NOT NULL))),
    CONSTRAINT local_ai_settings_check1 CHECK (((transport = 'private_endpoint'::text) = (endpoint_url IS NOT NULL))),
    CONSTRAINT local_ai_settings_endpoint_url_check CHECK (((endpoint_url ~ '^https://[^/@\s]+(/[^\s]*)?$'::text) AND (char_length(endpoint_url) <= 300))),
    CONSTRAINT local_ai_settings_model_check CHECK (((char_length(btrim(model)) >= 1) AND (char_length(btrim(model)) <= 120))),
    CONSTRAINT local_ai_settings_timeout_seconds_check CHECK (((timeout_seconds >= 10) AND (timeout_seconds <= 600))),
    CONSTRAINT local_ai_settings_transport_check CHECK ((transport = ANY (ARRAY['agent'::text, 'private_endpoint'::text])))
);


--
-- Name: TABLE local_ai_settings; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.local_ai_settings IS 'Modelo local da Organização: pelo agente ou por endpoint privado (ADR-0019).';


--
-- Name: local_llm_requests; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.local_llm_requests (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    agent_id uuid NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    request jsonb NOT NULL,
    response jsonb,
    error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    claimed_at timestamp with time zone,
    completed_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT local_llm_requests_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT local_llm_requests_request_check CHECK ((jsonb_typeof(request) = 'object'::text)),
    CONSTRAINT local_llm_requests_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'claimed'::text, 'done'::text, 'failed'::text])))
);


--
-- Name: TABLE local_llm_requests; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.local_llm_requests IS 'Fila curta de pedidos ao modelo local pelo agente; a linha sai ao ser lida.';


--
-- Name: membership_removals; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.membership_removals (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    user_id uuid NOT NULL,
    removed_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE membership_removals; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.membership_removals IS 'Quem é do jayv-coder mas não entra sozinho no Soren: saiu pelo Soren ou já estava de fora quando o acesso automático chegou.';


--
-- Name: notification_channels; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.notification_channels (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    type text NOT NULL,
    name text NOT NULL,
    config jsonb DEFAULT '{}'::jsonb NOT NULL,
    secret_id uuid,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT notification_channels_check CHECK (((type = ANY (ARRAY['slack'::text, 'teams'::text])) = (secret_id IS NOT NULL))),
    CONSTRAINT notification_channels_config_check CHECK ((jsonb_typeof(config) = 'object'::text)),
    CONSTRAINT notification_channels_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT notification_channels_type_check CHECK ((type = ANY (ARRAY['email'::text, 'slack'::text, 'teams'::text, 'webpush'::text, 'jira'::text, 'servicenow'::text])))
);


--
-- Name: TABLE notification_channels; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.notification_channels IS 'Canal de notificação da Organização (e-mail, Slack, Teams, push).';


--
-- Name: notification_deliveries; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.notification_deliveries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    rule_id uuid,
    channel_id uuid,
    subject text NOT NULL,
    status text NOT NULL,
    error text,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT notification_deliveries_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT notification_deliveries_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'sent'::text, 'failed'::text, 'suppressed'::text, 'quiet'::text]))),
    CONSTRAINT notification_deliveries_subject_check CHECK (((char_length(subject) >= 1) AND (char_length(subject) <= 200)))
);


--
-- Name: TABLE notification_deliveries; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.notification_deliveries IS 'Entrega de notificação por canal, com o motivo de não ter saído.';


--
-- Name: outbox_messages; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.outbox_messages (
    id bigint NOT NULL,
    tenant_id uuid NOT NULL,
    topic text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    published_at timestamp with time zone,
    attempts integer DEFAULT 0 NOT NULL,
    traceparent text,
    CONSTRAINT outbox_messages_topic_check CHECK ((topic ~ '^[a-z]+(\.[a-z]+)+$'::text)),
    CONSTRAINT outbox_messages_traceparent_check CHECK ((traceparent ~ '^[0-9a-f]{2}-[0-9a-f]{32}-[0-9a-f]{16}-[0-9a-f]{2}$'::text))
);


--
-- Name: TABLE outbox_messages; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.outbox_messages IS 'Mensagens a publicar no Pub/Sub; só a plataforma lê e escreve.';


--
-- Name: outbox_messages_id_seq; Type: SEQUENCE; Schema: soren; Owner: -
--

ALTER TABLE soren.outbox_messages ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME soren.outbox_messages_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: plan_limits; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.plan_limits (
    plan text NOT NULL,
    resource text NOT NULL,
    period text NOT NULL,
    "limit" bigint NOT NULL,
    CONSTRAINT plan_limits_limit_check CHECK (("limit" > 0)),
    CONSTRAINT plan_limits_period_check CHECK ((period = ANY (ARRAY['month'::text, 'none'::text]))),
    CONSTRAINT plan_limits_plan_check CHECK ((plan = ANY (ARRAY['pilot'::text, 'professional'::text, 'enterprise'::text]))),
    CONSTRAINT plan_limits_resource_check CHECK ((resource = ANY (ARRAY['events_ingested'::text, 'diagnoses_llm'::text, 'storage_bytes'::text, 'connectors_active'::text, 'members'::text])))
);


--
-- Name: TABLE plan_limits; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.plan_limits IS 'Limite de cada recurso por plano (mensal ou absoluto).';


--
-- Name: platform_jobs; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.platform_jobs (
    name text NOT NULL,
    last_success_at timestamp with time zone NOT NULL,
    details jsonb DEFAULT '{}'::jsonb NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT platform_jobs_details_check CHECK ((jsonb_typeof(details) = 'object'::text)),
    CONSTRAINT platform_jobs_name_check CHECK ((name ~ '^[a-z][a-z0-9_]{2,59}$'::text))
);


--
-- Name: TABLE platform_jobs; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.platform_jobs IS 'Última execução bem-sucedida de cada job de plataforma.';


--
-- Name: push_subscriptions; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.push_subscriptions (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid DEFAULT soren.current_tenant_id() NOT NULL,
    user_id uuid DEFAULT auth.uid() NOT NULL,
    endpoint text NOT NULL,
    p256dh text NOT NULL,
    auth text NOT NULL,
    user_agent text,
    last_success_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT push_subscriptions_auth_check CHECK (((char_length(auth) >= 10) AND (char_length(auth) <= 100))),
    CONSTRAINT push_subscriptions_endpoint_check CHECK (((endpoint ~ '^https://'::text) AND (char_length(endpoint) <= 1000))),
    CONSTRAINT push_subscriptions_p256dh_check CHECK (((char_length(p256dh) >= 40) AND (char_length(p256dh) <= 200))),
    CONSTRAINT push_subscriptions_user_agent_check CHECK ((char_length(user_agent) <= 300))
);


--
-- Name: TABLE push_subscriptions; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.push_subscriptions IS 'Assinatura de Web Push de um aparelho do Usuário.';


--
-- Name: raw_log_objects; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.raw_log_objects (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    storage_path text NOT NULL,
    sha256 text NOT NULL,
    size_bytes bigint NOT NULL,
    source text NOT NULL,
    expires_at timestamp with time zone DEFAULT (now() + '30 days'::interval) NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT raw_log_objects_check CHECK ((split_part(storage_path, '/'::text, 1) = (tenant_id)::text)),
    CONSTRAINT raw_log_objects_sha256_check CHECK ((sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT raw_log_objects_size_bytes_check CHECK (((size_bytes >= 0) AND (size_bytes <= 52428800))),
    CONSTRAINT raw_log_objects_source_check CHECK ((source = ANY (ARRAY['import'::text, 'connector'::text, 'api'::text])))
);


--
-- Name: TABLE raw_log_objects; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.raw_log_objects IS 'Log bruto no Storage (bucket soren-raw-logs), antes da Sanitização.';


--
-- Name: reports; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.reports (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    incident_id uuid NOT NULL,
    diagnosis_id uuid,
    format text NOT NULL,
    include_timeline boolean DEFAULT false NOT NULL,
    include_event_excerpts boolean DEFAULT false NOT NULL,
    status text DEFAULT 'queued'::text NOT NULL,
    storage_path text,
    size_bytes bigint,
    content_sha256 text,
    error text,
    attempts integer DEFAULT 0 NOT NULL,
    processing_key text NOT NULL,
    requested_by uuid,
    completed_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT reports_attempts_check CHECK ((attempts >= 0)),
    CONSTRAINT reports_check CHECK (((status <> 'ready'::text) OR ((storage_path IS NOT NULL) AND (content_sha256 IS NOT NULL)))),
    CONSTRAINT reports_content_sha256_check CHECK ((content_sha256 ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT reports_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT reports_format_check CHECK ((format = ANY (ARRAY['pdf'::text, 'md'::text]))),
    CONSTRAINT reports_processing_key_check CHECK (((char_length(processing_key) >= 1) AND (char_length(processing_key) <= 200))),
    CONSTRAINT reports_size_bytes_check CHECK ((size_bytes >= 0)),
    CONSTRAINT reports_status_check CHECK ((status = ANY (ARRAY['queued'::text, 'running'::text, 'ready'::text, 'failed'::text]))),
    CONSTRAINT reports_storage_path_check CHECK ((char_length(storage_path) <= 300))
);


--
-- Name: TABLE reports; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.reports IS 'Relatório técnico gerado (arquivo no bucket soren-reports).';


--
-- Name: retention_policies; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.retention_policies (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    data_class text NOT NULL,
    days integer NOT NULL,
    updated_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT retention_policies_data_class_check CHECK ((data_class = ANY (ARRAY['raw_logs'::text, 'events'::text, 'incidents'::text, 'audit'::text]))),
    CONSTRAINT retention_policies_days_check CHECK ((days > 0))
);


--
-- Name: TABLE retention_policies; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.retention_policies IS 'Retenção da Organização por classe de dado (sem linha = padrão do PRD).';


--
-- Name: rule_definitions; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.rule_definitions (
    code text NOT NULL,
    version text NOT NULL,
    category text NOT NULL,
    severity_hint text NOT NULL,
    description text NOT NULL,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT rule_definitions_severity_hint_check CHECK ((severity_hint = ANY (ARRAY['low'::text, 'medium'::text, 'high'::text, 'critical'::text])))
);


--
-- Name: TABLE rule_definitions; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.rule_definitions IS 'Versões das Regras determinísticas (catálogo global, só leitura).';


--
-- Name: rule_matches; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.rule_matches (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    execution_id uuid NOT NULL,
    rule_code text NOT NULL,
    rule_version text NOT NULL,
    matched_event_ids uuid[] NOT NULL,
    details jsonb DEFAULT '{}'::jsonb NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT rule_matches_details_check CHECK ((jsonb_typeof(details) = 'object'::text)),
    CONSTRAINT rule_matches_matched_event_ids_check CHECK ((cardinality(matched_event_ids) > 0))
);


--
-- Name: TABLE rule_matches; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.rule_matches IS 'Regra que disparou numa Execução, com a versão e os Eventos que provam o sintoma.';


--
-- Name: sanitization_rules; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.sanitization_rules (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    extra_patterns jsonb DEFAULT '{}'::jsonb NOT NULL,
    detect_ips boolean DEFAULT true NOT NULL,
    allow_private_ips boolean DEFAULT false NOT NULL,
    updated_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT sanitization_rules_extra_patterns_check CHECK ((jsonb_typeof(extra_patterns) = 'object'::text))
);


--
-- Name: TABLE sanitization_rules; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.sanitization_rules IS 'Padrões extras de Sanitização e tratamento de IPs da Organização (#13).';


--
-- Name: sso_connections; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.sso_connections (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    status text DEFAULT 'pending_platform'::text NOT NULL,
    metadata_url text NOT NULL,
    provider_id uuid,
    require_sso boolean DEFAULT false NOT NULL,
    default_role text,
    scim_token_hash text,
    last_error text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT sso_connections_default_role_check CHECK ((default_role = ANY (ARRAY['admin'::text, 'analyst'::text, 'viewer'::text]))),
    CONSTRAINT sso_connections_last_error_check CHECK ((char_length(last_error) <= 500)),
    CONSTRAINT sso_connections_metadata_url_check CHECK (((metadata_url ~ '^https://[^\s@]+$'::text) AND (char_length(metadata_url) <= 500))),
    CONSTRAINT sso_connections_scim_token_hash_check CHECK ((scim_token_hash ~ '^[0-9a-f]{64}$'::text)),
    CONSTRAINT sso_connections_status_check CHECK ((status = ANY (ARRAY['pending_platform'::text, 'active'::text, 'error'::text])))
);


--
-- Name: TABLE sso_connections; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.sso_connections IS 'Conexão SAML 2.0 da Organização com o IdP (Entra ID, Okta, Google Workspace).';


--
-- Name: sso_domains; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.sso_domains (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    domain text NOT NULL,
    token text DEFAULT encode(extensions.gen_random_bytes(16), 'hex'::text) NOT NULL,
    verified_at timestamp with time zone,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT sso_domains_domain_check CHECK (((domain ~ '^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$'::text) AND (char_length(domain) <= 253)))
);


--
-- Name: TABLE sso_domains; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.sso_domains IS 'Domínio de e-mail da Organização no SSO, verificado por TXT de DNS.';


--
-- Name: sso_group_roles; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.sso_group_roles (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    group_name text NOT NULL,
    role text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT sso_group_roles_group_name_check CHECK (((char_length(btrim(group_name)) >= 1) AND (char_length(btrim(group_name)) <= 200))),
    CONSTRAINT sso_group_roles_role_check CHECK ((role = ANY (ARRAY['admin'::text, 'analyst'::text, 'viewer'::text])))
);


--
-- Name: TABLE sso_group_roles; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.sso_group_roles IS 'Mapeamento grupo do IdP (atributo groups) → Papel no JIT.';


--
-- Name: sso_scim_users; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.sso_scim_users (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    user_name text NOT NULL,
    external_id text,
    active boolean DEFAULT true NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT sso_scim_users_external_id_check CHECK ((char_length(external_id) <= 200)),
    CONSTRAINT sso_scim_users_user_name_check CHECK (((user_name = lower(user_name)) AND ((char_length(user_name) >= 3) AND (char_length(user_name) <= 320))))
);


--
-- Name: TABLE sso_scim_users; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.sso_scim_users IS 'Usuários provisionados pelo SCIM 2.0 do IdP (desprovisionamento automático).';


--
-- Name: tenants; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.tenants (
    id uuid NOT NULL,
    plan text DEFAULT 'pilot'::text NOT NULL,
    llm_provider text DEFAULT 'anthropic'::text NOT NULL,
    status text DEFAULT 'active'::text NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    segment text,
    dpa_accepted_at timestamp with time zone,
    mttr_baseline_minutes integer,
    auto_diagnose_critical boolean DEFAULT false NOT NULL,
    llm_enabled boolean DEFAULT true NOT NULL,
    deletion_requested_at timestamp with time zone,
    deletion_requested_by uuid,
    deletion_scheduled_for timestamp with time zone,
    quota_tolerance numeric(4,2) DEFAULT 1.10 NOT NULL,
    ai_profile text DEFAULT 'standard'::text NOT NULL,
    ai_project text,
    require_mfa boolean DEFAULT false NOT NULL,
    raw_log_download_roles text[] DEFAULT ARRAY['owner'::text, 'admin'::text, 'analyst'::text] NOT NULL,
    report_download_roles text[] DEFAULT ARRAY['owner'::text, 'admin'::text, 'analyst'::text, 'viewer'::text] NOT NULL,
    CONSTRAINT tenants_ai_profile_check CHECK ((ai_profile = ANY (ARRAY['standard'::text, 'br_region'::text, 'dedicated'::text, 'local'::text]))),
    CONSTRAINT tenants_ai_profile_provider_check CHECK ((((ai_profile = 'standard'::text) AND (llm_provider = 'anthropic'::text)) OR ((ai_profile = 'br_region'::text) AND (llm_provider = 'vertex'::text)) OR ((ai_profile = 'dedicated'::text) AND (llm_provider = 'vertex_dedicated'::text)) OR ((ai_profile = 'local'::text) AND (llm_provider = 'local'::text)))),
    CONSTRAINT tenants_ai_project_check CHECK ((ai_project ~ '^[a-z][a-z0-9-]{4,28}[a-z0-9]$'::text)),
    CONSTRAINT tenants_ai_project_dedicated_check CHECK (((ai_profile = 'dedicated'::text) OR (ai_project IS NULL))),
    CONSTRAINT tenants_deletion_dates CHECK (((deletion_requested_at IS NULL) = (deletion_scheduled_for IS NULL))),
    CONSTRAINT tenants_llm_provider_check CHECK ((llm_provider = ANY (ARRAY['anthropic'::text, 'vertex'::text, 'vertex_dedicated'::text, 'local'::text]))),
    CONSTRAINT tenants_mttr_baseline_minutes_check CHECK (((mttr_baseline_minutes IS NULL) OR (mttr_baseline_minutes > 0))),
    CONSTRAINT tenants_plan_check CHECK ((plan = ANY (ARRAY['pilot'::text, 'professional'::text, 'enterprise'::text]))),
    CONSTRAINT tenants_quota_tolerance_check CHECK (((quota_tolerance >= (1)::numeric) AND (quota_tolerance <= (2)::numeric))),
    CONSTRAINT tenants_raw_log_download_roles_check CHECK (((raw_log_download_roles <@ ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AND ('owner'::text = ANY (raw_log_download_roles)))),
    CONSTRAINT tenants_report_download_roles_check CHECK (((report_download_roles <@ ARRAY['owner'::text, 'admin'::text, 'analyst'::text, 'viewer'::text]) AND ('owner'::text = ANY (report_download_roles)))),
    CONSTRAINT tenants_segment_check CHECK (((char_length(segment) >= 2) AND (char_length(segment) <= 80))),
    CONSTRAINT tenants_status_check CHECK ((status = ANY (ARRAY['active'::text, 'suspended'::text, 'deleted'::text])))
);


--
-- Name: TABLE tenants; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.tenants IS 'Organizações habilitadas no Soren: a unidade de isolamento de dados.';


--
-- Name: COLUMN tenants.mttr_baseline_minutes; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON COLUMN soren.tenants.mttr_baseline_minutes IS 'MTTR de referência do piloto, em minutos: o Dashboard mostra a variação contra ele.';


--
-- Name: COLUMN tenants.auto_diagnose_critical; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON COLUMN soren.tenants.auto_diagnose_critical IS 'Diagnóstico híbrido automático ao abrir Incidente crítico (desligado por padrão).';


--
-- Name: COLUMN tenants.require_mfa; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON COLUMN soren.tenants.require_mfa IS 'Exige o second factor (aal2) de todos os Papéis para ler e gravar na Organização (#49).';


--
-- Name: COLUMN tenants.raw_log_download_roles; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON COLUMN soren.tenants.raw_log_download_roles IS 'Papéis que baixam o Log bruto (#49). Subconjunto de Owner, Admin e Analyst, sempre com o Owner.';


--
-- Name: COLUMN tenants.report_download_roles; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON COLUMN soren.tenants.report_download_roles IS 'Papéis que baixam e compartilham o relatório técnico (#49). Sempre com o Owner.';


--
-- Name: usage_alerts; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.usage_alerts (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    resource text NOT NULL,
    period_start date NOT NULL,
    threshold integer NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT usage_alerts_threshold_check CHECK ((threshold = ANY (ARRAY[80, 100])))
);


--
-- Name: TABLE usage_alerts; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.usage_alerts IS 'Avisos de Cota já enviados (80% e 100%).';


--
-- Name: usage_deltas; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.usage_deltas (
    id bigint NOT NULL,
    tenant_id uuid NOT NULL,
    resource text NOT NULL,
    period_start date NOT NULL,
    amount bigint NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT usage_deltas_amount_check CHECK ((amount > 0)),
    CONSTRAINT usage_deltas_resource_check CHECK ((resource = 'events_ingested'::text))
);


--
-- Name: TABLE usage_deltas; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.usage_deltas IS 'Consumo ainda não somado em usage_records (só insert).';


--
-- Name: usage_deltas_id_seq; Type: SEQUENCE; Schema: soren; Owner: -
--

ALTER TABLE soren.usage_deltas ALTER COLUMN id ADD GENERATED ALWAYS AS IDENTITY (
    SEQUENCE NAME soren.usage_deltas_id_seq
    START WITH 1
    INCREMENT BY 1
    NO MINVALUE
    NO MAXVALUE
    CACHE 1
);


--
-- Name: usage_llm; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.usage_llm (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    diagnosis_id uuid,
    provider text NOT NULL,
    model text,
    input_tokens integer DEFAULT 0 NOT NULL,
    output_tokens integer DEFAULT 0 NOT NULL,
    cost_estimate numeric(12,6),
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT usage_llm_input_tokens_check CHECK ((input_tokens >= 0)),
    CONSTRAINT usage_llm_output_tokens_check CHECK ((output_tokens >= 0))
);


--
-- Name: TABLE usage_llm; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.usage_llm IS 'Tokens de LLM por Diagnóstico.';


--
-- Name: usage_records; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.usage_records (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    resource text NOT NULL,
    period_start date NOT NULL,
    quantity bigint DEFAULT 0 NOT NULL,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT usage_records_quantity_check CHECK ((quantity >= 0)),
    CONSTRAINT usage_records_resource_check CHECK ((resource = ANY (ARRAY['events_ingested'::text, 'diagnoses_llm'::text, 'storage_bytes'::text])))
);


--
-- Name: TABLE usage_records; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.usage_records IS 'Consumo da Organização por recurso e período.';


--
-- Name: user_active_tenant; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.user_active_tenant (
    user_id uuid NOT NULL,
    tenant_id uuid NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL
);


--
-- Name: TABLE user_active_tenant; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.user_active_tenant IS 'Organização ativa de cada Usuário: origem das claims do JWT.';


--
-- Name: webhook_deliveries; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.webhook_deliveries (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    webhook_id uuid NOT NULL,
    event text NOT NULL,
    subject jsonb NOT NULL,
    body jsonb,
    status text DEFAULT 'pending'::text NOT NULL,
    attempts integer DEFAULT 0 NOT NULL,
    next_attempt_at timestamp with time zone DEFAULT now(),
    response_status integer,
    latency_ms integer,
    response_excerpt text,
    error text,
    resent_from uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    delivered_at timestamp with time zone,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT webhook_deliveries_attempts_check CHECK ((attempts >= 0)),
    CONSTRAINT webhook_deliveries_error_check CHECK ((char_length(error) <= 500)),
    CONSTRAINT webhook_deliveries_latency_ms_check CHECK ((latency_ms >= 0)),
    CONSTRAINT webhook_deliveries_response_excerpt_check CHECK ((char_length(response_excerpt) <= 1024)),
    CONSTRAINT webhook_deliveries_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'succeeded'::text, 'failed'::text, 'abandoned'::text]))),
    CONSTRAINT webhook_deliveries_subject_check CHECK ((jsonb_typeof(subject) = 'object'::text))
);


--
-- Name: TABLE webhook_deliveries; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.webhook_deliveries IS 'Entrega de um evento a um webhook, com as tentativas.';


--
-- Name: webhooks; Type: TABLE; Schema: soren; Owner: -
--

CREATE TABLE soren.webhooks (
    id uuid DEFAULT gen_random_uuid() NOT NULL,
    tenant_id uuid NOT NULL,
    name text NOT NULL,
    url text NOT NULL,
    events text[] NOT NULL,
    secret_id uuid NOT NULL,
    enabled boolean DEFAULT true NOT NULL,
    failure_count integer DEFAULT 0 NOT NULL,
    last_status integer,
    last_delivery_at timestamp with time zone,
    disabled_reason text,
    created_by uuid,
    created_at timestamp with time zone DEFAULT now() NOT NULL,
    updated_at timestamp with time zone DEFAULT now() NOT NULL,
    CONSTRAINT webhooks_disabled_reason_check CHECK ((char_length(disabled_reason) <= 200)),
    CONSTRAINT webhooks_events_check CHECK ((((cardinality(events) >= 1) AND (cardinality(events) <= 5)) AND (events <@ ARRAY['incident.opened'::text, 'incident.updated'::text, 'incident.resolved'::text, 'diagnosis.published'::text, 'diagnosis.reviewed'::text]))),
    CONSTRAINT webhooks_failure_count_check CHECK ((failure_count >= 0)),
    CONSTRAINT webhooks_name_check CHECK (((char_length(btrim(name)) >= 2) AND (char_length(btrim(name)) <= 80))),
    CONSTRAINT webhooks_url_check CHECK (((url ~ '^https://'::text) AND (char_length(url) <= 1000)))
);


--
-- Name: TABLE webhooks; Type: COMMENT; Schema: soren; Owner: -
--

COMMENT ON TABLE soren.webhooks IS 'Webhook de saída assinado da Organização.';


--
-- Name: audit_logs_2026_10; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2026_10 FOR VALUES FROM ('2026-10-01 00:00:00+00') TO ('2026-11-01 00:00:00+00');


--
-- Name: audit_logs_2026_11; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2026_11 FOR VALUES FROM ('2026-11-01 00:00:00+00') TO ('2026-12-01 00:00:00+00');


--
-- Name: audit_logs_2026_12; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2026_12 FOR VALUES FROM ('2026-12-01 00:00:00+00') TO ('2027-01-01 00:00:00+00');


--
-- Name: audit_logs_2027_01; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_01 FOR VALUES FROM ('2027-01-01 00:00:00+00') TO ('2027-02-01 00:00:00+00');


--
-- Name: audit_logs_2027_02; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_02 FOR VALUES FROM ('2027-02-01 00:00:00+00') TO ('2027-03-01 00:00:00+00');


--
-- Name: audit_logs_2027_03; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_03 FOR VALUES FROM ('2027-03-01 00:00:00+00') TO ('2027-04-01 00:00:00+00');


--
-- Name: audit_logs_2027_04; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_04 FOR VALUES FROM ('2027-04-01 00:00:00+00') TO ('2027-05-01 00:00:00+00');


--
-- Name: audit_logs_2027_05; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_05 FOR VALUES FROM ('2027-05-01 00:00:00+00') TO ('2027-06-01 00:00:00+00');


--
-- Name: audit_logs_2027_06; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_06 FOR VALUES FROM ('2027-06-01 00:00:00+00') TO ('2027-07-01 00:00:00+00');


--
-- Name: audit_logs_2027_07; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_07 FOR VALUES FROM ('2027-07-01 00:00:00+00') TO ('2027-08-01 00:00:00+00');


--
-- Name: audit_logs_2027_08; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_08 FOR VALUES FROM ('2027-08-01 00:00:00+00') TO ('2027-09-01 00:00:00+00');


--
-- Name: audit_logs_2027_09; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_09 FOR VALUES FROM ('2027-09-01 00:00:00+00') TO ('2027-10-01 00:00:00+00');


--
-- Name: audit_logs_2027_10; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_10 FOR VALUES FROM ('2027-10-01 00:00:00+00') TO ('2027-11-01 00:00:00+00');


--
-- Name: audit_logs_2027_11; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_11 FOR VALUES FROM ('2027-11-01 00:00:00+00') TO ('2027-12-01 00:00:00+00');


--
-- Name: audit_logs_2027_12; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_2027_12 FOR VALUES FROM ('2027-12-01 00:00:00+00') TO ('2028-01-01 00:00:00+00');


--
-- Name: audit_logs_default; Type: TABLE ATTACH; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ATTACH PARTITION soren.audit_logs_default DEFAULT;


--
-- Name: audit_logs id; Type: DEFAULT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs ALTER COLUMN id SET DEFAULT nextval('soren.audit_log_ids'::regclass);


--
-- Name: admins admins_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.admins
    ADD CONSTRAINT admins_pkey PRIMARY KEY (user_id);


--
-- Name: organization_invites organization_invites_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organization_invites
    ADD CONSTRAINT organization_invites_pkey PRIMARY KEY (id);


--
-- Name: organization_members organization_members_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organization_members
    ADD CONSTRAINT organization_members_pkey PRIMARY KEY (org_id, user_id);


--
-- Name: organizations organizations_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organizations
    ADD CONSTRAINT organizations_pkey PRIMARY KEY (id);


--
-- Name: organizations organizations_slug_key; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organizations
    ADD CONSTRAINT organizations_slug_key UNIQUE (slug);


--
-- Name: profiles profiles_pkey; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_pkey PRIMARY KEY (user_id);


--
-- Name: profiles profiles_username_unique; Type: CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_username_unique UNIQUE (username);


--
-- Name: agents agents_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.agents
    ADD CONSTRAINT agents_pkey PRIMARY KEY (id);


--
-- Name: agents agents_registration_token_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.agents
    ADD CONSTRAINT agents_registration_token_hash_key UNIQUE (registration_token_hash);


--
-- Name: agents agents_secret_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.agents
    ADD CONSTRAINT agents_secret_hash_key UNIQUE (secret_hash);


--
-- Name: agents agents_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.agents
    ADD CONSTRAINT agents_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: ai_profile_checks ai_profile_checks_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ai_profile_checks
    ADD CONSTRAINT ai_profile_checks_pkey PRIMARY KEY (id);


--
-- Name: alert_preferences alert_preferences_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_preferences
    ADD CONSTRAINT alert_preferences_pkey PRIMARY KEY (tenant_id, user_id);


--
-- Name: alert_preferences alert_preferences_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_preferences
    ADD CONSTRAINT alert_preferences_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: alert_rules alert_rules_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_rules
    ADD CONSTRAINT alert_rules_pkey PRIMARY KEY (id);


--
-- Name: alert_rules alert_rules_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_rules
    ADD CONSTRAINT alert_rules_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: alert_rules alert_rules_tenant_id_name_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_rules
    ADD CONSTRAINT alert_rules_tenant_id_name_key UNIQUE (tenant_id, name);


--
-- Name: audit_logs audit_logs_pkey1; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs
    ADD CONSTRAINT audit_logs_pkey1 PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2026_10 audit_logs_2026_10_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2026_10
    ADD CONSTRAINT audit_logs_2026_10_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2026_11 audit_logs_2026_11_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2026_11
    ADD CONSTRAINT audit_logs_2026_11_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2026_12 audit_logs_2026_12_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2026_12
    ADD CONSTRAINT audit_logs_2026_12_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_01 audit_logs_2027_01_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_01
    ADD CONSTRAINT audit_logs_2027_01_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_02 audit_logs_2027_02_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_02
    ADD CONSTRAINT audit_logs_2027_02_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_03 audit_logs_2027_03_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_03
    ADD CONSTRAINT audit_logs_2027_03_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_04 audit_logs_2027_04_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_04
    ADD CONSTRAINT audit_logs_2027_04_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_05 audit_logs_2027_05_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_05
    ADD CONSTRAINT audit_logs_2027_05_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_06 audit_logs_2027_06_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_06
    ADD CONSTRAINT audit_logs_2027_06_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_07 audit_logs_2027_07_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_07
    ADD CONSTRAINT audit_logs_2027_07_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_08 audit_logs_2027_08_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_08
    ADD CONSTRAINT audit_logs_2027_08_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_09 audit_logs_2027_09_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_09
    ADD CONSTRAINT audit_logs_2027_09_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_10 audit_logs_2027_10_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_10
    ADD CONSTRAINT audit_logs_2027_10_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_11 audit_logs_2027_11_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_11
    ADD CONSTRAINT audit_logs_2027_11_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_2027_12 audit_logs_2027_12_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_2027_12
    ADD CONSTRAINT audit_logs_2027_12_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: audit_logs_default audit_logs_default_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.audit_logs_default
    ADD CONSTRAINT audit_logs_default_pkey PRIMARY KEY (tenant_id, id, occurred_at);


--
-- Name: connector_syncs connector_syncs_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connector_syncs
    ADD CONSTRAINT connector_syncs_pkey PRIMARY KEY (id);


--
-- Name: connector_syncs connector_syncs_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connector_syncs
    ADD CONSTRAINT connector_syncs_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: connectors connectors_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connectors
    ADD CONSTRAINT connectors_pkey PRIMARY KEY (id);


--
-- Name: connectors connectors_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connectors
    ADD CONSTRAINT connectors_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: correlation_mappings correlation_mappings_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.correlation_mappings
    ADD CONSTRAINT correlation_mappings_pkey PRIMARY KEY (id);


--
-- Name: correlation_mappings correlation_mappings_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.correlation_mappings
    ADD CONSTRAINT correlation_mappings_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: correlation_mappings correlation_mappings_tenant_id_integration_id_name_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.correlation_mappings
    ADD CONSTRAINT correlation_mappings_tenant_id_integration_id_name_key UNIQUE (tenant_id, integration_id, name);


--
-- Name: deletion_receipts deletion_receipts_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.deletion_receipts
    ADD CONSTRAINT deletion_receipts_pkey PRIMARY KEY (id);


--
-- Name: deletion_receipts deletion_receipts_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.deletion_receipts
    ADD CONSTRAINT deletion_receipts_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: diagnoses diagnoses_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnoses
    ADD CONSTRAINT diagnoses_pkey PRIMARY KEY (id);


--
-- Name: diagnoses diagnoses_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnoses
    ADD CONSTRAINT diagnoses_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: diagnoses diagnoses_tenant_id_incident_id_version_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnoses
    ADD CONSTRAINT diagnoses_tenant_id_incident_id_version_key UNIQUE (tenant_id, incident_id, version);


--
-- Name: diagnoses diagnoses_tenant_id_processing_key_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnoses
    ADD CONSTRAINT diagnoses_tenant_id_processing_key_key UNIQUE (tenant_id, processing_key);


--
-- Name: diagnosis_evidence diagnosis_evidence_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_pkey PRIMARY KEY (id);


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_diagnosis_id_rank_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_diagnosis_id_rank_key UNIQUE (tenant_id, diagnosis_id, rank);


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: diagnosis_feedback diagnosis_feedback_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_feedback
    ADD CONSTRAINT diagnosis_feedback_pkey PRIMARY KEY (id);


--
-- Name: diagnosis_feedback diagnosis_feedback_tenant_id_diagnosis_id_reviewer_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_feedback
    ADD CONSTRAINT diagnosis_feedback_tenant_id_diagnosis_id_reviewer_id_key UNIQUE (tenant_id, diagnosis_id, reviewer_id);


--
-- Name: diagnosis_feedback diagnosis_feedback_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_feedback
    ADD CONSTRAINT diagnosis_feedback_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_hypotheses
    ADD CONSTRAINT diagnosis_hypotheses_pkey PRIMARY KEY (id);


--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_tenant_id_diagnosis_id_rank_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_hypotheses
    ADD CONSTRAINT diagnosis_hypotheses_tenant_id_diagnosis_id_rank_key UNIQUE (tenant_id, diagnosis_id, rank);


--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_hypotheses
    ADD CONSTRAINT diagnosis_hypotheses_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: diagnosis_recommendations diagnosis_recommendations_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_recommendations
    ADD CONSTRAINT diagnosis_recommendations_pkey PRIMARY KEY (id);


--
-- Name: diagnosis_recommendations diagnosis_recommendations_tenant_id_diagnosis_id_rank_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_recommendations
    ADD CONSTRAINT diagnosis_recommendations_tenant_id_diagnosis_id_rank_key UNIQUE (tenant_id, diagnosis_id, rank);


--
-- Name: diagnosis_recommendations diagnosis_recommendations_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_recommendations
    ADD CONSTRAINT diagnosis_recommendations_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: enrichments enrichments_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.enrichments
    ADD CONSTRAINT enrichments_pkey PRIMARY KEY (id);


--
-- Name: enrichments enrichments_tenant_id_diagnosis_id_mapping_id_reference_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.enrichments
    ADD CONSTRAINT enrichments_tenant_id_diagnosis_id_mapping_id_reference_key UNIQUE (tenant_id, diagnosis_id, mapping_id, reference);


--
-- Name: enrichments enrichments_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.enrichments
    ADD CONSTRAINT enrichments_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: events events_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.events
    ADD CONSTRAINT events_pkey PRIMARY KEY (tenant_id, id, "timestamp");


--
-- Name: events events_tenant_id_dedup_key_timestamp_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.events
    ADD CONSTRAINT events_tenant_id_dedup_key_timestamp_key UNIQUE (tenant_id, dedup_key, "timestamp");


--
-- Name: execution_merges execution_merges_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_merges
    ADD CONSTRAINT execution_merges_pkey PRIMARY KEY (id);


--
-- Name: execution_merges execution_merges_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_merges
    ADD CONSTRAINT execution_merges_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: execution_stats_dirty execution_stats_dirty_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_stats_dirty
    ADD CONSTRAINT execution_stats_dirty_pkey PRIMARY KEY (tenant_id, integration_id, hour);


--
-- Name: execution_stats_hourly execution_stats_hourly_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_stats_hourly
    ADD CONSTRAINT execution_stats_hourly_pkey PRIMARY KEY (id);


--
-- Name: execution_stats_hourly execution_stats_hourly_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_stats_hourly
    ADD CONSTRAINT execution_stats_hourly_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: execution_stats_hourly execution_stats_hourly_tenant_id_integration_id_hour_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_stats_hourly
    ADD CONSTRAINT execution_stats_hourly_tenant_id_integration_id_hour_key UNIQUE (tenant_id, integration_id, hour);


--
-- Name: executions executions_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.executions
    ADD CONSTRAINT executions_pkey PRIMARY KEY (id);


--
-- Name: executions executions_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.executions
    ADD CONSTRAINT executions_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: global_knowledge_chunks global_knowledge_chunks_document_id_ordinal_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.global_knowledge_chunks
    ADD CONSTRAINT global_knowledge_chunks_document_id_ordinal_key UNIQUE (document_id, ordinal);


--
-- Name: global_knowledge_chunks global_knowledge_chunks_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.global_knowledge_chunks
    ADD CONSTRAINT global_knowledge_chunks_pkey PRIMARY KEY (id);


--
-- Name: global_knowledge_documents global_knowledge_documents_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.global_knowledge_documents
    ADD CONSTRAINT global_knowledge_documents_pkey PRIMARY KEY (id);


--
-- Name: global_knowledge_documents global_knowledge_documents_slug_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.global_knowledge_documents
    ADD CONSTRAINT global_knowledge_documents_slug_key UNIQUE (slug);


--
-- Name: idempotency_keys idempotency_keys_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.idempotency_keys
    ADD CONSTRAINT idempotency_keys_pkey PRIMARY KEY (tenant_id, user_id, key);


--
-- Name: idempotency_keys idempotency_keys_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.idempotency_keys
    ADD CONSTRAINT idempotency_keys_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: import_mappings import_mappings_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_mappings
    ADD CONSTRAINT import_mappings_pkey PRIMARY KEY (id);


--
-- Name: import_mappings import_mappings_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_mappings
    ADD CONSTRAINT import_mappings_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: import_mappings import_mappings_tenant_id_integration_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_mappings
    ADD CONSTRAINT import_mappings_tenant_id_integration_id_key UNIQUE (tenant_id, integration_id);


--
-- Name: import_rejections import_rejections_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_rejections
    ADD CONSTRAINT import_rejections_pkey PRIMARY KEY (id);


--
-- Name: import_rejections import_rejections_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_rejections
    ADD CONSTRAINT import_rejections_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: imports imports_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.imports
    ADD CONSTRAINT imports_pkey PRIMARY KEY (id);


--
-- Name: imports imports_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.imports
    ADD CONSTRAINT imports_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: incident_comments incident_comments_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_comments
    ADD CONSTRAINT incident_comments_pkey PRIMARY KEY (id);


--
-- Name: incident_comments incident_comments_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_comments
    ADD CONSTRAINT incident_comments_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: incident_counters incident_counters_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_counters
    ADD CONSTRAINT incident_counters_pkey PRIMARY KEY (tenant_id);


--
-- Name: incident_executions incident_executions_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_executions
    ADD CONSTRAINT incident_executions_pkey PRIMARY KEY (id);


--
-- Name: incident_executions incident_executions_tenant_id_execution_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_executions
    ADD CONSTRAINT incident_executions_tenant_id_execution_id_key UNIQUE (tenant_id, execution_id);


--
-- Name: incident_executions incident_executions_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_executions
    ADD CONSTRAINT incident_executions_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: incident_executions incident_executions_tenant_id_incident_id_execution_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_executions
    ADD CONSTRAINT incident_executions_tenant_id_incident_id_execution_id_key UNIQUE (tenant_id, incident_id, execution_id);


--
-- Name: incident_history incident_history_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_history
    ADD CONSTRAINT incident_history_pkey PRIMARY KEY (id);


--
-- Name: incident_history incident_history_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_history
    ADD CONSTRAINT incident_history_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: incident_tickets incident_tickets_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_tickets
    ADD CONSTRAINT incident_tickets_pkey PRIMARY KEY (id);


--
-- Name: incident_tickets incident_tickets_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_tickets
    ADD CONSTRAINT incident_tickets_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: incident_tickets incident_tickets_tenant_id_incident_id_provider_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_tickets
    ADD CONSTRAINT incident_tickets_tenant_id_incident_id_provider_key UNIQUE (tenant_id, incident_id, provider);


--
-- Name: incidents incidents_number_unique; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incidents
    ADD CONSTRAINT incidents_number_unique UNIQUE (tenant_id, number);


--
-- Name: incidents incidents_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incidents
    ADD CONSTRAINT incidents_pkey PRIMARY KEY (id);


--
-- Name: incidents incidents_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incidents
    ADD CONSTRAINT incidents_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: ingestion_batches ingestion_batches_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_batches
    ADD CONSTRAINT ingestion_batches_pkey PRIMARY KEY (id);


--
-- Name: ingestion_batches ingestion_batches_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_batches
    ADD CONSTRAINT ingestion_batches_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: ingestion_tokens ingestion_tokens_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_tokens
    ADD CONSTRAINT ingestion_tokens_pkey PRIMARY KEY (id);


--
-- Name: ingestion_tokens ingestion_tokens_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_tokens
    ADD CONSTRAINT ingestion_tokens_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: ingestion_tokens ingestion_tokens_token_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_tokens
    ADD CONSTRAINT ingestion_tokens_token_hash_key UNIQUE (token_hash);


--
-- Name: integrations integrations_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.integrations
    ADD CONSTRAINT integrations_pkey PRIMARY KEY (id);


--
-- Name: integrations integrations_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.integrations
    ADD CONSTRAINT integrations_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: invitations invitations_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.invitations
    ADD CONSTRAINT invitations_pkey PRIMARY KEY (id);


--
-- Name: invitations invitations_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.invitations
    ADD CONSTRAINT invitations_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: invitations invitations_token_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.invitations
    ADD CONSTRAINT invitations_token_hash_key UNIQUE (token_hash);


--
-- Name: itsm_connections itsm_connections_hook_token_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_connections
    ADD CONSTRAINT itsm_connections_hook_token_hash_key UNIQUE (hook_token_hash);


--
-- Name: itsm_connections itsm_connections_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_connections
    ADD CONSTRAINT itsm_connections_pkey PRIMARY KEY (id);


--
-- Name: itsm_connections itsm_connections_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_connections
    ADD CONSTRAINT itsm_connections_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: itsm_connections itsm_connections_tenant_id_provider_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_connections
    ADD CONSTRAINT itsm_connections_tenant_id_provider_key UNIQUE (tenant_id, provider);


--
-- Name: itsm_oauth_states itsm_oauth_states_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_oauth_states
    ADD CONSTRAINT itsm_oauth_states_pkey PRIMARY KEY (id);


--
-- Name: itsm_oauth_states itsm_oauth_states_state_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_oauth_states
    ADD CONSTRAINT itsm_oauth_states_state_hash_key UNIQUE (state_hash);


--
-- Name: itsm_oauth_states itsm_oauth_states_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_oauth_states
    ADD CONSTRAINT itsm_oauth_states_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: knowledge_chunks knowledge_chunks_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_chunks
    ADD CONSTRAINT knowledge_chunks_pkey PRIMARY KEY (id);


--
-- Name: knowledge_chunks knowledge_chunks_tenant_id_document_id_ordinal_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_chunks
    ADD CONSTRAINT knowledge_chunks_tenant_id_document_id_ordinal_key UNIQUE (tenant_id, document_id, ordinal);


--
-- Name: knowledge_chunks knowledge_chunks_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_chunks
    ADD CONSTRAINT knowledge_chunks_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: knowledge_documents knowledge_documents_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_documents
    ADD CONSTRAINT knowledge_documents_pkey PRIMARY KEY (id);


--
-- Name: knowledge_documents knowledge_documents_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_documents
    ADD CONSTRAINT knowledge_documents_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: local_ai_settings local_ai_settings_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_ai_settings
    ADD CONSTRAINT local_ai_settings_pkey PRIMARY KEY (id);


--
-- Name: local_ai_settings local_ai_settings_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_ai_settings
    ADD CONSTRAINT local_ai_settings_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: local_ai_settings local_ai_settings_tenant_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_ai_settings
    ADD CONSTRAINT local_ai_settings_tenant_id_key UNIQUE (tenant_id);


--
-- Name: local_llm_requests local_llm_requests_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_llm_requests
    ADD CONSTRAINT local_llm_requests_pkey PRIMARY KEY (id);


--
-- Name: local_llm_requests local_llm_requests_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_llm_requests
    ADD CONSTRAINT local_llm_requests_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: membership_removals membership_removals_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.membership_removals
    ADD CONSTRAINT membership_removals_pkey PRIMARY KEY (id);


--
-- Name: membership_removals membership_removals_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.membership_removals
    ADD CONSTRAINT membership_removals_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: membership_removals membership_removals_tenant_id_user_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.membership_removals
    ADD CONSTRAINT membership_removals_tenant_id_user_id_key UNIQUE (tenant_id, user_id);


--
-- Name: memberships memberships_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.memberships
    ADD CONSTRAINT memberships_pkey PRIMARY KEY (id);


--
-- Name: memberships memberships_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.memberships
    ADD CONSTRAINT memberships_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: memberships memberships_tenant_id_user_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.memberships
    ADD CONSTRAINT memberships_tenant_id_user_id_key UNIQUE (tenant_id, user_id);


--
-- Name: notification_channels notification_channels_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_channels
    ADD CONSTRAINT notification_channels_pkey PRIMARY KEY (id);


--
-- Name: notification_channels notification_channels_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_channels
    ADD CONSTRAINT notification_channels_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: notification_channels notification_channels_tenant_id_name_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_channels
    ADD CONSTRAINT notification_channels_tenant_id_name_key UNIQUE (tenant_id, name);


--
-- Name: notification_deliveries notification_deliveries_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_deliveries
    ADD CONSTRAINT notification_deliveries_pkey PRIMARY KEY (id);


--
-- Name: notification_deliveries notification_deliveries_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_deliveries
    ADD CONSTRAINT notification_deliveries_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: outbox_messages outbox_messages_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.outbox_messages
    ADD CONSTRAINT outbox_messages_pkey PRIMARY KEY (id);


--
-- Name: outbox_messages outbox_messages_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.outbox_messages
    ADD CONSTRAINT outbox_messages_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: plan_limits plan_limits_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.plan_limits
    ADD CONSTRAINT plan_limits_pkey PRIMARY KEY (plan, resource);


--
-- Name: platform_jobs platform_jobs_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.platform_jobs
    ADD CONSTRAINT platform_jobs_pkey PRIMARY KEY (name);


--
-- Name: push_subscriptions push_subscriptions_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.push_subscriptions
    ADD CONSTRAINT push_subscriptions_pkey PRIMARY KEY (id);


--
-- Name: push_subscriptions push_subscriptions_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.push_subscriptions
    ADD CONSTRAINT push_subscriptions_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: push_subscriptions push_subscriptions_tenant_id_user_id_endpoint_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.push_subscriptions
    ADD CONSTRAINT push_subscriptions_tenant_id_user_id_endpoint_key UNIQUE (tenant_id, user_id, endpoint);


--
-- Name: raw_log_objects raw_log_objects_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.raw_log_objects
    ADD CONSTRAINT raw_log_objects_pkey PRIMARY KEY (id);


--
-- Name: raw_log_objects raw_log_objects_storage_path_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.raw_log_objects
    ADD CONSTRAINT raw_log_objects_storage_path_key UNIQUE (storage_path);


--
-- Name: raw_log_objects raw_log_objects_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.raw_log_objects
    ADD CONSTRAINT raw_log_objects_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: report_shares report_shares_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.report_shares
    ADD CONSTRAINT report_shares_pkey PRIMARY KEY (id);


--
-- Name: report_shares report_shares_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.report_shares
    ADD CONSTRAINT report_shares_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: report_shares report_shares_token_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.report_shares
    ADD CONSTRAINT report_shares_token_hash_key UNIQUE (token_hash);


--
-- Name: reports reports_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.reports
    ADD CONSTRAINT reports_pkey PRIMARY KEY (id);


--
-- Name: reports reports_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.reports
    ADD CONSTRAINT reports_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: reports reports_tenant_id_processing_key_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.reports
    ADD CONSTRAINT reports_tenant_id_processing_key_key UNIQUE (tenant_id, processing_key);


--
-- Name: retention_policies retention_policies_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.retention_policies
    ADD CONSTRAINT retention_policies_pkey PRIMARY KEY (id);


--
-- Name: retention_policies retention_policies_tenant_id_data_class_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.retention_policies
    ADD CONSTRAINT retention_policies_tenant_id_data_class_key UNIQUE (tenant_id, data_class);


--
-- Name: retention_policies retention_policies_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.retention_policies
    ADD CONSTRAINT retention_policies_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: rule_definitions rule_definitions_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.rule_definitions
    ADD CONSTRAINT rule_definitions_pkey PRIMARY KEY (code, version);


--
-- Name: rule_matches rule_matches_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.rule_matches
    ADD CONSTRAINT rule_matches_pkey PRIMARY KEY (id);


--
-- Name: rule_matches rule_matches_tenant_id_execution_id_rule_code_rule_version_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.rule_matches
    ADD CONSTRAINT rule_matches_tenant_id_execution_id_rule_code_rule_version_key UNIQUE (tenant_id, execution_id, rule_code, rule_version);


--
-- Name: rule_matches rule_matches_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.rule_matches
    ADD CONSTRAINT rule_matches_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: sanitization_rules sanitization_rules_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sanitization_rules
    ADD CONSTRAINT sanitization_rules_pkey PRIMARY KEY (id);


--
-- Name: sanitization_rules sanitization_rules_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sanitization_rules
    ADD CONSTRAINT sanitization_rules_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: sanitization_rules sanitization_rules_tenant_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sanitization_rules
    ADD CONSTRAINT sanitization_rules_tenant_id_key UNIQUE (tenant_id);


--
-- Name: sso_connections sso_connections_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_connections
    ADD CONSTRAINT sso_connections_pkey PRIMARY KEY (id);


--
-- Name: sso_connections sso_connections_provider_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_connections
    ADD CONSTRAINT sso_connections_provider_id_key UNIQUE (provider_id);


--
-- Name: sso_connections sso_connections_scim_token_hash_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_connections
    ADD CONSTRAINT sso_connections_scim_token_hash_key UNIQUE (scim_token_hash);


--
-- Name: sso_connections sso_connections_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_connections
    ADD CONSTRAINT sso_connections_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: sso_connections sso_connections_tenant_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_connections
    ADD CONSTRAINT sso_connections_tenant_id_key UNIQUE (tenant_id);


--
-- Name: sso_domains sso_domains_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_domains
    ADD CONSTRAINT sso_domains_pkey PRIMARY KEY (id);


--
-- Name: sso_domains sso_domains_tenant_id_domain_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_domains
    ADD CONSTRAINT sso_domains_tenant_id_domain_key UNIQUE (tenant_id, domain);


--
-- Name: sso_domains sso_domains_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_domains
    ADD CONSTRAINT sso_domains_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: sso_group_roles sso_group_roles_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_group_roles
    ADD CONSTRAINT sso_group_roles_pkey PRIMARY KEY (id);


--
-- Name: sso_group_roles sso_group_roles_tenant_id_group_name_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_group_roles
    ADD CONSTRAINT sso_group_roles_tenant_id_group_name_key UNIQUE (tenant_id, group_name);


--
-- Name: sso_group_roles sso_group_roles_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_group_roles
    ADD CONSTRAINT sso_group_roles_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: sso_scim_users sso_scim_users_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_scim_users
    ADD CONSTRAINT sso_scim_users_pkey PRIMARY KEY (id);


--
-- Name: sso_scim_users sso_scim_users_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_scim_users
    ADD CONSTRAINT sso_scim_users_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: sso_scim_users sso_scim_users_tenant_id_user_name_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_scim_users
    ADD CONSTRAINT sso_scim_users_tenant_id_user_name_key UNIQUE (tenant_id, user_name);


--
-- Name: tenants tenants_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.tenants
    ADD CONSTRAINT tenants_pkey PRIMARY KEY (id);


--
-- Name: usage_alerts usage_alerts_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_alerts
    ADD CONSTRAINT usage_alerts_pkey PRIMARY KEY (id);


--
-- Name: usage_alerts usage_alerts_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_alerts
    ADD CONSTRAINT usage_alerts_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: usage_alerts usage_alerts_tenant_id_resource_period_start_threshold_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_alerts
    ADD CONSTRAINT usage_alerts_tenant_id_resource_period_start_threshold_key UNIQUE (tenant_id, resource, period_start, threshold);


--
-- Name: usage_deltas usage_deltas_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_deltas
    ADD CONSTRAINT usage_deltas_pkey PRIMARY KEY (id);


--
-- Name: usage_deltas usage_deltas_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_deltas
    ADD CONSTRAINT usage_deltas_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: usage_llm usage_llm_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_llm
    ADD CONSTRAINT usage_llm_pkey PRIMARY KEY (id);


--
-- Name: usage_llm usage_llm_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_llm
    ADD CONSTRAINT usage_llm_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: usage_records usage_records_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_records
    ADD CONSTRAINT usage_records_pkey PRIMARY KEY (id);


--
-- Name: usage_records usage_records_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_records
    ADD CONSTRAINT usage_records_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: usage_records usage_records_tenant_id_resource_period_start_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_records
    ADD CONSTRAINT usage_records_tenant_id_resource_period_start_key UNIQUE (tenant_id, resource, period_start);


--
-- Name: user_active_tenant user_active_tenant_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.user_active_tenant
    ADD CONSTRAINT user_active_tenant_pkey PRIMARY KEY (user_id);


--
-- Name: webhook_deliveries webhook_deliveries_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_pkey PRIMARY KEY (id);


--
-- Name: webhook_deliveries webhook_deliveries_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: webhooks webhooks_pkey; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhooks
    ADD CONSTRAINT webhooks_pkey PRIMARY KEY (id);


--
-- Name: webhooks webhooks_tenant_id_id_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhooks
    ADD CONSTRAINT webhooks_tenant_id_id_key UNIQUE (tenant_id, id);


--
-- Name: webhooks webhooks_tenant_id_name_key; Type: CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhooks
    ADD CONSTRAINT webhooks_tenant_id_name_key UNIQUE (tenant_id, name);


--
-- Name: organization_invites_email; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX organization_invites_email ON public.organization_invites USING btree (email);


--
-- Name: organization_invites_email_pending; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX organization_invites_email_pending ON public.organization_invites USING btree (org_id, email) WHERE ((status = 'pending'::text) AND (email IS NOT NULL));


--
-- Name: organization_invites_invited; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX organization_invites_invited ON public.organization_invites USING btree (invited_user_id);


--
-- Name: organization_invites_user_pending; Type: INDEX; Schema: public; Owner: -
--

CREATE UNIQUE INDEX organization_invites_user_pending ON public.organization_invites USING btree (org_id, invited_user_id) WHERE ((status = 'pending'::text) AND (invited_user_id IS NOT NULL));


--
-- Name: organization_members_user; Type: INDEX; Schema: public; Owner: -
--

CREATE INDEX organization_members_user ON public.organization_members USING btree (user_id);


--
-- Name: agents_tenant_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX agents_tenant_idx ON soren.agents USING btree (tenant_id, created_at DESC);


--
-- Name: ai_profile_checks_latest_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX ai_profile_checks_latest_idx ON soren.ai_profile_checks USING btree (profile, target, checked_at DESC);


--
-- Name: alert_rules_enabled_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX alert_rules_enabled_idx ON soren.alert_rules USING btree (tenant_id) WHERE enabled;


--
-- Name: audit_logs_auth_time_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_auth_time_idx ON ONLY soren.audit_logs USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2026_10_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_10_occurred_at_idx ON soren.audit_logs_2026_10 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_tenant_action_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_tenant_action_idx ON ONLY soren.audit_logs USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2026_10_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_10_tenant_id_action_occurred_at_idx ON soren.audit_logs_2026_10 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_tenant_time_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_tenant_time_idx ON ONLY soren.audit_logs USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2026_10_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_10_tenant_id_occurred_at_id_idx ON soren.audit_logs_2026_10 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_auth_event_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_auth_event_idx ON ONLY soren.audit_logs USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2026_10_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2026_10_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2026_10 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2026_11_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_11_occurred_at_idx ON soren.audit_logs_2026_11 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2026_11_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_11_tenant_id_action_occurred_at_idx ON soren.audit_logs_2026_11 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2026_11_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_11_tenant_id_occurred_at_id_idx ON soren.audit_logs_2026_11 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2026_11_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2026_11_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2026_11 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2026_12_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_12_occurred_at_idx ON soren.audit_logs_2026_12 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2026_12_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_12_tenant_id_action_occurred_at_idx ON soren.audit_logs_2026_12 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2026_12_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2026_12_tenant_id_occurred_at_id_idx ON soren.audit_logs_2026_12 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2026_12_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2026_12_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2026_12 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_01_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_01_occurred_at_idx ON soren.audit_logs_2027_01 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_01_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_01_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_01 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_01_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_01_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_01 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_01_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_01_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_01 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_02_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_02_occurred_at_idx ON soren.audit_logs_2027_02 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_02_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_02_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_02 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_02_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_02_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_02 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_02_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_02_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_02 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_03_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_03_occurred_at_idx ON soren.audit_logs_2027_03 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_03_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_03_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_03 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_03_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_03_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_03 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_03_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_03_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_03 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_04_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_04_occurred_at_idx ON soren.audit_logs_2027_04 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_04_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_04_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_04 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_04_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_04_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_04 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_04_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_04_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_04 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_05_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_05_occurred_at_idx ON soren.audit_logs_2027_05 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_05_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_05_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_05 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_05_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_05_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_05 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_05_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_05_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_05 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_06_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_06_occurred_at_idx ON soren.audit_logs_2027_06 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_06_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_06_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_06 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_06_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_06_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_06 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_06_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_06_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_06 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_07_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_07_occurred_at_idx ON soren.audit_logs_2027_07 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_07_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_07_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_07 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_07_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_07_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_07 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_07_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_07_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_07 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_08_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_08_occurred_at_idx ON soren.audit_logs_2027_08 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_08_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_08_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_08 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_08_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_08_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_08 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_08_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_08_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_08 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_09_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_09_occurred_at_idx ON soren.audit_logs_2027_09 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_09_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_09_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_09 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_09_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_09_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_09 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_09_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_09_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_09 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_10_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_10_occurred_at_idx ON soren.audit_logs_2027_10 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_10_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_10_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_10 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_10_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_10_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_10 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_10_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_10_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_10 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_11_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_11_occurred_at_idx ON soren.audit_logs_2027_11 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_11_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_11_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_11 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_11_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_11_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_11 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_11_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_11_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_11 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_12_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_12_occurred_at_idx ON soren.audit_logs_2027_12 USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_2027_12_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_12_tenant_id_action_occurred_at_idx ON soren.audit_logs_2027_12 USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_2027_12_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_2027_12_tenant_id_occurred_at_id_idx ON soren.audit_logs_2027_12 USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_2027_12_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_2027_12_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_2027_12 USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_default_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_default_occurred_at_idx ON soren.audit_logs_default USING btree (occurred_at DESC) WHERE (action ~~ 'auth.%'::text);


--
-- Name: audit_logs_default_tenant_id_action_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_default_tenant_id_action_occurred_at_idx ON soren.audit_logs_default USING btree (tenant_id, action, occurred_at DESC);


--
-- Name: audit_logs_default_tenant_id_occurred_at_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX audit_logs_default_tenant_id_occurred_at_id_idx ON soren.audit_logs_default USING btree (tenant_id, occurred_at DESC, id DESC);


--
-- Name: audit_logs_default_tenant_id_request_id_occurred_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX audit_logs_default_tenant_id_request_id_occurred_at_idx ON soren.audit_logs_default USING btree (tenant_id, request_id, occurred_at) WHERE (action ~~ 'auth.%'::text);


--
-- Name: connector_syncs_connector_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX connector_syncs_connector_idx ON soren.connector_syncs USING btree (tenant_id, connector_id, started_at DESC);


--
-- Name: connector_syncs_finished_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX connector_syncs_finished_idx ON soren.connector_syncs USING btree (finished_at) WHERE (finished_at IS NOT NULL);


--
-- Name: connectors_due_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX connectors_due_idx ON soren.connectors USING btree (next_run_at) WHERE (status = ANY (ARRAY['active'::text, 'failing'::text]));


--
-- Name: connectors_failing_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX connectors_failing_idx ON soren.connectors USING btree (id) WHERE (status = 'failing'::text);


--
-- Name: connectors_tenant_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX connectors_tenant_idx ON soren.connectors USING btree (tenant_id, created_at DESC);


--
-- Name: diagnoses_incident_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnoses_incident_idx ON soren.diagnoses USING btree (tenant_id, incident_id, version DESC);


--
-- Name: diagnoses_queued_age_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnoses_queued_age_idx ON soren.diagnoses USING btree (created_at) WHERE (status = 'queued'::text);


--
-- Name: diagnoses_updated_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnoses_updated_idx ON soren.diagnoses USING btree (updated_at);


--
-- Name: diagnosis_evidence_chunk_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnosis_evidence_chunk_idx ON soren.diagnosis_evidence USING btree (tenant_id, chunk_id) WHERE (chunk_id IS NOT NULL);


--
-- Name: diagnosis_evidence_event_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnosis_evidence_event_idx ON soren.diagnosis_evidence USING btree (tenant_id, event_id) WHERE (event_id IS NOT NULL);


--
-- Name: diagnosis_evidence_global_chunk_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnosis_evidence_global_chunk_idx ON soren.diagnosis_evidence USING btree (global_chunk_id) WHERE (global_chunk_id IS NOT NULL);


--
-- Name: diagnosis_evidence_raw_log_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnosis_evidence_raw_log_idx ON soren.diagnosis_evidence USING btree (tenant_id, raw_log_object_id) WHERE (raw_log_object_id IS NOT NULL);


--
-- Name: diagnosis_evidence_rule_match_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnosis_evidence_rule_match_idx ON soren.diagnosis_evidence USING btree (tenant_id, rule_match_id) WHERE (rule_match_id IS NOT NULL);


--
-- Name: diagnosis_feedback_diagnosis_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX diagnosis_feedback_diagnosis_idx ON soren.diagnosis_feedback USING btree (tenant_id, diagnosis_id);


--
-- Name: enrichments_diagnosis_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX enrichments_diagnosis_idx ON soren.enrichments USING btree (tenant_id, diagnosis_id);


--
-- Name: enrichments_pending_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX enrichments_pending_idx ON soren.enrichments USING btree (tenant_id, created_at) WHERE (outcome = 'pending'::text);


--
-- Name: events_business_reference_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_business_reference_idx ON ONLY soren.events USING btree (tenant_id, business_reference) WHERE (business_reference IS NOT NULL);


--
-- Name: events_cross_keys_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_cross_keys_idx ON ONLY soren.events USING gin (cross_keys) WHERE (cross_keys IS NOT NULL);


--
-- Name: events_execution_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_execution_idx ON ONLY soren.events USING btree (tenant_id, execution_id) WHERE (execution_id IS NOT NULL);


--
-- Name: events_execution_ref_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_execution_ref_idx ON ONLY soren.events USING btree (tenant_id, execution_ref) WHERE (execution_ref IS NOT NULL);


--
-- Name: events_integration_time_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_integration_time_idx ON ONLY soren.events USING btree (tenant_id, integration_id, "timestamp" DESC);


--
-- Name: events_pending_correlation_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_pending_correlation_idx ON ONLY soren.events USING btree (tenant_id, integration_id, "timestamp") WHERE (execution_ref IS NULL);


--
-- Name: events_raw_log_object_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_raw_log_object_idx ON ONLY soren.events USING btree (tenant_id, raw_log_object_id);


--
-- Name: events_trace_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX events_trace_idx ON ONLY soren.events USING btree (tenant_id, trace_id) WHERE (trace_id IS NOT NULL);


--
-- Name: execution_merges_merged_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX execution_merges_merged_idx ON soren.execution_merges USING btree (tenant_id, merged_id);


--
-- Name: execution_merges_survivor_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX execution_merges_survivor_idx ON soren.execution_merges USING btree (tenant_id, survivor_id);


--
-- Name: execution_stats_hourly_time_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX execution_stats_hourly_time_idx ON soren.execution_stats_hourly USING btree (tenant_id, hour DESC);


--
-- Name: executions_keys_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX executions_keys_idx ON soren.executions USING gin (correlation_keys jsonb_path_ops);


--
-- Name: executions_list_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX executions_list_idx ON soren.executions USING btree (tenant_id, first_event_at DESC, id DESC) WHERE (merged_into IS NULL);


--
-- Name: executions_merged_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX executions_merged_idx ON soren.executions USING btree (tenant_id, merged_into) WHERE (merged_into IS NOT NULL);


--
-- Name: executions_open_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX executions_open_idx ON soren.executions USING btree (last_activity_at) WHERE ((closed_at IS NULL) AND (merged_into IS NULL));


--
-- Name: executions_reconcile_due_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX executions_reconcile_due_idx ON soren.executions USING btree (tenant_id, last_event_at) WHERE ((reconciled_at IS NULL) AND (closed_at IS NOT NULL) AND (merged_into IS NULL));


--
-- Name: executions_status_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX executions_status_idx ON soren.executions USING btree (tenant_id, status, first_event_at DESC);


--
-- Name: executions_tenant_time_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX executions_tenant_time_idx ON soren.executions USING btree (tenant_id, integration_id, first_event_at DESC);


--
-- Name: global_knowledge_chunks_text_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX global_knowledge_chunks_text_idx ON soren.global_knowledge_chunks USING gin (search_text);


--
-- Name: idempotency_keys_tenant_id_created_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX idempotency_keys_tenant_id_created_at_idx ON soren.idempotency_keys USING btree (tenant_id, created_at);


--
-- Name: import_rejections_import_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX import_rejections_import_idx ON soren.import_rejections USING btree (tenant_id, import_id, line_number);


--
-- Name: imports_tenant_created_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX imports_tenant_created_idx ON soren.imports USING btree (tenant_id, created_at DESC);


--
-- Name: imports_tenant_sha256_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX imports_tenant_sha256_idx ON soren.imports USING btree (tenant_id, integration_id, sha256);


--
-- Name: incident_comments_external_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX incident_comments_external_idx ON soren.incident_comments USING btree (tenant_id, incident_id, external_id) WHERE (external_id IS NOT NULL);


--
-- Name: incident_comments_incident_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX incident_comments_incident_idx ON soren.incident_comments USING btree (tenant_id, incident_id, created_at);


--
-- Name: incident_history_incident_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX incident_history_incident_idx ON soren.incident_history USING btree (tenant_id, incident_id, created_at);


--
-- Name: incident_tickets_open_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX incident_tickets_open_idx ON soren.incident_tickets USING btree (tenant_id, last_synced_at) WHERE (status = 'open'::text);


--
-- Name: incidents_open_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX incidents_open_idx ON soren.incidents USING btree (tenant_id, integration_id, category, last_seen_at DESC) WHERE (status = ANY (ARRAY['open'::text, 'investigating'::text]));


--
-- Name: incidents_status_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX incidents_status_idx ON soren.incidents USING btree (tenant_id, status, last_seen_at DESC);


--
-- Name: incidents_tenant_seen_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX incidents_tenant_seen_idx ON soren.incidents USING btree (tenant_id, last_seen_at DESC);


--
-- Name: ingestion_batches_agent_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX ingestion_batches_agent_idx ON soren.ingestion_batches USING btree (tenant_id, agent_id) WHERE (agent_id IS NOT NULL);


--
-- Name: ingestion_batches_connector_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX ingestion_batches_connector_idx ON soren.ingestion_batches USING btree (tenant_id, connector_id) WHERE (connector_id IS NOT NULL);


--
-- Name: ingestion_batches_expires_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX ingestion_batches_expires_idx ON soren.ingestion_batches USING btree (tenant_id, expires_at);


--
-- Name: ingestion_batches_failed_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX ingestion_batches_failed_idx ON soren.ingestion_batches USING btree (failed_at) WHERE (failed_at IS NOT NULL);


--
-- Name: ingestion_batches_pending_age_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX ingestion_batches_pending_age_idx ON soren.ingestion_batches USING btree (created_at) WHERE ((processed_at IS NULL) AND (failed_at IS NULL));


--
-- Name: ingestion_tokens_tenant_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX ingestion_tokens_tenant_idx ON soren.ingestion_tokens USING btree (tenant_id, created_at DESC);


--
-- Name: integrations_active_name_key; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX integrations_active_name_key ON soren.integrations USING btree (tenant_id, name, environment) WHERE (archived_at IS NULL);


--
-- Name: invitations_one_pending_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX invitations_one_pending_idx ON soren.invitations USING btree (tenant_id, email) WHERE (accepted_at IS NULL);


--
-- Name: knowledge_chunks_tenant_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX knowledge_chunks_tenant_idx ON soren.knowledge_chunks USING btree (tenant_id, document_id);


--
-- Name: knowledge_chunks_text_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX knowledge_chunks_text_idx ON soren.knowledge_chunks USING gin (search_text);


--
-- Name: knowledge_documents_incident_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX knowledge_documents_incident_idx ON soren.knowledge_documents USING btree (tenant_id, incident_id) WHERE (source = 'incident'::text);


--
-- Name: knowledge_documents_tenant_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX knowledge_documents_tenant_idx ON soren.knowledge_documents USING btree (tenant_id, created_at DESC);


--
-- Name: local_llm_requests_queue_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX local_llm_requests_queue_idx ON soren.local_llm_requests USING btree (tenant_id, agent_id, created_at) WHERE (status = 'queued'::text);


--
-- Name: memberships_user_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX memberships_user_id_idx ON soren.memberships USING btree (user_id);


--
-- Name: notification_deliveries_created_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX notification_deliveries_created_idx ON soren.notification_deliveries USING btree (created_at);


--
-- Name: notification_deliveries_dedup_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX notification_deliveries_dedup_idx ON soren.notification_deliveries USING btree (tenant_id, subject, channel_id, created_at DESC);


--
-- Name: outbox_messages_pending_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX outbox_messages_pending_idx ON soren.outbox_messages USING btree (id) WHERE ((published_at IS NULL) AND (attempts < 10));


--
-- Name: raw_log_objects_due_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX raw_log_objects_due_idx ON soren.raw_log_objects USING btree (expires_at);


--
-- Name: raw_log_objects_expires_at_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX raw_log_objects_expires_at_idx ON soren.raw_log_objects USING btree (tenant_id, expires_at);


--
-- Name: report_shares_report_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX report_shares_report_idx ON soren.report_shares USING btree (tenant_id, report_id);


--
-- Name: reports_diagnosis_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX reports_diagnosis_idx ON soren.reports USING btree (tenant_id, diagnosis_id) WHERE (diagnosis_id IS NOT NULL);


--
-- Name: reports_incident_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX reports_incident_idx ON soren.reports USING btree (tenant_id, incident_id, created_at DESC);


--
-- Name: rule_matches_rule_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX rule_matches_rule_idx ON soren.rule_matches USING btree (rule_code, rule_version);


--
-- Name: sso_domains_verified_domain_key; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX sso_domains_verified_domain_key ON soren.sso_domains USING btree (domain) WHERE (verified_at IS NOT NULL);


--
-- Name: usage_deltas_tenant_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX usage_deltas_tenant_idx ON soren.usage_deltas USING btree (tenant_id, resource, period_start);


--
-- Name: usage_llm_created_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX usage_llm_created_idx ON soren.usage_llm USING btree (created_at);


--
-- Name: usage_llm_diagnosis_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE UNIQUE INDEX usage_llm_diagnosis_idx ON soren.usage_llm USING btree (tenant_id, diagnosis_id) WHERE (diagnosis_id IS NOT NULL);


--
-- Name: usage_llm_tenant_time_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX usage_llm_tenant_time_idx ON soren.usage_llm USING btree (tenant_id, created_at DESC);


--
-- Name: user_active_tenant_tenant_id_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX user_active_tenant_tenant_id_idx ON soren.user_active_tenant USING btree (tenant_id, user_id);


--
-- Name: webhook_deliveries_due_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX webhook_deliveries_due_idx ON soren.webhook_deliveries USING btree (next_attempt_at) WHERE (status = 'pending'::text);


--
-- Name: webhook_deliveries_webhook_idx; Type: INDEX; Schema: soren; Owner: -
--

CREATE INDEX webhook_deliveries_webhook_idx ON soren.webhook_deliveries USING btree (tenant_id, webhook_id, created_at DESC);


--
-- Name: audit_logs_2026_10_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2026_10_occurred_at_idx;


--
-- Name: audit_logs_2026_10_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2026_10_pkey;


--
-- Name: audit_logs_2026_10_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2026_10_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2026_10_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2026_10_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2026_10_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2026_10_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2026_11_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2026_11_occurred_at_idx;


--
-- Name: audit_logs_2026_11_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2026_11_pkey;


--
-- Name: audit_logs_2026_11_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2026_11_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2026_11_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2026_11_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2026_11_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2026_11_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2026_12_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2026_12_occurred_at_idx;


--
-- Name: audit_logs_2026_12_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2026_12_pkey;


--
-- Name: audit_logs_2026_12_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2026_12_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2026_12_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2026_12_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2026_12_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2026_12_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_01_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_01_occurred_at_idx;


--
-- Name: audit_logs_2027_01_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_01_pkey;


--
-- Name: audit_logs_2027_01_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_01_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_01_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_01_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_01_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_01_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_02_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_02_occurred_at_idx;


--
-- Name: audit_logs_2027_02_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_02_pkey;


--
-- Name: audit_logs_2027_02_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_02_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_02_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_02_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_02_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_02_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_03_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_03_occurred_at_idx;


--
-- Name: audit_logs_2027_03_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_03_pkey;


--
-- Name: audit_logs_2027_03_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_03_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_03_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_03_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_03_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_03_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_04_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_04_occurred_at_idx;


--
-- Name: audit_logs_2027_04_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_04_pkey;


--
-- Name: audit_logs_2027_04_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_04_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_04_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_04_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_04_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_04_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_05_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_05_occurred_at_idx;


--
-- Name: audit_logs_2027_05_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_05_pkey;


--
-- Name: audit_logs_2027_05_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_05_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_05_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_05_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_05_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_05_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_06_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_06_occurred_at_idx;


--
-- Name: audit_logs_2027_06_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_06_pkey;


--
-- Name: audit_logs_2027_06_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_06_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_06_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_06_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_06_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_06_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_07_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_07_occurred_at_idx;


--
-- Name: audit_logs_2027_07_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_07_pkey;


--
-- Name: audit_logs_2027_07_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_07_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_07_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_07_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_07_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_07_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_08_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_08_occurred_at_idx;


--
-- Name: audit_logs_2027_08_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_08_pkey;


--
-- Name: audit_logs_2027_08_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_08_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_08_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_08_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_08_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_08_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_09_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_09_occurred_at_idx;


--
-- Name: audit_logs_2027_09_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_09_pkey;


--
-- Name: audit_logs_2027_09_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_09_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_09_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_09_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_09_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_09_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_10_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_10_occurred_at_idx;


--
-- Name: audit_logs_2027_10_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_10_pkey;


--
-- Name: audit_logs_2027_10_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_10_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_10_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_10_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_10_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_10_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_11_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_11_occurred_at_idx;


--
-- Name: audit_logs_2027_11_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_11_pkey;


--
-- Name: audit_logs_2027_11_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_11_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_11_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_11_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_11_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_11_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_2027_12_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_2027_12_occurred_at_idx;


--
-- Name: audit_logs_2027_12_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_2027_12_pkey;


--
-- Name: audit_logs_2027_12_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_2027_12_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_2027_12_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_2027_12_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_2027_12_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_2027_12_tenant_id_request_id_occurred_at_idx;


--
-- Name: audit_logs_default_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_time_idx ATTACH PARTITION soren.audit_logs_default_occurred_at_idx;


--
-- Name: audit_logs_default_pkey; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_pkey1 ATTACH PARTITION soren.audit_logs_default_pkey;


--
-- Name: audit_logs_default_tenant_id_action_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_action_idx ATTACH PARTITION soren.audit_logs_default_tenant_id_action_occurred_at_idx;


--
-- Name: audit_logs_default_tenant_id_occurred_at_id_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_tenant_time_idx ATTACH PARTITION soren.audit_logs_default_tenant_id_occurred_at_id_idx;


--
-- Name: audit_logs_default_tenant_id_request_id_occurred_at_idx; Type: INDEX ATTACH; Schema: soren; Owner: -
--

ALTER INDEX soren.audit_logs_auth_event_idx ATTACH PARTITION soren.audit_logs_default_tenant_id_request_id_occurred_at_idx;


--
-- Name: organization_members keep_owner; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER keep_owner BEFORE DELETE OR UPDATE OF role ON public.organization_members FOR EACH ROW EXECUTE FUNCTION public.organization_members_keep_owner();


--
-- Name: profiles touch; Type: TRIGGER; Schema: public; Owner: -
--

CREATE TRIGGER touch BEFORE UPDATE ON public.profiles FOR EACH ROW EXECUTE FUNCTION public.profiles_touch();


--
-- Name: agents agents_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER agents_set_updated_at BEFORE UPDATE ON soren.agents FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: alert_preferences alert_preferences_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER alert_preferences_set_updated_at BEFORE UPDATE ON soren.alert_preferences FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: alert_rules alert_rules_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER alert_rules_set_updated_at BEFORE UPDATE ON soren.alert_rules FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: audit_logs audit_logs_append_only; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER audit_logs_append_only BEFORE DELETE OR UPDATE ON soren.audit_logs FOR EACH ROW EXECUTE FUNCTION soren.guard_audit_log();


--
-- Name: audit_logs audit_logs_request; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER audit_logs_request BEFORE INSERT ON soren.audit_logs FOR EACH ROW EXECUTE FUNCTION soren.fill_audit_request();


--
-- Name: connectors connectors_audit; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER connectors_audit AFTER INSERT OR DELETE OR UPDATE ON soren.connectors FOR EACH ROW EXECUTE FUNCTION soren.audit_change('connector', 'secret_id', 'checkpoint', 'next_run_at', 'last_sync_at', 'consecutive_failures', 'last_error');


--
-- Name: connectors connectors_queue_alert; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER connectors_queue_alert AFTER UPDATE OF status ON soren.connectors FOR EACH ROW WHEN (((new.status = 'failing'::text) AND (old.status IS DISTINCT FROM 'failing'::text))) EXECUTE FUNCTION soren.queue_alert_from_connector();


--
-- Name: connectors connectors_quota; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER connectors_quota BEFORE INSERT ON soren.connectors FOR EACH ROW EXECUTE FUNCTION soren.enforce_seat_quota();


--
-- Name: connectors connectors_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER connectors_set_updated_at BEFORE UPDATE ON soren.connectors FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: correlation_mappings correlation_mappings_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER correlation_mappings_set_updated_at BEFORE UPDATE ON soren.correlation_mappings FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: diagnoses diagnoses_immutable; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnoses_immutable BEFORE UPDATE ON soren.diagnoses FOR EACH ROW EXECUTE FUNCTION soren.guard_diagnosis();


--
-- Name: diagnoses diagnoses_queue_webhooks; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnoses_queue_webhooks AFTER UPDATE OF status ON soren.diagnoses FOR EACH ROW EXECUTE FUNCTION soren.webhook_from_diagnosis();


--
-- Name: diagnoses diagnoses_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnoses_set_updated_at BEFORE UPDATE ON soren.diagnoses FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: diagnosis_evidence diagnosis_evidence_guard; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_evidence_guard BEFORE INSERT OR UPDATE ON soren.diagnosis_evidence FOR EACH ROW EXECUTE FUNCTION soren.guard_diagnosis_child();


--
-- Name: diagnosis_evidence diagnosis_evidence_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_evidence_set_updated_at BEFORE UPDATE ON soren.diagnosis_evidence FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: diagnosis_feedback diagnosis_feedback_queue_webhooks; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_feedback_queue_webhooks AFTER INSERT ON soren.diagnosis_feedback FOR EACH ROW EXECUTE FUNCTION soren.webhook_from_review();


--
-- Name: diagnosis_feedback diagnosis_feedback_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_feedback_set_updated_at BEFORE UPDATE ON soren.diagnosis_feedback FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_guard; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_hypotheses_guard BEFORE INSERT OR UPDATE ON soren.diagnosis_hypotheses FOR EACH ROW EXECUTE FUNCTION soren.guard_diagnosis_child();


--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_hypotheses_set_updated_at BEFORE UPDATE ON soren.diagnosis_hypotheses FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: diagnosis_recommendations diagnosis_recommendations_guard; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_recommendations_guard BEFORE INSERT OR UPDATE ON soren.diagnosis_recommendations FOR EACH ROW EXECUTE FUNCTION soren.guard_diagnosis_child();


--
-- Name: diagnosis_recommendations diagnosis_recommendations_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER diagnosis_recommendations_set_updated_at BEFORE UPDATE ON soren.diagnosis_recommendations FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: enrichments enrichments_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER enrichments_set_updated_at BEFORE UPDATE ON soren.enrichments FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: events events_count_usage; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER events_count_usage AFTER INSERT ON soren.events REFERENCING NEW TABLE AS inserted FOR EACH STATEMENT EXECUTE FUNCTION soren.count_ingested_events();


--
-- Name: execution_merges execution_merges_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER execution_merges_set_updated_at BEFORE UPDATE ON soren.execution_merges FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: execution_stats_hourly execution_stats_hourly_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER execution_stats_hourly_set_updated_at BEFORE UPDATE ON soren.execution_stats_hourly FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: executions executions_mark_stats; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER executions_mark_stats AFTER INSERT OR DELETE OR UPDATE OF status, first_event_at, merged_into, integration_id ON soren.executions FOR EACH ROW EXECUTE FUNCTION soren.mark_execution_hours();


--
-- Name: executions executions_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER executions_set_updated_at BEFORE UPDATE ON soren.executions FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: global_knowledge_chunks global_knowledge_chunks_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER global_knowledge_chunks_set_updated_at BEFORE UPDATE ON soren.global_knowledge_chunks FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: global_knowledge_documents global_knowledge_documents_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER global_knowledge_documents_set_updated_at BEFORE UPDATE ON soren.global_knowledge_documents FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: import_mappings import_mappings_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER import_mappings_set_updated_at BEFORE UPDATE ON soren.import_mappings FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: imports imports_quota; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER imports_quota BEFORE INSERT ON soren.imports FOR EACH ROW EXECUTE FUNCTION soren.enforce_import_quota();


--
-- Name: imports imports_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER imports_set_updated_at BEFORE UPDATE ON soren.imports FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: incident_comments incident_comments_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incident_comments_set_updated_at BEFORE UPDATE ON soren.incident_comments FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: incident_comments incident_comments_to_jira; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incident_comments_to_jira AFTER INSERT ON soren.incident_comments FOR EACH ROW EXECUTE FUNCTION soren.queue_comment_to_jira();


--
-- Name: incident_executions incident_executions_mark_stats; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incident_executions_mark_stats AFTER INSERT OR DELETE OR UPDATE ON soren.incident_executions FOR EACH ROW EXECUTE FUNCTION soren.mark_incident_execution_hours();


--
-- Name: incident_executions incident_executions_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incident_executions_set_updated_at BEFORE UPDATE ON soren.incident_executions FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: incident_history incident_history_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incident_history_set_updated_at BEFORE UPDATE ON soren.incident_history FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: incident_tickets incident_tickets_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incident_tickets_set_updated_at BEFORE UPDATE ON soren.incident_tickets FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: incidents incidents_assign_number; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incidents_assign_number BEFORE INSERT ON soren.incidents FOR EACH ROW EXECUTE FUNCTION soren.assign_incident_number();


--
-- Name: incidents incidents_check_transition; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incidents_check_transition BEFORE UPDATE OF status ON soren.incidents FOR EACH ROW EXECUTE FUNCTION soren.check_incident_transition();


--
-- Name: incidents incidents_queue_webhooks; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incidents_queue_webhooks AFTER INSERT OR UPDATE ON soren.incidents FOR EACH ROW EXECUTE FUNCTION soren.webhook_from_incident();


--
-- Name: incidents incidents_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER incidents_set_updated_at BEFORE UPDATE ON soren.incidents FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: ingestion_batches ingestion_batches_quota; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER ingestion_batches_quota BEFORE INSERT ON soren.ingestion_batches FOR EACH ROW EXECUTE FUNCTION soren.enforce_batch_quota();


--
-- Name: integrations integrations_audit; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER integrations_audit AFTER INSERT OR DELETE OR UPDATE ON soren.integrations FOR EACH ROW EXECUTE FUNCTION soren.audit_change('integration');


--
-- Name: integrations integrations_keep_history; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER integrations_keep_history BEFORE DELETE ON soren.integrations FOR EACH ROW EXECUTE FUNCTION soren.integrations_keep_history();


--
-- Name: integrations integrations_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER integrations_set_updated_at BEFORE UPDATE ON soren.integrations FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: invitations invitations_audit; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER invitations_audit AFTER INSERT OR DELETE OR UPDATE ON soren.invitations FOR EACH ROW EXECUTE FUNCTION soren.audit_change('invitation', 'email', 'token_hash');


--
-- Name: invitations invitations_quota; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER invitations_quota BEFORE INSERT ON soren.invitations FOR EACH ROW EXECUTE FUNCTION soren.enforce_seat_quota();


--
-- Name: invitations invitations_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER invitations_set_updated_at BEFORE UPDATE ON soren.invitations FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: itsm_connections itsm_connections_drop_secret; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER itsm_connections_drop_secret AFTER DELETE ON soren.itsm_connections FOR EACH ROW EXECUTE FUNCTION soren.drop_itsm_secret();


--
-- Name: itsm_connections itsm_connections_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER itsm_connections_set_updated_at BEFORE UPDATE ON soren.itsm_connections FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: knowledge_chunks knowledge_chunks_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER knowledge_chunks_set_updated_at BEFORE UPDATE ON soren.knowledge_chunks FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: knowledge_documents knowledge_documents_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER knowledge_documents_set_updated_at BEFORE UPDATE ON soren.knowledge_documents FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: local_ai_settings local_ai_settings_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER local_ai_settings_set_updated_at BEFORE UPDATE ON soren.local_ai_settings FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: local_llm_requests local_llm_requests_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER local_llm_requests_set_updated_at BEFORE UPDATE ON soren.local_llm_requests FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: memberships memberships_audit; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER memberships_audit AFTER INSERT OR DELETE OR UPDATE ON soren.memberships FOR EACH ROW EXECUTE FUNCTION soren.audit_change('membership');


--
-- Name: memberships memberships_clear_removal; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER memberships_clear_removal AFTER INSERT ON soren.memberships FOR EACH ROW EXECUTE FUNCTION soren.clear_membership_removal();


--
-- Name: memberships memberships_quota; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER memberships_quota BEFORE INSERT ON soren.memberships FOR EACH ROW EXECUTE FUNCTION soren.enforce_seat_quota();


--
-- Name: memberships memberships_record_removal; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER memberships_record_removal AFTER DELETE ON soren.memberships FOR EACH ROW EXECUTE FUNCTION soren.record_membership_removal();


--
-- Name: memberships memberships_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER memberships_set_updated_at BEFORE UPDATE ON soren.memberships FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: notification_channels notification_channels_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER notification_channels_set_updated_at BEFORE UPDATE ON soren.notification_channels FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: outbox_messages outbox_messages_traceparent; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER outbox_messages_traceparent BEFORE INSERT ON soren.outbox_messages FOR EACH ROW EXECUTE FUNCTION soren.fill_outbox_traceparent();


--
-- Name: outbox_messages outbox_queue_alert; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER outbox_queue_alert AFTER INSERT ON soren.outbox_messages FOR EACH ROW WHEN ((new.topic = ANY (ARRAY['incident.opened'::text, 'incident.updated'::text]))) EXECUTE FUNCTION soren.queue_alert_from_outbox();


--
-- Name: platform_jobs platform_jobs_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER platform_jobs_set_updated_at BEFORE UPDATE ON soren.platform_jobs FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: push_subscriptions push_subscriptions_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER push_subscriptions_set_updated_at BEFORE UPDATE ON soren.push_subscriptions FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: raw_log_objects raw_log_objects_expiry; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER raw_log_objects_expiry BEFORE INSERT OR UPDATE OF expires_at ON soren.raw_log_objects FOR EACH ROW EXECUTE FUNCTION soren.raw_log_expiry();


--
-- Name: report_shares report_shares_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER report_shares_set_updated_at BEFORE UPDATE ON soren.report_shares FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: reports reports_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER reports_set_updated_at BEFORE UPDATE ON soren.reports FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: retention_policies retention_policies_audit; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER retention_policies_audit AFTER INSERT OR DELETE OR UPDATE ON soren.retention_policies FOR EACH ROW EXECUTE FUNCTION soren.audit_change('retention_policy');


--
-- Name: retention_policies retention_policies_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER retention_policies_set_updated_at BEFORE UPDATE ON soren.retention_policies FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: rule_matches rule_matches_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER rule_matches_set_updated_at BEFORE UPDATE ON soren.rule_matches FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: sanitization_rules sanitization_rules_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER sanitization_rules_set_updated_at BEFORE UPDATE ON soren.sanitization_rules FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: sso_connections sso_connections_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER sso_connections_set_updated_at BEFORE UPDATE ON soren.sso_connections FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: sso_domains sso_domains_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER sso_domains_set_updated_at BEFORE UPDATE ON soren.sso_domains FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: sso_group_roles sso_group_roles_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER sso_group_roles_set_updated_at BEFORE UPDATE ON soren.sso_group_roles FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: sso_scim_users sso_scim_users_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER sso_scim_users_set_updated_at BEFORE UPDATE ON soren.sso_scim_users FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: tenants tenants_audit; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER tenants_audit AFTER UPDATE ON soren.tenants FOR EACH ROW EXECUTE FUNCTION soren.audit_change('org', 'auto_diagnose_critical', 'deletion_requested_at', 'deletion_requested_by', 'deletion_scheduled_for', 'ai_profile', 'llm_provider', 'ai_project');


--
-- Name: tenants tenants_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER tenants_set_updated_at BEFORE UPDATE ON soren.tenants FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: tenants tenants_sync_ai_profile; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER tenants_sync_ai_profile BEFORE INSERT OR UPDATE OF ai_profile, llm_provider, ai_project ON soren.tenants FOR EACH ROW EXECUTE FUNCTION soren.sync_ai_profile();


--
-- Name: usage_alerts usage_alerts_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER usage_alerts_set_updated_at BEFORE UPDATE ON soren.usage_alerts FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: usage_llm usage_llm_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER usage_llm_set_updated_at BEFORE UPDATE ON soren.usage_llm FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: usage_records usage_records_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER usage_records_set_updated_at BEFORE UPDATE ON soren.usage_records FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: user_active_tenant user_active_tenant_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER user_active_tenant_set_updated_at BEFORE UPDATE ON soren.user_active_tenant FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: webhook_deliveries webhook_deliveries_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER webhook_deliveries_set_updated_at BEFORE UPDATE ON soren.webhook_deliveries FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: webhooks webhooks_drop_secret; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER webhooks_drop_secret AFTER DELETE ON soren.webhooks FOR EACH ROW EXECUTE FUNCTION soren.drop_webhook_secret();


--
-- Name: webhooks webhooks_set_updated_at; Type: TRIGGER; Schema: soren; Owner: -
--

CREATE TRIGGER webhooks_set_updated_at BEFORE UPDATE ON soren.webhooks FOR EACH ROW EXECUTE FUNCTION soren.set_updated_at();


--
-- Name: admins admins_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.admins
    ADD CONSTRAINT admins_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: organization_invites organization_invites_invited_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organization_invites
    ADD CONSTRAINT organization_invites_invited_by_fkey FOREIGN KEY (invited_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: organization_invites organization_invites_invited_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organization_invites
    ADD CONSTRAINT organization_invites_invited_user_id_fkey FOREIGN KEY (invited_user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: organization_invites organization_invites_org_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organization_invites
    ADD CONSTRAINT organization_invites_org_id_fkey FOREIGN KEY (org_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: organization_members organization_members_org_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organization_members
    ADD CONSTRAINT organization_members_org_id_fkey FOREIGN KEY (org_id) REFERENCES public.organizations(id) ON DELETE CASCADE;


--
-- Name: organization_members organization_members_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organization_members
    ADD CONSTRAINT organization_members_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: organizations organizations_created_by_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.organizations
    ADD CONSTRAINT organizations_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: profiles profiles_user_id_fkey; Type: FK CONSTRAINT; Schema: public; Owner: -
--

ALTER TABLE ONLY public.profiles
    ADD CONSTRAINT profiles_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: agents agents_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.agents
    ADD CONSTRAINT agents_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: agents agents_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.agents
    ADD CONSTRAINT agents_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: agents agents_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.agents
    ADD CONSTRAINT agents_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: alert_preferences alert_preferences_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_preferences
    ADD CONSTRAINT alert_preferences_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: alert_preferences alert_preferences_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_preferences
    ADD CONSTRAINT alert_preferences_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: alert_rules alert_rules_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_rules
    ADD CONSTRAINT alert_rules_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: alert_rules alert_rules_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.alert_rules
    ADD CONSTRAINT alert_rules_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: audit_logs audit_logs_tenant_id_fkey1; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs
    ADD CONSTRAINT audit_logs_tenant_id_fkey1 FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: connector_syncs connector_syncs_tenant_id_connector_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connector_syncs
    ADD CONSTRAINT connector_syncs_tenant_id_connector_id_fkey FOREIGN KEY (tenant_id, connector_id) REFERENCES soren.connectors(tenant_id, id) ON DELETE CASCADE;


--
-- Name: connector_syncs connector_syncs_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connector_syncs
    ADD CONSTRAINT connector_syncs_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: connectors connectors_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connectors
    ADD CONSTRAINT connectors_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: connectors connectors_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connectors
    ADD CONSTRAINT connectors_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: connectors connectors_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.connectors
    ADD CONSTRAINT connectors_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: correlation_mappings correlation_mappings_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.correlation_mappings
    ADD CONSTRAINT correlation_mappings_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: correlation_mappings correlation_mappings_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.correlation_mappings
    ADD CONSTRAINT correlation_mappings_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: correlation_mappings correlation_mappings_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.correlation_mappings
    ADD CONSTRAINT correlation_mappings_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id) ON DELETE CASCADE;


--
-- Name: diagnoses diagnoses_requested_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnoses
    ADD CONSTRAINT diagnoses_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: diagnoses diagnoses_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnoses
    ADD CONSTRAINT diagnoses_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: diagnoses diagnoses_tenant_id_incident_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnoses
    ADD CONSTRAINT diagnoses_tenant_id_incident_id_fkey FOREIGN KEY (tenant_id, incident_id) REFERENCES soren.incidents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: diagnosis_evidence diagnosis_evidence_enrichment_fk; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_enrichment_fk FOREIGN KEY (tenant_id, enrichment_id) REFERENCES soren.enrichments(tenant_id, id) ON DELETE SET NULL (enrichment_id);


--
-- Name: diagnosis_evidence diagnosis_evidence_global_chunk_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_global_chunk_id_fkey FOREIGN KEY (global_chunk_id) REFERENCES soren.global_knowledge_chunks(id) ON DELETE SET NULL;


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_chunk_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_chunk_id_fkey FOREIGN KEY (tenant_id, chunk_id) REFERENCES soren.knowledge_chunks(tenant_id, id) ON DELETE SET NULL (chunk_id);


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_diagnosis_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_diagnosis_id_fkey FOREIGN KEY (tenant_id, diagnosis_id) REFERENCES soren.diagnoses(tenant_id, id) ON DELETE CASCADE;


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_event_id_event_timestamp_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_event_id_event_timestamp_fkey FOREIGN KEY (tenant_id, event_id, event_timestamp) REFERENCES soren.events(tenant_id, id, "timestamp") ON DELETE SET NULL (event_id, event_timestamp);


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_raw_log_object_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_raw_log_object_id_fkey FOREIGN KEY (tenant_id, raw_log_object_id) REFERENCES soren.raw_log_objects(tenant_id, id) ON DELETE SET NULL (raw_log_object_id);


--
-- Name: diagnosis_evidence diagnosis_evidence_tenant_id_rule_match_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_evidence
    ADD CONSTRAINT diagnosis_evidence_tenant_id_rule_match_id_fkey FOREIGN KEY (tenant_id, rule_match_id) REFERENCES soren.rule_matches(tenant_id, id) ON DELETE SET NULL (rule_match_id);


--
-- Name: diagnosis_feedback diagnosis_feedback_reviewer_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_feedback
    ADD CONSTRAINT diagnosis_feedback_reviewer_id_fkey FOREIGN KEY (reviewer_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: diagnosis_feedback diagnosis_feedback_tenant_id_diagnosis_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_feedback
    ADD CONSTRAINT diagnosis_feedback_tenant_id_diagnosis_id_fkey FOREIGN KEY (tenant_id, diagnosis_id) REFERENCES soren.diagnoses(tenant_id, id) ON DELETE CASCADE;


--
-- Name: diagnosis_feedback diagnosis_feedback_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_feedback
    ADD CONSTRAINT diagnosis_feedback_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_tenant_id_diagnosis_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_hypotheses
    ADD CONSTRAINT diagnosis_hypotheses_tenant_id_diagnosis_id_fkey FOREIGN KEY (tenant_id, diagnosis_id) REFERENCES soren.diagnoses(tenant_id, id) ON DELETE CASCADE;


--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_hypotheses
    ADD CONSTRAINT diagnosis_hypotheses_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: diagnosis_recommendations diagnosis_recommendations_tenant_id_diagnosis_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_recommendations
    ADD CONSTRAINT diagnosis_recommendations_tenant_id_diagnosis_id_fkey FOREIGN KEY (tenant_id, diagnosis_id) REFERENCES soren.diagnoses(tenant_id, id) ON DELETE CASCADE;


--
-- Name: diagnosis_recommendations diagnosis_recommendations_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.diagnosis_recommendations
    ADD CONSTRAINT diagnosis_recommendations_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: enrichments enrichments_tenant_id_connector_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.enrichments
    ADD CONSTRAINT enrichments_tenant_id_connector_id_fkey FOREIGN KEY (tenant_id, connector_id) REFERENCES soren.connectors(tenant_id, id) ON DELETE SET NULL (connector_id);


--
-- Name: enrichments enrichments_tenant_id_diagnosis_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.enrichments
    ADD CONSTRAINT enrichments_tenant_id_diagnosis_id_fkey FOREIGN KEY (tenant_id, diagnosis_id) REFERENCES soren.diagnoses(tenant_id, id) ON DELETE CASCADE;


--
-- Name: enrichments enrichments_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.enrichments
    ADD CONSTRAINT enrichments_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: enrichments enrichments_tenant_id_mapping_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.enrichments
    ADD CONSTRAINT enrichments_tenant_id_mapping_id_fkey FOREIGN KEY (tenant_id, mapping_id) REFERENCES soren.correlation_mappings(tenant_id, id) ON DELETE SET NULL (mapping_id);


--
-- Name: events events_execution_fk; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE soren.events
    ADD CONSTRAINT events_execution_fk FOREIGN KEY (tenant_id, execution_ref) REFERENCES soren.executions(tenant_id, id) ON DELETE SET NULL (execution_ref);


--
-- Name: events events_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE soren.events
    ADD CONSTRAINT events_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: events events_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE soren.events
    ADD CONSTRAINT events_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: events events_tenant_id_raw_log_object_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE soren.events
    ADD CONSTRAINT events_tenant_id_raw_log_object_id_fkey FOREIGN KEY (tenant_id, raw_log_object_id) REFERENCES soren.raw_log_objects(tenant_id, id) ON DELETE SET NULL (raw_log_object_id);


--
-- Name: execution_merges execution_merges_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_merges
    ADD CONSTRAINT execution_merges_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: execution_merges execution_merges_tenant_id_merged_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_merges
    ADD CONSTRAINT execution_merges_tenant_id_merged_id_fkey FOREIGN KEY (tenant_id, merged_id) REFERENCES soren.executions(tenant_id, id) ON DELETE CASCADE;


--
-- Name: execution_merges execution_merges_tenant_id_survivor_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_merges
    ADD CONSTRAINT execution_merges_tenant_id_survivor_id_fkey FOREIGN KEY (tenant_id, survivor_id) REFERENCES soren.executions(tenant_id, id) ON DELETE CASCADE;


--
-- Name: execution_stats_hourly execution_stats_hourly_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_stats_hourly
    ADD CONSTRAINT execution_stats_hourly_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: execution_stats_hourly execution_stats_hourly_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.execution_stats_hourly
    ADD CONSTRAINT execution_stats_hourly_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id) ON DELETE CASCADE;


--
-- Name: executions executions_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.executions
    ADD CONSTRAINT executions_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: executions executions_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.executions
    ADD CONSTRAINT executions_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: executions executions_tenant_id_merged_into_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.executions
    ADD CONSTRAINT executions_tenant_id_merged_into_fkey FOREIGN KEY (tenant_id, merged_into) REFERENCES soren.executions(tenant_id, id) ON DELETE CASCADE;


--
-- Name: global_knowledge_chunks global_knowledge_chunks_document_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.global_knowledge_chunks
    ADD CONSTRAINT global_knowledge_chunks_document_id_fkey FOREIGN KEY (document_id) REFERENCES soren.global_knowledge_documents(id) ON DELETE CASCADE;


--
-- Name: idempotency_keys idempotency_keys_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.idempotency_keys
    ADD CONSTRAINT idempotency_keys_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: idempotency_keys idempotency_keys_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.idempotency_keys
    ADD CONSTRAINT idempotency_keys_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: import_mappings import_mappings_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_mappings
    ADD CONSTRAINT import_mappings_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: import_mappings import_mappings_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_mappings
    ADD CONSTRAINT import_mappings_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id) ON DELETE CASCADE;


--
-- Name: import_mappings import_mappings_updated_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_mappings
    ADD CONSTRAINT import_mappings_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: import_rejections import_rejections_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_rejections
    ADD CONSTRAINT import_rejections_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: import_rejections import_rejections_tenant_id_import_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.import_rejections
    ADD CONSTRAINT import_rejections_tenant_id_import_id_fkey FOREIGN KEY (tenant_id, import_id) REFERENCES soren.imports(tenant_id, id) ON DELETE CASCADE;


--
-- Name: imports imports_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.imports
    ADD CONSTRAINT imports_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: imports imports_tenant_id_duplicate_of_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.imports
    ADD CONSTRAINT imports_tenant_id_duplicate_of_fkey FOREIGN KEY (tenant_id, duplicate_of) REFERENCES soren.imports(tenant_id, id);


--
-- Name: imports imports_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.imports
    ADD CONSTRAINT imports_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: imports imports_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.imports
    ADD CONSTRAINT imports_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: imports imports_tenant_id_raw_log_object_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.imports
    ADD CONSTRAINT imports_tenant_id_raw_log_object_id_fkey FOREIGN KEY (tenant_id, raw_log_object_id) REFERENCES soren.raw_log_objects(tenant_id, id) ON DELETE SET NULL (raw_log_object_id);


--
-- Name: incident_comments incident_comments_author_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_comments
    ADD CONSTRAINT incident_comments_author_id_fkey FOREIGN KEY (author_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: incident_comments incident_comments_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_comments
    ADD CONSTRAINT incident_comments_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: incident_comments incident_comments_tenant_id_incident_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_comments
    ADD CONSTRAINT incident_comments_tenant_id_incident_id_fkey FOREIGN KEY (tenant_id, incident_id) REFERENCES soren.incidents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: incident_counters incident_counters_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_counters
    ADD CONSTRAINT incident_counters_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: incident_executions incident_executions_tenant_id_execution_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_executions
    ADD CONSTRAINT incident_executions_tenant_id_execution_id_fkey FOREIGN KEY (tenant_id, execution_id) REFERENCES soren.executions(tenant_id, id) ON DELETE CASCADE;


--
-- Name: incident_executions incident_executions_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_executions
    ADD CONSTRAINT incident_executions_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: incident_executions incident_executions_tenant_id_incident_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_executions
    ADD CONSTRAINT incident_executions_tenant_id_incident_id_fkey FOREIGN KEY (tenant_id, incident_id) REFERENCES soren.incidents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: incident_history incident_history_actor_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_history
    ADD CONSTRAINT incident_history_actor_id_fkey FOREIGN KEY (actor_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: incident_history incident_history_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_history
    ADD CONSTRAINT incident_history_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: incident_history incident_history_tenant_id_incident_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_history
    ADD CONSTRAINT incident_history_tenant_id_incident_id_fkey FOREIGN KEY (tenant_id, incident_id) REFERENCES soren.incidents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: incident_tickets incident_tickets_requested_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_tickets
    ADD CONSTRAINT incident_tickets_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: incident_tickets incident_tickets_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_tickets
    ADD CONSTRAINT incident_tickets_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: incident_tickets incident_tickets_tenant_id_incident_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_tickets
    ADD CONSTRAINT incident_tickets_tenant_id_incident_id_fkey FOREIGN KEY (tenant_id, incident_id) REFERENCES soren.incidents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: incident_tickets incident_tickets_tenant_id_rule_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incident_tickets
    ADD CONSTRAINT incident_tickets_tenant_id_rule_id_fkey FOREIGN KEY (tenant_id, rule_id) REFERENCES soren.alert_rules(tenant_id, id) ON DELETE SET NULL (rule_id);


--
-- Name: incidents incidents_assignee_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incidents
    ADD CONSTRAINT incidents_assignee_id_fkey FOREIGN KEY (assignee_id) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: incidents incidents_rule_code_rule_version_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incidents
    ADD CONSTRAINT incidents_rule_code_rule_version_fkey FOREIGN KEY (rule_code, rule_version) REFERENCES soren.rule_definitions(code, version);


--
-- Name: incidents incidents_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incidents
    ADD CONSTRAINT incidents_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: incidents incidents_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.incidents
    ADD CONSTRAINT incidents_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: ingestion_batches ingestion_batches_agent_fk; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_batches
    ADD CONSTRAINT ingestion_batches_agent_fk FOREIGN KEY (tenant_id, agent_id) REFERENCES soren.agents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: ingestion_batches ingestion_batches_connector_fk; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_batches
    ADD CONSTRAINT ingestion_batches_connector_fk FOREIGN KEY (tenant_id, connector_id) REFERENCES soren.connectors(tenant_id, id) ON DELETE CASCADE;


--
-- Name: ingestion_batches ingestion_batches_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_batches
    ADD CONSTRAINT ingestion_batches_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: ingestion_batches ingestion_batches_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_batches
    ADD CONSTRAINT ingestion_batches_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: ingestion_batches ingestion_batches_tenant_id_token_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_batches
    ADD CONSTRAINT ingestion_batches_tenant_id_token_id_fkey FOREIGN KEY (tenant_id, token_id) REFERENCES soren.ingestion_tokens(tenant_id, id);


--
-- Name: ingestion_tokens ingestion_tokens_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_tokens
    ADD CONSTRAINT ingestion_tokens_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: ingestion_tokens ingestion_tokens_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_tokens
    ADD CONSTRAINT ingestion_tokens_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: ingestion_tokens ingestion_tokens_tenant_id_integration_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.ingestion_tokens
    ADD CONSTRAINT ingestion_tokens_tenant_id_integration_id_fkey FOREIGN KEY (tenant_id, integration_id) REFERENCES soren.integrations(tenant_id, id);


--
-- Name: integrations integrations_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.integrations
    ADD CONSTRAINT integrations_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: integrations integrations_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.integrations
    ADD CONSTRAINT integrations_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: invitations invitations_invited_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.invitations
    ADD CONSTRAINT invitations_invited_by_fkey FOREIGN KEY (invited_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: invitations invitations_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.invitations
    ADD CONSTRAINT invitations_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: itsm_connections itsm_connections_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_connections
    ADD CONSTRAINT itsm_connections_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: itsm_connections itsm_connections_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_connections
    ADD CONSTRAINT itsm_connections_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: itsm_oauth_states itsm_oauth_states_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_oauth_states
    ADD CONSTRAINT itsm_oauth_states_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: itsm_oauth_states itsm_oauth_states_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.itsm_oauth_states
    ADD CONSTRAINT itsm_oauth_states_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: knowledge_chunks knowledge_chunks_tenant_id_document_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_chunks
    ADD CONSTRAINT knowledge_chunks_tenant_id_document_id_fkey FOREIGN KEY (tenant_id, document_id) REFERENCES soren.knowledge_documents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: knowledge_chunks knowledge_chunks_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_chunks
    ADD CONSTRAINT knowledge_chunks_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: knowledge_documents knowledge_documents_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_documents
    ADD CONSTRAINT knowledge_documents_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: knowledge_documents knowledge_documents_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_documents
    ADD CONSTRAINT knowledge_documents_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: knowledge_documents knowledge_documents_tenant_id_incident_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.knowledge_documents
    ADD CONSTRAINT knowledge_documents_tenant_id_incident_id_fkey FOREIGN KEY (tenant_id, incident_id) REFERENCES soren.incidents(tenant_id, id) ON DELETE SET NULL (incident_id);


--
-- Name: local_ai_settings local_ai_settings_tenant_id_agent_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_ai_settings
    ADD CONSTRAINT local_ai_settings_tenant_id_agent_id_fkey FOREIGN KEY (tenant_id, agent_id) REFERENCES soren.agents(tenant_id, id);


--
-- Name: local_ai_settings local_ai_settings_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_ai_settings
    ADD CONSTRAINT local_ai_settings_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: local_llm_requests local_llm_requests_tenant_id_agent_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_llm_requests
    ADD CONSTRAINT local_llm_requests_tenant_id_agent_id_fkey FOREIGN KEY (tenant_id, agent_id) REFERENCES soren.agents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: local_llm_requests local_llm_requests_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.local_llm_requests
    ADD CONSTRAINT local_llm_requests_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: membership_removals membership_removals_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.membership_removals
    ADD CONSTRAINT membership_removals_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: membership_removals membership_removals_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.membership_removals
    ADD CONSTRAINT membership_removals_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: memberships memberships_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.memberships
    ADD CONSTRAINT memberships_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: memberships memberships_tenant_id_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.memberships
    ADD CONSTRAINT memberships_tenant_id_user_id_fkey FOREIGN KEY (tenant_id, user_id) REFERENCES public.organization_members(org_id, user_id) ON DELETE CASCADE;


--
-- Name: notification_channels notification_channels_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_channels
    ADD CONSTRAINT notification_channels_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: notification_channels notification_channels_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_channels
    ADD CONSTRAINT notification_channels_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: notification_deliveries notification_deliveries_tenant_id_channel_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_deliveries
    ADD CONSTRAINT notification_deliveries_tenant_id_channel_id_fkey FOREIGN KEY (tenant_id, channel_id) REFERENCES soren.notification_channels(tenant_id, id) ON DELETE SET NULL (channel_id);


--
-- Name: notification_deliveries notification_deliveries_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_deliveries
    ADD CONSTRAINT notification_deliveries_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: notification_deliveries notification_deliveries_tenant_id_rule_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.notification_deliveries
    ADD CONSTRAINT notification_deliveries_tenant_id_rule_id_fkey FOREIGN KEY (tenant_id, rule_id) REFERENCES soren.alert_rules(tenant_id, id) ON DELETE SET NULL (rule_id);


--
-- Name: outbox_messages outbox_messages_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.outbox_messages
    ADD CONSTRAINT outbox_messages_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: push_subscriptions push_subscriptions_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.push_subscriptions
    ADD CONSTRAINT push_subscriptions_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: push_subscriptions push_subscriptions_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.push_subscriptions
    ADD CONSTRAINT push_subscriptions_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: raw_log_objects raw_log_objects_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.raw_log_objects
    ADD CONSTRAINT raw_log_objects_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: report_shares report_shares_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.report_shares
    ADD CONSTRAINT report_shares_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: report_shares report_shares_revoked_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.report_shares
    ADD CONSTRAINT report_shares_revoked_by_fkey FOREIGN KEY (revoked_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: report_shares report_shares_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.report_shares
    ADD CONSTRAINT report_shares_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: report_shares report_shares_tenant_id_report_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.report_shares
    ADD CONSTRAINT report_shares_tenant_id_report_id_fkey FOREIGN KEY (tenant_id, report_id) REFERENCES soren.reports(tenant_id, id) ON DELETE CASCADE;


--
-- Name: reports reports_requested_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.reports
    ADD CONSTRAINT reports_requested_by_fkey FOREIGN KEY (requested_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: reports reports_tenant_id_diagnosis_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.reports
    ADD CONSTRAINT reports_tenant_id_diagnosis_id_fkey FOREIGN KEY (tenant_id, diagnosis_id) REFERENCES soren.diagnoses(tenant_id, id) ON DELETE SET NULL (diagnosis_id);


--
-- Name: reports reports_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.reports
    ADD CONSTRAINT reports_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: reports reports_tenant_id_incident_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.reports
    ADD CONSTRAINT reports_tenant_id_incident_id_fkey FOREIGN KEY (tenant_id, incident_id) REFERENCES soren.incidents(tenant_id, id) ON DELETE CASCADE;


--
-- Name: retention_policies retention_policies_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.retention_policies
    ADD CONSTRAINT retention_policies_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: retention_policies retention_policies_updated_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.retention_policies
    ADD CONSTRAINT retention_policies_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: rule_matches rule_matches_rule_code_rule_version_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.rule_matches
    ADD CONSTRAINT rule_matches_rule_code_rule_version_fkey FOREIGN KEY (rule_code, rule_version) REFERENCES soren.rule_definitions(code, version);


--
-- Name: rule_matches rule_matches_tenant_id_execution_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.rule_matches
    ADD CONSTRAINT rule_matches_tenant_id_execution_id_fkey FOREIGN KEY (tenant_id, execution_id) REFERENCES soren.executions(tenant_id, id) ON DELETE CASCADE;


--
-- Name: rule_matches rule_matches_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.rule_matches
    ADD CONSTRAINT rule_matches_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: sanitization_rules sanitization_rules_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sanitization_rules
    ADD CONSTRAINT sanitization_rules_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: sanitization_rules sanitization_rules_updated_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sanitization_rules
    ADD CONSTRAINT sanitization_rules_updated_by_fkey FOREIGN KEY (updated_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: sso_connections sso_connections_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_connections
    ADD CONSTRAINT sso_connections_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: sso_connections sso_connections_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_connections
    ADD CONSTRAINT sso_connections_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: sso_domains sso_domains_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_domains
    ADD CONSTRAINT sso_domains_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: sso_group_roles sso_group_roles_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_group_roles
    ADD CONSTRAINT sso_group_roles_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: sso_scim_users sso_scim_users_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.sso_scim_users
    ADD CONSTRAINT sso_scim_users_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: tenants tenants_deletion_requested_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.tenants
    ADD CONSTRAINT tenants_deletion_requested_by_fkey FOREIGN KEY (deletion_requested_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: tenants tenants_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.tenants
    ADD CONSTRAINT tenants_id_fkey FOREIGN KEY (id) REFERENCES public.organizations(id) ON DELETE RESTRICT;


--
-- Name: usage_alerts usage_alerts_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_alerts
    ADD CONSTRAINT usage_alerts_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: usage_deltas usage_deltas_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_deltas
    ADD CONSTRAINT usage_deltas_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: usage_llm usage_llm_tenant_id_diagnosis_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_llm
    ADD CONSTRAINT usage_llm_tenant_id_diagnosis_id_fkey FOREIGN KEY (tenant_id, diagnosis_id) REFERENCES soren.diagnoses(tenant_id, id) ON DELETE SET NULL (diagnosis_id);


--
-- Name: usage_llm usage_llm_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_llm
    ADD CONSTRAINT usage_llm_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: usage_records usage_records_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.usage_records
    ADD CONSTRAINT usage_records_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: user_active_tenant user_active_tenant_tenant_id_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.user_active_tenant
    ADD CONSTRAINT user_active_tenant_tenant_id_user_id_fkey FOREIGN KEY (tenant_id, user_id) REFERENCES soren.memberships(tenant_id, user_id) ON DELETE CASCADE;


--
-- Name: user_active_tenant user_active_tenant_user_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.user_active_tenant
    ADD CONSTRAINT user_active_tenant_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE;


--
-- Name: webhook_deliveries webhook_deliveries_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: webhook_deliveries webhook_deliveries_tenant_id_resent_from_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_tenant_id_resent_from_fkey FOREIGN KEY (tenant_id, resent_from) REFERENCES soren.webhook_deliveries(tenant_id, id) ON DELETE SET NULL (resent_from);


--
-- Name: webhook_deliveries webhook_deliveries_tenant_id_webhook_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhook_deliveries
    ADD CONSTRAINT webhook_deliveries_tenant_id_webhook_id_fkey FOREIGN KEY (tenant_id, webhook_id) REFERENCES soren.webhooks(tenant_id, id) ON DELETE CASCADE;


--
-- Name: webhooks webhooks_created_by_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhooks
    ADD CONSTRAINT webhooks_created_by_fkey FOREIGN KEY (created_by) REFERENCES auth.users(id) ON DELETE SET NULL;


--
-- Name: webhooks webhooks_tenant_id_fkey; Type: FK CONSTRAINT; Schema: soren; Owner: -
--

ALTER TABLE ONLY soren.webhooks
    ADD CONSTRAINT webhooks_tenant_id_fkey FOREIGN KEY (tenant_id) REFERENCES soren.tenants(id) ON DELETE CASCADE;


--
-- Name: admins; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.admins ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles owner reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "owner reads" ON public.profiles FOR SELECT TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: profiles owner updates; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "owner updates" ON public.profiles FOR UPDATE TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid))) WITH CHECK ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: organization_members member reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "member reads" ON public.organization_members FOR SELECT TO authenticated USING ((( SELECT public.org_role(organization_members.org_id) AS org_role) IS NOT NULL));


--
-- Name: organizations member reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "member reads" ON public.organizations FOR SELECT TO authenticated USING ((( SELECT public.org_role(organizations.id) AS org_role) IS NOT NULL));


--
-- Name: organization_invites; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.organization_invites ENABLE ROW LEVEL SECURITY;

--
-- Name: organization_members; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.organization_members ENABLE ROW LEVEL SECURITY;

--
-- Name: organizations; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.organizations ENABLE ROW LEVEL SECURITY;

--
-- Name: profiles; Type: ROW SECURITY; Schema: public; Owner: -
--

ALTER TABLE public.profiles ENABLE ROW LEVEL SECURITY;

--
-- Name: organization_invites manager or invitee reads; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "manager or invitee reads" ON public.organization_invites FOR SELECT TO authenticated USING (((( SELECT public.org_role(organization_invites.org_id) AS org_role) = ANY (ARRAY['owner'::text, 'maintainer'::text])) OR (invited_user_id = ( SELECT auth.uid() AS uid)) OR ((email IS NOT NULL) AND (email = ( SELECT public.my_confirmed_email() AS my_confirmed_email)))));


--
-- Name: admins second factor; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "second factor" ON public.admins AS RESTRICTIVE TO authenticated USING (( SELECT public.second_factor_ok() AS second_factor_ok)) WITH CHECK (( SELECT public.second_factor_ok() AS second_factor_ok));


--
-- Name: organization_invites second factor; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "second factor" ON public.organization_invites AS RESTRICTIVE TO authenticated USING (( SELECT public.second_factor_ok() AS second_factor_ok)) WITH CHECK (( SELECT public.second_factor_ok() AS second_factor_ok));


--
-- Name: organization_members second factor; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "second factor" ON public.organization_members AS RESTRICTIVE TO authenticated USING (( SELECT public.second_factor_ok() AS second_factor_ok)) WITH CHECK (( SELECT public.second_factor_ok() AS second_factor_ok));


--
-- Name: organizations second factor; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "second factor" ON public.organizations AS RESTRICTIVE TO authenticated USING (( SELECT public.second_factor_ok() AS second_factor_ok)) WITH CHECK (( SELECT public.second_factor_ok() AS second_factor_ok));


--
-- Name: profiles second factor; Type: POLICY; Schema: public; Owner: -
--

CREATE POLICY "second factor" ON public.profiles AS RESTRICTIVE TO authenticated USING (( SELECT public.second_factor_ok() AS second_factor_ok)) WITH CHECK (( SELECT public.second_factor_ok() AS second_factor_ok));


--
-- Name: agents; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.agents ENABLE ROW LEVEL SECURITY;

--
-- Name: agents agents_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY agents_select ON soren.agents FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: ai_profile_checks; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.ai_profile_checks ENABLE ROW LEVEL SECURITY;

--
-- Name: alert_preferences; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.alert_preferences ENABLE ROW LEVEL SECURITY;

--
-- Name: alert_preferences alert_preferences_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY alert_preferences_own ON soren.alert_preferences TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid)))) WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: alert_rules; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.alert_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: alert_rules alert_rules_delete; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY alert_rules_delete ON soren.alert_rules FOR DELETE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: alert_rules alert_rules_insert; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY alert_rules_insert ON soren.alert_rules FOR INSERT TO authenticated WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: alert_rules alert_rules_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY alert_rules_select ON soren.alert_rules FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: alert_rules alert_rules_update; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY alert_rules_update ON soren.alert_rules FOR UPDATE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager))) WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: audit_logs; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2026_10; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2026_10 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2026_11; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2026_11 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2026_12; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2026_12 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_01; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_01 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_02; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_02 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_03; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_03 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_04; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_04 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_05; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_05 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_06; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_06 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_07; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_07 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_08; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_08 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_09; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_09 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_10; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_10 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_11; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_11 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_2027_12; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_2027_12 ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs_default; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.audit_logs_default ENABLE ROW LEVEL SECURITY;

--
-- Name: audit_logs audit_logs_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY audit_logs_select ON soren.audit_logs FOR SELECT TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text]) AS has_member_role) AND (( SELECT soren.current_aal() AS current_aal) = 'aal2'::text)));


--
-- Name: connector_syncs; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.connector_syncs ENABLE ROW LEVEL SECURITY;

--
-- Name: connector_syncs connector_syncs_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY connector_syncs_select ON soren.connector_syncs FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: connectors; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.connectors ENABLE ROW LEVEL SECURITY;

--
-- Name: connectors connectors_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY connectors_select ON soren.connectors FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: correlation_mappings; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.correlation_mappings ENABLE ROW LEVEL SECURITY;

--
-- Name: correlation_mappings correlation_mappings_delete; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY correlation_mappings_delete ON soren.correlation_mappings FOR DELETE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: correlation_mappings correlation_mappings_insert; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY correlation_mappings_insert ON soren.correlation_mappings FOR INSERT TO authenticated WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: correlation_mappings correlation_mappings_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY correlation_mappings_select ON soren.correlation_mappings FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: correlation_mappings correlation_mappings_update; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY correlation_mappings_update ON soren.correlation_mappings FOR UPDATE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager))) WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: deletion_receipts; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.deletion_receipts ENABLE ROW LEVEL SECURITY;

--
-- Name: diagnoses; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.diagnoses ENABLE ROW LEVEL SECURITY;

--
-- Name: diagnoses diagnoses_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY diagnoses_select ON soren.diagnoses FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: diagnosis_evidence; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.diagnosis_evidence ENABLE ROW LEVEL SECURITY;

--
-- Name: diagnosis_evidence diagnosis_evidence_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY diagnosis_evidence_select ON soren.diagnosis_evidence FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: diagnosis_feedback; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.diagnosis_feedback ENABLE ROW LEVEL SECURITY;

--
-- Name: diagnosis_feedback diagnosis_feedback_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY diagnosis_feedback_select ON soren.diagnosis_feedback FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: diagnosis_hypotheses; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.diagnosis_hypotheses ENABLE ROW LEVEL SECURITY;

--
-- Name: diagnosis_hypotheses diagnosis_hypotheses_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY diagnosis_hypotheses_select ON soren.diagnosis_hypotheses FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: diagnosis_recommendations; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.diagnosis_recommendations ENABLE ROW LEVEL SECURITY;

--
-- Name: diagnosis_recommendations diagnosis_recommendations_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY diagnosis_recommendations_select ON soren.diagnosis_recommendations FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: enrichments; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.enrichments ENABLE ROW LEVEL SECURITY;

--
-- Name: enrichments enrichments_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY enrichments_select ON soren.enrichments FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: events; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.events ENABLE ROW LEVEL SECURITY;

--
-- Name: events events_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY events_select ON soren.events FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: execution_merges; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.execution_merges ENABLE ROW LEVEL SECURITY;

--
-- Name: execution_merges execution_merges_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY execution_merges_select ON soren.execution_merges FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: execution_stats_dirty; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.execution_stats_dirty ENABLE ROW LEVEL SECURITY;

--
-- Name: execution_stats_hourly; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.execution_stats_hourly ENABLE ROW LEVEL SECURITY;

--
-- Name: execution_stats_hourly execution_stats_hourly_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY execution_stats_hourly_select ON soren.execution_stats_hourly FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: executions; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.executions ENABLE ROW LEVEL SECURITY;

--
-- Name: executions executions_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY executions_select ON soren.executions FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: global_knowledge_chunks; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.global_knowledge_chunks ENABLE ROW LEVEL SECURITY;

--
-- Name: global_knowledge_chunks global_knowledge_chunks_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY global_knowledge_chunks_select ON soren.global_knowledge_chunks FOR SELECT TO authenticated USING (true);


--
-- Name: global_knowledge_documents; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.global_knowledge_documents ENABLE ROW LEVEL SECURITY;

--
-- Name: global_knowledge_documents global_knowledge_documents_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY global_knowledge_documents_select ON soren.global_knowledge_documents FOR SELECT TO authenticated USING (true);


--
-- Name: idempotency_keys; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.idempotency_keys ENABLE ROW LEVEL SECURITY;

--
-- Name: idempotency_keys idempotency_keys_delete_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY idempotency_keys_delete_own ON soren.idempotency_keys FOR DELETE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: idempotency_keys idempotency_keys_insert_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY idempotency_keys_insert_own ON soren.idempotency_keys FOR INSERT TO authenticated WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: idempotency_keys idempotency_keys_select_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY idempotency_keys_select_own ON soren.idempotency_keys FOR SELECT TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: idempotency_keys idempotency_keys_update_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY idempotency_keys_update_own ON soren.idempotency_keys FOR UPDATE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid)))) WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid))));


--
-- Name: import_mappings; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.import_mappings ENABLE ROW LEVEL SECURITY;

--
-- Name: import_mappings import_mappings_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY import_mappings_select ON soren.import_mappings FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: import_rejections; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.import_rejections ENABLE ROW LEVEL SECURITY;

--
-- Name: import_rejections import_rejections_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY import_rejections_select ON soren.import_rejections FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: imports; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.imports ENABLE ROW LEVEL SECURITY;

--
-- Name: imports imports_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY imports_select ON soren.imports FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: incident_comments; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.incident_comments ENABLE ROW LEVEL SECURITY;

--
-- Name: incident_comments incident_comments_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY incident_comments_select ON soren.incident_comments FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: incident_counters; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.incident_counters ENABLE ROW LEVEL SECURITY;

--
-- Name: incident_executions; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.incident_executions ENABLE ROW LEVEL SECURITY;

--
-- Name: incident_executions incident_executions_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY incident_executions_select ON soren.incident_executions FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: incident_history; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.incident_history ENABLE ROW LEVEL SECURITY;

--
-- Name: incident_history incident_history_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY incident_history_select ON soren.incident_history FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: incident_tickets; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.incident_tickets ENABLE ROW LEVEL SECURITY;

--
-- Name: incident_tickets incident_tickets_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY incident_tickets_select ON soren.incident_tickets FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: incidents; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.incidents ENABLE ROW LEVEL SECURITY;

--
-- Name: incidents incidents_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY incidents_select ON soren.incidents FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: ingestion_batches; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.ingestion_batches ENABLE ROW LEVEL SECURITY;

--
-- Name: ingestion_tokens; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.ingestion_tokens ENABLE ROW LEVEL SECURITY;

--
-- Name: ingestion_tokens ingestion_tokens_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY ingestion_tokens_select ON soren.ingestion_tokens FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: integrations; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.integrations ENABLE ROW LEVEL SECURITY;

--
-- Name: integrations integrations_delete; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY integrations_delete ON soren.integrations FOR DELETE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: integrations integrations_insert; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY integrations_insert ON soren.integrations FOR INSERT TO authenticated WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: integrations integrations_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY integrations_select ON soren.integrations FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: integrations integrations_update; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY integrations_update ON soren.integrations FOR UPDATE TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (archived_at IS NULL) AND ( SELECT soren.is_manager() AS is_manager))) WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: invitations; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.invitations ENABLE ROW LEVEL SECURITY;

--
-- Name: itsm_connections; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.itsm_connections ENABLE ROW LEVEL SECURITY;

--
-- Name: itsm_connections itsm_connections_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY itsm_connections_select ON soren.itsm_connections FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: itsm_oauth_states; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.itsm_oauth_states ENABLE ROW LEVEL SECURITY;

--
-- Name: knowledge_chunks; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.knowledge_chunks ENABLE ROW LEVEL SECURITY;

--
-- Name: knowledge_chunks knowledge_chunks_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY knowledge_chunks_select ON soren.knowledge_chunks FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: knowledge_documents; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.knowledge_documents ENABLE ROW LEVEL SECURITY;

--
-- Name: knowledge_documents knowledge_documents_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY knowledge_documents_select ON soren.knowledge_documents FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: local_ai_settings; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.local_ai_settings ENABLE ROW LEVEL SECURITY;

--
-- Name: local_ai_settings local_ai_settings_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY local_ai_settings_select ON soren.local_ai_settings FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: local_llm_requests; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.local_llm_requests ENABLE ROW LEVEL SECURITY;

--
-- Name: membership_removals; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.membership_removals ENABLE ROW LEVEL SECURITY;

--
-- Name: memberships; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.memberships ENABLE ROW LEVEL SECURITY;

--
-- Name: memberships memberships_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY memberships_select ON soren.memberships FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: notification_channels; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.notification_channels ENABLE ROW LEVEL SECURITY;

--
-- Name: notification_channels notification_channels_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY notification_channels_select ON soren.notification_channels FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: notification_deliveries; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.notification_deliveries ENABLE ROW LEVEL SECURITY;

--
-- Name: notification_deliveries notification_deliveries_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY notification_deliveries_select ON soren.notification_deliveries FOR SELECT TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: outbox_messages; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.outbox_messages ENABLE ROW LEVEL SECURITY;

--
-- Name: plan_limits; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.plan_limits ENABLE ROW LEVEL SECURITY;

--
-- Name: plan_limits plan_limits_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY plan_limits_select ON soren.plan_limits FOR SELECT TO authenticated USING (true);


--
-- Name: platform_jobs; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.platform_jobs ENABLE ROW LEVEL SECURITY;

--
-- Name: push_subscriptions; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.push_subscriptions ENABLE ROW LEVEL SECURITY;

--
-- Name: push_subscriptions push_subscriptions_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY push_subscriptions_own ON soren.push_subscriptions TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid)))) WITH CHECK (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (user_id = ( SELECT auth.uid() AS uid)) AND (EXISTS ( SELECT 1
   FROM soren.memberships m
  WHERE ((m.tenant_id = push_subscriptions.tenant_id) AND (m.user_id = ( SELECT auth.uid() AS uid)))))));


--
-- Name: raw_log_objects; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.raw_log_objects ENABLE ROW LEVEL SECURITY;

--
-- Name: raw_log_objects raw_log_objects_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY raw_log_objects_select ON soren.raw_log_objects FOR SELECT TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AS has_member_role)));


--
-- Name: report_shares; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.report_shares ENABLE ROW LEVEL SECURITY;

--
-- Name: report_shares report_shares_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY report_shares_select ON soren.report_shares FOR SELECT TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AS has_member_role)));


--
-- Name: reports; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.reports ENABLE ROW LEVEL SECURITY;

--
-- Name: reports reports_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY reports_select ON soren.reports FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: retention_policies; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.retention_policies ENABLE ROW LEVEL SECURITY;

--
-- Name: retention_policies retention_policies_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY retention_policies_select ON soren.retention_policies FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: rule_definitions; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.rule_definitions ENABLE ROW LEVEL SECURITY;

--
-- Name: rule_definitions rule_definitions_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY rule_definitions_select ON soren.rule_definitions FOR SELECT TO authenticated USING (true);


--
-- Name: rule_matches; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.rule_matches ENABLE ROW LEVEL SECURITY;

--
-- Name: rule_matches rule_matches_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY rule_matches_select ON soren.rule_matches FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: sanitization_rules; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.sanitization_rules ENABLE ROW LEVEL SECURITY;

--
-- Name: sanitization_rules sanitization_rules_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY sanitization_rules_select ON soren.sanitization_rules FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: sso_connections; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.sso_connections ENABLE ROW LEVEL SECURITY;

--
-- Name: sso_connections sso_connections_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY sso_connections_select ON soren.sso_connections FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: sso_domains; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.sso_domains ENABLE ROW LEVEL SECURITY;

--
-- Name: sso_domains sso_domains_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY sso_domains_select ON soren.sso_domains FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: sso_group_roles; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.sso_group_roles ENABLE ROW LEVEL SECURITY;

--
-- Name: sso_group_roles sso_group_roles_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY sso_group_roles_select ON soren.sso_group_roles FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: sso_scim_users; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.sso_scim_users ENABLE ROW LEVEL SECURITY;

--
-- Name: sso_scim_users sso_scim_users_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY sso_scim_users_select ON soren.sso_scim_users FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: tenants; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.tenants ENABLE ROW LEVEL SECURITY;

--
-- Name: tenants tenants_select_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY tenants_select_own ON soren.tenants FOR SELECT TO authenticated USING ((id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: tenants tenants_update_by_admin; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY tenants_update_by_admin ON soren.tenants FOR UPDATE TO authenticated USING (((id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.has_role(VARIADIC ARRAY['owner'::text, 'admin'::text]) AS has_role) AND (( SELECT soren.current_aal() AS current_aal) = 'aal2'::text))) WITH CHECK ((id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: usage_alerts; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.usage_alerts ENABLE ROW LEVEL SECURITY;

--
-- Name: usage_alerts usage_alerts_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY usage_alerts_select ON soren.usage_alerts FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: usage_deltas; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.usage_deltas ENABLE ROW LEVEL SECURITY;

--
-- Name: usage_llm; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.usage_llm ENABLE ROW LEVEL SECURITY;

--
-- Name: usage_llm usage_llm_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY usage_llm_select ON soren.usage_llm FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: usage_records; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.usage_records ENABLE ROW LEVEL SECURITY;

--
-- Name: usage_records usage_records_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY usage_records_select ON soren.usage_records FOR SELECT TO authenticated USING ((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)));


--
-- Name: user_active_tenant; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.user_active_tenant ENABLE ROW LEVEL SECURITY;

--
-- Name: user_active_tenant user_active_tenant_select_own; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY user_active_tenant_select_own ON soren.user_active_tenant FOR SELECT TO authenticated USING ((user_id = ( SELECT auth.uid() AS uid)));


--
-- Name: webhook_deliveries; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.webhook_deliveries ENABLE ROW LEVEL SECURITY;

--
-- Name: webhook_deliveries webhook_deliveries_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY webhook_deliveries_select ON soren.webhook_deliveries FOR SELECT TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: webhooks; Type: ROW SECURITY; Schema: soren; Owner: -
--

ALTER TABLE soren.webhooks ENABLE ROW LEVEL SECURITY;

--
-- Name: webhooks webhooks_select; Type: POLICY; Schema: soren; Owner: -
--

CREATE POLICY webhooks_select ON soren.webhooks FOR SELECT TO authenticated USING (((tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND ( SELECT soren.is_manager() AS is_manager)));


--
-- Name: SCHEMA public; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA public TO anon;
GRANT USAGE ON SCHEMA public TO authenticated;
GRANT USAGE ON SCHEMA public TO service_role;


--
-- Name: SCHEMA soren; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA soren TO authenticated;
GRANT USAGE ON SCHEMA soren TO service_role;
GRANT USAGE ON SCHEMA soren TO supabase_auth_admin;
GRANT USAGE ON SCHEMA soren TO anon;


--
-- Name: SCHEMA soren_read; Type: ACL; Schema: -; Owner: -
--

GRANT USAGE ON SCHEMA soren_read TO authenticated;


--
-- Name: FUNCTION accept_invite(invite uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.accept_invite(invite uuid) TO anon;
GRANT ALL ON FUNCTION public.accept_invite(invite uuid) TO authenticated;
GRANT ALL ON FUNCTION public.accept_invite(invite uuid) TO service_role;


--
-- Name: FUNCTION account_has_password(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.account_has_password() FROM PUBLIC;
GRANT ALL ON FUNCTION public.account_has_password() TO authenticated;
GRANT ALL ON FUNCTION public.account_has_password() TO service_role;


--
-- Name: FUNCTION create_organization(name text, slug text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.create_organization(name text, slug text) TO anon;
GRANT ALL ON FUNCTION public.create_organization(name text, slug text) TO authenticated;
GRANT ALL ON FUNCTION public.create_organization(name text, slug text) TO service_role;


--
-- Name: FUNCTION decline_invite(invite uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.decline_invite(invite uuid) TO anon;
GRANT ALL ON FUNCTION public.decline_invite(invite uuid) TO authenticated;
GRANT ALL ON FUNCTION public.decline_invite(invite uuid) TO service_role;


--
-- Name: FUNCTION delete_organization(org uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.delete_organization(org uuid) TO anon;
GRANT ALL ON FUNCTION public.delete_organization(org uuid) TO authenticated;
GRANT ALL ON FUNCTION public.delete_organization(org uuid) TO service_role;


--
-- Name: FUNCTION find_users(query text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.find_users(query text) TO anon;
GRANT ALL ON FUNCTION public.find_users(query text) TO authenticated;
GRANT ALL ON FUNCTION public.find_users(query text) TO service_role;


--
-- Name: FUNCTION invite_member(org uuid, target text, role text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.invite_member(org uuid, target text, role text) TO anon;
GRANT ALL ON FUNCTION public.invite_member(org uuid, target text, role text) TO authenticated;
GRANT ALL ON FUNCTION public.invite_member(org uuid, target text, role text) TO service_role;


--
-- Name: FUNCTION is_admin(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.is_admin() FROM PUBLIC;
GRANT ALL ON FUNCTION public.is_admin() TO anon;
GRANT ALL ON FUNCTION public.is_admin() TO authenticated;
GRANT ALL ON FUNCTION public.is_admin() TO service_role;


--
-- Name: FUNCTION leave_organization(org uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.leave_organization(org uuid) TO anon;
GRANT ALL ON FUNCTION public.leave_organization(org uuid) TO authenticated;
GRANT ALL ON FUNCTION public.leave_organization(org uuid) TO service_role;


--
-- Name: FUNCTION my_confirmed_email(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.my_confirmed_email() TO anon;
GRANT ALL ON FUNCTION public.my_confirmed_email() TO authenticated;
GRANT ALL ON FUNCTION public.my_confirmed_email() TO service_role;


--
-- Name: TABLE organization_invites; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.organization_invites TO authenticated;
GRANT ALL ON TABLE public.organization_invites TO service_role;


--
-- Name: FUNCTION my_invite(invite uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.my_invite(invite uuid) TO anon;
GRANT ALL ON FUNCTION public.my_invite(invite uuid) TO authenticated;
GRANT ALL ON FUNCTION public.my_invite(invite uuid) TO service_role;


--
-- Name: FUNCTION my_invites(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.my_invites() TO anon;
GRANT ALL ON FUNCTION public.my_invites() TO authenticated;
GRANT ALL ON FUNCTION public.my_invites() TO service_role;


--
-- Name: FUNCTION org_require(org uuid, allowed text[]); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.org_require(org uuid, allowed text[]) TO anon;
GRANT ALL ON FUNCTION public.org_require(org uuid, allowed text[]) TO authenticated;
GRANT ALL ON FUNCTION public.org_require(org uuid, allowed text[]) TO service_role;


--
-- Name: FUNCTION org_role(org uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.org_role(org uuid) TO anon;
GRANT ALL ON FUNCTION public.org_role(org uuid) TO authenticated;
GRANT ALL ON FUNCTION public.org_role(org uuid) TO service_role;


--
-- Name: FUNCTION organization_invites_view(org uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.organization_invites_view(org uuid) TO anon;
GRANT ALL ON FUNCTION public.organization_invites_view(org uuid) TO authenticated;
GRANT ALL ON FUNCTION public.organization_invites_view(org uuid) TO service_role;


--
-- Name: FUNCTION organization_members_keep_owner(); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.organization_members_keep_owner() TO anon;
GRANT ALL ON FUNCTION public.organization_members_keep_owner() TO authenticated;
GRANT ALL ON FUNCTION public.organization_members_keep_owner() TO service_role;


--
-- Name: FUNCTION organization_members_view(org uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.organization_members_view(org uuid) TO anon;
GRANT ALL ON FUNCTION public.organization_members_view(org uuid) TO authenticated;
GRANT ALL ON FUNCTION public.organization_members_view(org uuid) TO service_role;


--
-- Name: FUNCTION profile_avatar(meta jsonb); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.profile_avatar(meta jsonb) TO anon;
GRANT ALL ON FUNCTION public.profile_avatar(meta jsonb) TO authenticated;
GRANT ALL ON FUNCTION public.profile_avatar(meta jsonb) TO service_role;


--
-- Name: FUNCTION profile_name(meta jsonb, email text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.profile_name(meta jsonb, email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.profile_name(meta jsonb, email text) TO service_role;


--
-- Name: FUNCTION profile_photo_clear(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.profile_photo_clear() FROM PUBLIC;
GRANT ALL ON FUNCTION public.profile_photo_clear() TO authenticated;
GRANT ALL ON FUNCTION public.profile_photo_clear() TO service_role;


--
-- Name: FUNCTION profile_photo_set(url text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.profile_photo_set(url text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.profile_photo_set(url text) TO authenticated;
GRANT ALL ON FUNCTION public.profile_photo_set(url text) TO service_role;


--
-- Name: FUNCTION profiles_avatar(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.profiles_avatar() FROM PUBLIC;
GRANT ALL ON FUNCTION public.profiles_avatar() TO service_role;


--
-- Name: FUNCTION profiles_create(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.profiles_create() FROM PUBLIC;
GRANT ALL ON FUNCTION public.profiles_create() TO service_role;


--
-- Name: FUNCTION profiles_touch(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.profiles_touch() FROM PUBLIC;
GRANT ALL ON FUNCTION public.profiles_touch() TO service_role;


--
-- Name: FUNCTION remove_member(org uuid, member uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.remove_member(org uuid, member uuid) TO anon;
GRANT ALL ON FUNCTION public.remove_member(org uuid, member uuid) TO authenticated;
GRANT ALL ON FUNCTION public.remove_member(org uuid, member uuid) TO service_role;


--
-- Name: FUNCTION rename_organization(org uuid, name text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.rename_organization(org uuid, name text) TO anon;
GRANT ALL ON FUNCTION public.rename_organization(org uuid, name text) TO authenticated;
GRANT ALL ON FUNCTION public.rename_organization(org uuid, name text) TO service_role;


--
-- Name: FUNCTION revoke_invite(invite uuid); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.revoke_invite(invite uuid) TO anon;
GRANT ALL ON FUNCTION public.revoke_invite(invite uuid) TO authenticated;
GRANT ALL ON FUNCTION public.revoke_invite(invite uuid) TO service_role;


--
-- Name: FUNCTION second_factor_ok(); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.second_factor_ok() FROM PUBLIC;
GRANT ALL ON FUNCTION public.second_factor_ok() TO anon;
GRANT ALL ON FUNCTION public.second_factor_ok() TO authenticated;
GRANT ALL ON FUNCTION public.second_factor_ok() TO service_role;


--
-- Name: FUNCTION set_member_role(org uuid, member uuid, role text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.set_member_role(org uuid, member uuid, role text) TO anon;
GRANT ALL ON FUNCTION public.set_member_role(org uuid, member uuid, role text) TO authenticated;
GRANT ALL ON FUNCTION public.set_member_role(org uuid, member uuid, role text) TO service_role;


--
-- Name: FUNCTION username_available(name text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.username_available(name text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.username_available(name text) TO authenticated;
GRANT ALL ON FUNCTION public.username_available(name text) TO service_role;


--
-- Name: FUNCTION username_base(meta jsonb, email text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.username_base(meta jsonb, email text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.username_base(meta jsonb, email text) TO service_role;


--
-- Name: FUNCTION username_free(base text); Type: ACL; Schema: public; Owner: -
--

REVOKE ALL ON FUNCTION public.username_free(base text) FROM PUBLIC;
GRANT ALL ON FUNCTION public.username_free(base text) TO service_role;


--
-- Name: FUNCTION username_ok(name text); Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON FUNCTION public.username_ok(name text) TO anon;
GRANT ALL ON FUNCTION public.username_ok(name text) TO authenticated;
GRANT ALL ON FUNCTION public.username_ok(name text) TO service_role;


--
-- Name: FUNCTION accept_agent_batch(secret_hash text, events jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.accept_agent_batch(secret_hash text, events jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.accept_agent_batch(secret_hash text, events jsonb) TO anon;


--
-- Name: FUNCTION accept_ingestion_batch(token_hash text, events jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.accept_ingestion_batch(token_hash text, events jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.accept_ingestion_batch(token_hash text, events jsonb) TO anon;
GRANT ALL ON FUNCTION soren.accept_ingestion_batch(token_hash text, events jsonb) TO authenticated;


--
-- Name: FUNCTION accept_invitation(token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.accept_invitation(token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.accept_invitation(token_hash text) TO authenticated;


--
-- Name: FUNCTION access_problem(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.access_problem() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.access_problem() TO authenticated;
GRANT ALL ON FUNCTION soren.access_problem() TO service_role;


--
-- Name: TABLE report_shares; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.report_shares TO service_role;


--
-- Name: COLUMN report_shares.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.report_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(report_id) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.expires_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(expires_at) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.revoked_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(revoked_at) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.revoked_by; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(revoked_by) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.access_count; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(access_count) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.last_accessed_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_accessed_at) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.created_by; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_by) ON TABLE soren.report_shares TO authenticated;


--
-- Name: COLUMN report_shares.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.report_shares TO authenticated;


--
-- Name: FUNCTION active_report_share(token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.active_report_share(token_hash text) FROM PUBLIC;


--
-- Name: FUNCTION add_incident_comment(target uuid, body text, mentioned uuid[]); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.add_incident_comment(target uuid, body text, mentioned uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.add_incident_comment(target uuid, body text, mentioned uuid[]) TO authenticated;


--
-- Name: FUNCTION add_sso_domain(domain text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.add_sso_domain(domain text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.add_sso_domain(domain text) TO authenticated;


--
-- Name: FUNCTION agent_seen(secret_hash text, version text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.agent_seen(secret_hash text, version text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.agent_seen(secret_hash text, version text) TO anon;


--
-- Name: FUNCTION ai_profile_status(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.ai_profile_status() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.ai_profile_status() TO authenticated;


--
-- Name: FUNCTION alert_audience(tenant uuid, everyone boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.alert_audience(tenant uuid, everyone boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.alert_audience(tenant uuid, everyone boolean) TO service_role;


--
-- Name: FUNCTION assign_incident_number(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.assign_incident_number() FROM PUBLIC;


--
-- Name: FUNCTION audit_change(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.audit_change() FROM PUBLIC;


--
-- Name: FUNCTION available_organizations(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.available_organizations() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.available_organizations() TO authenticated;


--
-- Name: FUNCTION can_export(kind text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.can_export(kind text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.can_export(kind text) TO authenticated;


--
-- Name: FUNCTION cancel_tenant_deletion(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.cancel_tenant_deletion() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.cancel_tenant_deletion() TO authenticated;


--
-- Name: FUNCTION check_incident_transition(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.check_incident_transition() FROM PUBLIC;


--
-- Name: FUNCTION claim_local_llm(secret_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.claim_local_llm(secret_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.claim_local_llm(secret_hash text) TO anon;


--
-- Name: FUNCTION claim_push_endpoint(endpoint text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.claim_push_endpoint(endpoint text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.claim_push_endpoint(endpoint text) TO authenticated;


--
-- Name: FUNCTION clear_membership_removal(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.clear_membership_removal() FROM PUBLIC;


--
-- Name: FUNCTION comment_author_name(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.comment_author_name(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.comment_author_name(target uuid) TO service_role;


--
-- Name: FUNCTION configure_jira(cloud_id text, project_key text, issue_type text, priority_map jsonb, custom_fields jsonb, sync_status boolean, hook_token text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.configure_jira(cloud_id text, project_key text, issue_type text, priority_map jsonb, custom_fields jsonb, sync_status boolean, hook_token text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.configure_jira(cloud_id text, project_key text, issue_type text, priority_map jsonb, custom_fields jsonb, sync_status boolean, hook_token text) TO authenticated;


--
-- Name: FUNCTION configure_servicenow(instance_url text, client_id text, client_secret text, impact_map jsonb, assignment_groups jsonb, default_group text, sync_status boolean, hook_token text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.configure_servicenow(instance_url text, client_id text, client_secret text, impact_map jsonb, assignment_groups jsonb, default_group text, sync_status boolean, hook_token text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.configure_servicenow(instance_url text, client_id text, client_secret text, impact_map jsonb, assignment_groups jsonb, default_group text, sync_status boolean, hook_token text) TO authenticated;


--
-- Name: FUNCTION configure_sso(metadata_url text, require_sso boolean, default_role text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.configure_sso(metadata_url text, require_sso boolean, default_role text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.configure_sso(metadata_url text, require_sso boolean, default_role text) TO authenticated;


--
-- Name: FUNCTION count_ingested_events(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.count_ingested_events() FROM PUBLIC;


--
-- Name: FUNCTION create_agent(name text, integration_id uuid, token_hash text, config jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_agent(name text, integration_id uuid, token_hash text, config jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_agent(name text, integration_id uuid, token_hash text, config jsonb) TO authenticated;


--
-- Name: FUNCTION create_connector(integration_id uuid, provider text, name text, config jsonb, secret text, sync_interval_seconds integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_connector(integration_id uuid, provider text, name text, config jsonb, secret text, sync_interval_seconds integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_connector(integration_id uuid, provider text, name text, config jsonb, secret text, sync_interval_seconds integer) TO authenticated;


--
-- Name: FUNCTION create_import(integration_id uuid, filename text, size_bytes bigint, sha256 text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_import(integration_id uuid, filename text, size_bytes bigint, sha256 text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_import(integration_id uuid, filename text, size_bytes bigint, sha256 text) TO authenticated;


--
-- Name: FUNCTION create_ingestion_token(name text, integration_id uuid, token_hash text, prefix text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_ingestion_token(name text, integration_id uuid, token_hash text, prefix text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_ingestion_token(name text, integration_id uuid, token_hash text, prefix text) TO authenticated;


--
-- Name: FUNCTION create_knowledge_document(title text, filename text, content_type text, size_bytes bigint); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_knowledge_document(title text, filename text, content_type text, size_bytes bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_knowledge_document(title text, filename text, content_type text, size_bytes bigint) TO authenticated;


--
-- Name: FUNCTION create_notification_channel(type text, name text, config jsonb, secret text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_notification_channel(type text, name text, config jsonb, secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_notification_channel(type text, name text, config jsonb, secret text) TO authenticated;


--
-- Name: FUNCTION create_organization(name text, slug text, segment text, llm_provider text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_organization(name text, slug text, segment text, llm_provider text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_organization(name text, slug text, segment text, llm_provider text) TO authenticated;


--
-- Name: FUNCTION create_report_share(report uuid, token_hash text, download_url text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_report_share(report uuid, token_hash text, download_url text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_report_share(report uuid, token_hash text, download_url text) TO authenticated;


--
-- Name: FUNCTION create_webhook(name text, url text, events text[], secret text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.create_webhook(name text, url text, events text[], secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.create_webhook(name text, url text, events text[], secret text) TO authenticated;


--
-- Name: FUNCTION current_aal(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.current_aal() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.current_aal() TO authenticated;
GRANT ALL ON FUNCTION soren.current_aal() TO service_role;


--
-- Name: FUNCTION current_tenant_id(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.current_tenant_id() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.current_tenant_id() TO authenticated;
GRANT ALL ON FUNCTION soren.current_tenant_id() TO service_role;


--
-- Name: FUNCTION current_tenant_role(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.current_tenant_role() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.current_tenant_role() TO authenticated;
GRANT ALL ON FUNCTION soren.current_tenant_role() TO service_role;


--
-- Name: FUNCTION current_usage(tenant uuid, resource text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.current_usage(tenant uuid, resource text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.current_usage(tenant uuid, resource text) TO service_role;


--
-- Name: FUNCTION custom_access_token_hook(event jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.custom_access_token_hook(event jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.custom_access_token_hook(event jsonb) TO supabase_auth_admin;


--
-- Name: FUNCTION delete_knowledge_document(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.delete_knowledge_document(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.delete_knowledge_document(target uuid) TO authenticated;


--
-- Name: FUNCTION delete_notification_channel(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.delete_notification_channel(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.delete_notification_channel(target uuid) TO authenticated;


--
-- Name: FUNCTION delete_webhook(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.delete_webhook(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.delete_webhook(target uuid) TO authenticated;


--
-- Name: FUNCTION diagnosis_is_final(status text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.diagnosis_is_final(status text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.diagnosis_is_final(status text) TO authenticated;
GRANT ALL ON FUNCTION soren.diagnosis_is_final(status text) TO service_role;


--
-- Name: FUNCTION diagnosis_snapshot(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.diagnosis_snapshot(target uuid) FROM PUBLIC;


--
-- Name: FUNCTION disable_sso(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.disable_sso() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.disable_sso() TO authenticated;


--
-- Name: FUNCTION disconnect_jira(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.disconnect_jira() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.disconnect_jira() TO authenticated;


--
-- Name: FUNCTION disconnect_servicenow(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.disconnect_servicenow() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.disconnect_servicenow() TO authenticated;


--
-- Name: FUNCTION drop_expired_partitions(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.drop_expired_partitions() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.drop_expired_partitions() TO service_role;


--
-- Name: FUNCTION drop_itsm_secret(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.drop_itsm_secret() FROM PUBLIC;


--
-- Name: FUNCTION drop_webhook_secret(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.drop_webhook_secret() FROM PUBLIC;


--
-- Name: FUNCTION due_tenant_deletions(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.due_tenant_deletions() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.due_tenant_deletions() TO service_role;


--
-- Name: FUNCTION effective_retention(tenant uuid, data_class text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.effective_retention(tenant uuid, data_class text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.effective_retention(tenant uuid, data_class text) TO service_role;


--
-- Name: FUNCTION enable_organization(org uuid, segment text, llm_provider text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.enable_organization(org uuid, segment text, llm_provider text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.enable_organization(org uuid, segment text, llm_provider text) TO authenticated;


--
-- Name: FUNCTION enforce_batch_quota(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.enforce_batch_quota() FROM PUBLIC;


--
-- Name: FUNCTION enforce_import_quota(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.enforce_import_quota() FROM PUBLIC;


--
-- Name: FUNCTION enforce_seat_quota(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.enforce_seat_quota() FROM PUBLIC;


--
-- Name: FUNCTION ensure_audit_partition(day date); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.ensure_audit_partition(day date) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.ensure_audit_partition(day date) TO service_role;


--
-- Name: FUNCTION ensure_event_partition(day date); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.ensure_event_partition(day date) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.ensure_event_partition(day date) TO service_role;


--
-- Name: FUNCTION erase_subject_events(reference text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.erase_subject_events(reference text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.erase_subject_events(reference text) TO authenticated;


--
-- Name: FUNCTION expired_raw_logs(batch integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.expired_raw_logs(batch integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.expired_raw_logs(batch integer) TO service_role;


--
-- Name: FUNCTION fill_audit_request(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.fill_audit_request() FROM PUBLIC;


--
-- Name: FUNCTION fill_outbox_traceparent(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.fill_outbox_traceparent() FROM PUBLIC;


--
-- Name: FUNCTION find_subject_events(reference text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.find_subject_events(reference text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.find_subject_events(reference text) TO authenticated;


--
-- Name: FUNCTION finish_import(target uuid, stored_size bigint, reason text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.finish_import(target uuid, stored_size bigint, reason text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.finish_import(target uuid, stored_size bigint, reason text) TO authenticated;


--
-- Name: FUNCTION finish_itsm_oauth(state_hash text, tokens text, sites jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.finish_itsm_oauth(state_hash text, tokens text, sites jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.finish_itsm_oauth(state_hash text, tokens text, sites jsonb) TO authenticated;


--
-- Name: FUNCTION finish_knowledge_upload(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.finish_knowledge_upload(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.finish_knowledge_upload(target uuid) TO authenticated;


--
-- Name: FUNCTION finish_local_llm(secret_hash text, request_id uuid, response jsonb, error text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.finish_local_llm(secret_hash text, request_id uuid, response jsonb, error text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.finish_local_llm(secret_hash text, request_id uuid, response jsonb, error text) TO anon;


--
-- Name: FUNCTION finish_report(report uuid, path text, size bigint, digest text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.finish_report(report uuid, path text, size bigint, digest text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.finish_report(report uuid, path text, size bigint, digest text) TO service_role;


--
-- Name: FUNCTION forget_raw_logs(targets uuid[]); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.forget_raw_logs(targets uuid[]) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.forget_raw_logs(targets uuid[]) TO service_role;


--
-- Name: FUNCTION freeze_tenant(tenant uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.freeze_tenant(tenant uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.freeze_tenant(tenant uuid) TO service_role;


--
-- Name: FUNCTION get_channel_secret(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.get_channel_secret(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.get_channel_secret(target uuid) TO service_role;


--
-- Name: FUNCTION get_connector_secret(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.get_connector_secret(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.get_connector_secret(target uuid) TO service_role;


--
-- Name: FUNCTION get_itsm_tokens(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.get_itsm_tokens(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.get_itsm_tokens(target uuid) TO service_role;


--
-- Name: FUNCTION get_webhook_secret(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.get_webhook_secret(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.get_webhook_secret(target uuid) TO service_role;


--
-- Name: FUNCTION guard_audit_log(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.guard_audit_log() FROM PUBLIC;


--
-- Name: FUNCTION guard_diagnosis(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.guard_diagnosis() FROM PUBLIC;


--
-- Name: FUNCTION guard_diagnosis_child(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.guard_diagnosis_child() FROM PUBLIC;


--
-- Name: FUNCTION has_alert_rules(tenant uuid, kind text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.has_alert_rules(tenant uuid, kind text) FROM PUBLIC;


--
-- Name: FUNCTION has_member_role(VARIADIC roles text[]); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.has_member_role(VARIADIC roles text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.has_member_role(VARIADIC roles text[]) TO authenticated;


--
-- Name: FUNCTION has_role(VARIADIC roles text[]); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.has_role(VARIADIC roles text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.has_role(VARIADIC roles text[]) TO authenticated;
GRANT ALL ON FUNCTION soren.has_role(VARIADIC roles text[]) TO service_role;


--
-- Name: FUNCTION import_auth_events(since timestamp with time zone); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.import_auth_events(since timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.import_auth_events(since timestamp with time zone) TO service_role;


--
-- Name: FUNCTION import_storage_path(tenant uuid, import_id uuid, format text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.import_storage_path(tenant uuid, import_id uuid, format text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.import_storage_path(tenant uuid, import_id uuid, format text) TO authenticated;


--
-- Name: FUNCTION imported_before(tenant uuid, integration uuid, sha text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.imported_before(tenant uuid, integration uuid, sha text) FROM PUBLIC;


--
-- Name: TABLE incidents; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.incidents TO service_role;
GRANT SELECT ON TABLE soren.incidents TO authenticated;


--
-- Name: FUNCTION incident_snapshot(incident soren.incidents); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.incident_snapshot(incident soren.incidents) FROM PUBLIC;


--
-- Name: FUNCTION increment_usage(tenant uuid, resource text, amount bigint); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.increment_usage(tenant uuid, resource text, amount bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.increment_usage(tenant uuid, resource text, amount bigint) TO service_role;


--
-- Name: FUNCTION ingestion_over_quota(tenant uuid, pending bigint); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.ingestion_over_quota(tenant uuid, pending bigint) FROM PUBLIC;


--
-- Name: FUNCTION integration_deletable(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.integration_deletable(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.integration_deletable(target uuid) TO authenticated;
GRANT ALL ON FUNCTION soren.integration_deletable(target uuid) TO service_role;


--
-- Name: FUNCTION integration_in_use(tenant uuid, target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.integration_in_use(tenant uuid, target uuid) FROM PUBLIC;


--
-- Name: FUNCTION integrations_keep_history(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.integrations_keep_history() FROM PUBLIC;


--
-- Name: FUNCTION invite_member(email text, role text, token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.invite_member(email text, role text, token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.invite_member(email text, role text, token_hash text) TO authenticated;


--
-- Name: FUNCTION is_manager(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.is_manager() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.is_manager() TO authenticated;


--
-- Name: FUNCTION jira_hook(token_hash text, issue_key text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.jira_hook(token_hash text, issue_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.jira_hook(token_hash text, issue_key text) TO anon;


--
-- Name: FUNCTION join_if_room(tenant uuid, member uuid, coder_role text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.join_if_room(tenant uuid, member uuid, coder_role text) FROM PUBLIC;


--
-- Name: FUNCTION join_organizations(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.join_organizations() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.join_organizations() TO authenticated;


--
-- Name: FUNCTION list_audit_actors(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.list_audit_actors() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.list_audit_actors() TO authenticated;


--
-- Name: FUNCTION list_invitations(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.list_invitations() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.list_invitations() TO authenticated;


--
-- Name: FUNCTION list_members(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.list_members() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.list_members() TO authenticated;


--
-- Name: FUNCTION list_organizations(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.list_organizations() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.list_organizations() TO authenticated;


--
-- Name: FUNCTION lock_audit_partition(partition_name text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.lock_audit_partition(partition_name text) FROM PUBLIC;


--
-- Name: TABLE memberships; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.memberships TO service_role;
GRANT SELECT ON TABLE soren.memberships TO authenticated;


--
-- Name: FUNCTION locked_target(target uuid, actor_role text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.locked_target(target uuid, actor_role text) FROM PUBLIC;


--
-- Name: TABLE connectors; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.connectors TO service_role;


--
-- Name: COLUMN connectors.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.integration_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(integration_id) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.provider; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(provider) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.name; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(name) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.config; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(config) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.status; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(status) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.consecutive_failures; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(consecutive_failures) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.checkpoint; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(checkpoint) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.sync_interval_seconds; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(sync_interval_seconds) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.last_sync_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_sync_at) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.last_error; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_error) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.next_run_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(next_run_at) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.connectors TO authenticated;


--
-- Name: COLUMN connectors.paused_reason; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(paused_reason) ON TABLE soren.connectors TO authenticated;


--
-- Name: FUNCTION managed_connector(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.managed_connector(target uuid) FROM PUBLIC;


--
-- Name: FUNCTION mark_execution_hours(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.mark_execution_hours() FROM PUBLIC;


--
-- Name: FUNCTION mark_incident_execution_hours(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.mark_incident_execution_hours() FROM PUBLIC;


--
-- Name: FUNCTION mark_sso_domain(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.mark_sso_domain(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.mark_sso_domain(target uuid) TO service_role;


--
-- Name: FUNCTION my_retention(data_class text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.my_retention(data_class text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.my_retention(data_class text) TO authenticated;


--
-- Name: FUNCTION my_usage(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.my_usage() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.my_usage() TO authenticated;


--
-- Name: FUNCTION open_report_share(token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.open_report_share(token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.open_report_share(token_hash text) TO anon;
GRANT ALL ON FUNCTION soren.open_report_share(token_hash text) TO authenticated;


--
-- Name: FUNCTION pause_connector(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.pause_connector(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.pause_connector(target uuid) TO authenticated;


--
-- Name: FUNCTION plan_limit(tenant uuid, resource text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.plan_limit(tenant uuid, resource text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.plan_limit(tenant uuid, resource text) TO service_role;


--
-- Name: FUNCTION platform_health(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.platform_health() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.platform_health() TO service_role;


--
-- Name: FUNCTION promote_incident_to_knowledge(incident uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.promote_incident_to_knowledge(incident uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.promote_incident_to_knowledge(incident uuid) TO authenticated;


--
-- Name: FUNCTION purge_tenant(tenant uuid, storage_objects integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.purge_tenant(tenant uuid, storage_objects integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.purge_tenant(tenant uuid, storage_objects integer) TO service_role;


--
-- Name: FUNCTION purge_tenant_data(tenant uuid, raw_logs integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.purge_tenant_data(tenant uuid, raw_logs integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.purge_tenant_data(tenant uuid, raw_logs integer) TO service_role;


--
-- Name: FUNCTION put_connector_secret(target uuid, secret text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.put_connector_secret(target uuid, secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.put_connector_secret(target uuid, secret text) TO authenticated;


--
-- Name: FUNCTION put_itsm_tokens(target uuid, tokens text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.put_itsm_tokens(target uuid, tokens text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.put_itsm_tokens(target uuid, tokens text) TO service_role;


--
-- Name: FUNCTION queue_alert_from_connector(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.queue_alert_from_connector() FROM PUBLIC;


--
-- Name: FUNCTION queue_alert_from_outbox(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.queue_alert_from_outbox() FROM PUBLIC;


--
-- Name: FUNCTION queue_comment_to_jira(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.queue_comment_to_jira() FROM PUBLIC;


--
-- Name: FUNCTION queue_ticket(tenant uuid, incident uuid, requester uuid, rule uuid, provider text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.queue_ticket(tenant uuid, incident uuid, requester uuid, rule uuid, provider text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.queue_ticket(tenant uuid, incident uuid, requester uuid, rule uuid, provider text) TO service_role;


--
-- Name: FUNCTION queue_webhooks(tenant uuid, event text, subject jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.queue_webhooks(tenant uuid, event text, subject jsonb) FROM PUBLIC;


--
-- Name: FUNCTION quota_recipients(tenant uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.quota_recipients(tenant uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.quota_recipients(tenant uuid) TO service_role;


--
-- Name: FUNCTION raw_log_expiry(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.raw_log_expiry() FROM PUBLIC;


--
-- Name: FUNCTION read_change(current_value numeric, previous_value numeric); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_change(current_value numeric, previous_value numeric) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_change(current_value numeric, previous_value numeric) TO authenticated;


--
-- Name: FUNCTION read_cursor(cursor_at timestamp with time zone, cursor_id uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_cursor(cursor_at timestamp with time zone, cursor_id uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_cursor(cursor_at timestamp with time zone, cursor_id uuid) TO authenticated;


--
-- Name: FUNCTION read_diagnoses(incident uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_diagnoses(incident uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_diagnoses(incident uuid) TO authenticated;


--
-- Name: FUNCTION read_diagnosis(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_diagnosis(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_diagnosis(target uuid) TO authenticated;


--
-- Name: TABLE diagnoses; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.diagnoses TO service_role;
GRANT SELECT ON TABLE soren.diagnoses TO authenticated;


--
-- Name: FUNCTION read_diagnosis_summary(d soren.diagnoses); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_diagnosis_summary(d soren.diagnoses) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_diagnosis_summary(d soren.diagnoses) TO authenticated;


--
-- Name: TABLE integrations; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.integrations TO service_role;
GRANT SELECT,DELETE ON TABLE soren.integrations TO authenticated;


--
-- Name: COLUMN integrations.name; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(name),UPDATE(name) ON TABLE soren.integrations TO authenticated;


--
-- Name: COLUMN integrations.description; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(description),UPDATE(description) ON TABLE soren.integrations TO authenticated;


--
-- Name: COLUMN integrations.source_system; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(source_system),UPDATE(source_system) ON TABLE soren.integrations TO authenticated;


--
-- Name: COLUMN integrations.target_system; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(target_system),UPDATE(target_system) ON TABLE soren.integrations TO authenticated;


--
-- Name: COLUMN integrations.owner_team; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(owner_team),UPDATE(owner_team) ON TABLE soren.integrations TO authenticated;


--
-- Name: COLUMN integrations.environment; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(environment),UPDATE(environment) ON TABLE soren.integrations TO authenticated;


--
-- Name: COLUMN integrations.archived_at; Type: ACL; Schema: soren; Owner: -
--

GRANT UPDATE(archived_at) ON TABLE soren.integrations TO authenticated;


--
-- Name: FUNCTION read_incident(n soren.incidents, i soren.integrations); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_incident(n soren.incidents, i soren.integrations) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_incident(n soren.incidents, i soren.integrations) TO authenticated;


--
-- Name: FUNCTION read_incident_detail(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_incident_detail(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_incident_detail(target uuid) TO authenticated;


--
-- Name: FUNCTION read_tenant(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.read_tenant() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.read_tenant() TO authenticated;


--
-- Name: FUNCTION record_audit(tenant uuid, action text, target text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.record_audit(tenant uuid, action text, target text) FROM PUBLIC;


--
-- Name: FUNCTION record_audit_export(filters jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.record_audit_export(filters jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.record_audit_export(filters jsonb) TO authenticated;


--
-- Name: FUNCTION record_membership_removal(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.record_membership_removal() FROM PUBLIC;


--
-- Name: FUNCTION record_report_share_access(token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.record_report_share_access(token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.record_report_share_access(token_hash text) TO anon;
GRANT ALL ON FUNCTION soren.record_report_share_access(token_hash text) TO authenticated;


--
-- Name: FUNCTION refresh_execution_stats(batch integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.refresh_execution_stats(batch integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.refresh_execution_stats(batch integer) TO service_role;


--
-- Name: FUNCTION register_agent(token_hash text, secret_hash text, public_key text, fingerprint text, version text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.register_agent(token_hash text, secret_hash text, public_key text, fingerprint text, version text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.register_agent(token_hash text, secret_hash text, public_key text, fingerprint text, version text) TO anon;


--
-- Name: FUNCTION remove_member(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.remove_member(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.remove_member(target uuid) TO authenticated;


--
-- Name: FUNCTION remove_sso_domain(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.remove_sso_domain(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.remove_sso_domain(target uuid) TO authenticated;


--
-- Name: FUNCTION report_reviews(tenant uuid, diagnosis uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.report_reviews(tenant uuid, diagnosis uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.report_reviews(tenant uuid, diagnosis uuid) TO service_role;


--
-- Name: FUNCTION request_connector_sync(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.request_connector_sync(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.request_connector_sync(target uuid) TO authenticated;


--
-- Name: FUNCTION request_diagnosis(incident uuid, requested_mode text, include_knowledge_base boolean, processing_key text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.request_diagnosis(incident uuid, requested_mode text, include_knowledge_base boolean, processing_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.request_diagnosis(incident uuid, requested_mode text, include_knowledge_base boolean, processing_key text) TO authenticated;


--
-- Name: FUNCTION request_raw_log_download(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.request_raw_log_download(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.request_raw_log_download(target uuid) TO authenticated;


--
-- Name: FUNCTION request_report(incident uuid, format text, include_timeline boolean, include_event_excerpts boolean, processing_key text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.request_report(incident uuid, format text, include_timeline boolean, include_event_excerpts boolean, processing_key text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.request_report(incident uuid, format text, include_timeline boolean, include_event_excerpts boolean, processing_key text) TO authenticated;


--
-- Name: FUNCTION request_tenant_deletion(confirmation text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.request_tenant_deletion(confirmation text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.request_tenant_deletion(confirmation text) TO authenticated;


--
-- Name: FUNCTION request_ticket(target uuid, provider text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.request_ticket(target uuid, provider text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.request_ticket(target uuid, provider text) TO authenticated;


--
-- Name: FUNCTION require_manager(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.require_manager() FROM PUBLIC;


--
-- Name: FUNCTION require_other_owner(membership soren.memberships); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.require_other_owner(membership soren.memberships) FROM PUBLIC;


--
-- Name: FUNCTION require_sso_owner(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.require_sso_owner() FROM PUBLIC;


--
-- Name: FUNCTION resend_invitation(target uuid, token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.resend_invitation(target uuid, token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.resend_invitation(target uuid, token_hash text) TO authenticated;


--
-- Name: FUNCTION resend_webhook_delivery(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.resend_webhook_delivery(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.resend_webhook_delivery(target uuid) TO authenticated;


--
-- Name: FUNCTION reserve_llm_quota(tenant uuid, diagnosis uuid, provider text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.reserve_llm_quota(tenant uuid, diagnosis uuid, provider text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.reserve_llm_quota(tenant uuid, diagnosis uuid, provider text) TO service_role;


--
-- Name: FUNCTION resolve_agent(secret_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.resolve_agent(secret_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.resolve_agent(secret_hash text) TO anon;


--
-- Name: FUNCTION resolve_ingestion_token(token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.resolve_ingestion_token(token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.resolve_ingestion_token(token_hash text) TO anon;
GRANT ALL ON FUNCTION soren.resolve_ingestion_token(token_hash text) TO authenticated;


--
-- Name: FUNCTION resume_connector(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.resume_connector(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.resume_connector(target uuid) TO authenticated;


--
-- Name: FUNCTION retention_bounds(data_class text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.retention_bounds(data_class text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.retention_bounds(data_class text) TO authenticated;
GRANT ALL ON FUNCTION soren.retention_bounds(data_class text) TO service_role;


--
-- Name: FUNCTION revoke_agent(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.revoke_agent(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.revoke_agent(target uuid) TO authenticated;


--
-- Name: FUNCTION revoke_ingestion_token(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.revoke_ingestion_token(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.revoke_ingestion_token(target uuid) TO authenticated;


--
-- Name: FUNCTION revoke_invitation(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.revoke_invitation(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.revoke_invitation(target uuid) TO authenticated;


--
-- Name: FUNCTION revoke_report_share(share uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.revoke_report_share(share uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.revoke_report_share(share uuid) TO authenticated;


--
-- Name: FUNCTION role_from_coder(coder_role text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.role_from_coder(coder_role text) FROM PUBLIC;


--
-- Name: FUNCTION rollup_usage(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.rollup_usage() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.rollup_usage() TO service_role;


--
-- Name: FUNCTION rotate_agent(target uuid, token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.rotate_agent(target uuid, token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.rotate_agent(target uuid, token_hash text) TO authenticated;


--
-- Name: FUNCTION rotate_webhook_secret(target uuid, secret text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.rotate_webhook_secret(target uuid, secret text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.rotate_webhook_secret(target uuid, secret text) TO authenticated;


--
-- Name: FUNCTION scim_connection(token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.scim_connection(token_hash text) FROM PUBLIC;


--
-- Name: FUNCTION scim_delete_user(token_hash text, target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.scim_delete_user(token_hash text, target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.scim_delete_user(token_hash text, target uuid) TO anon;


--
-- Name: FUNCTION scim_revoke(tenant uuid, user_name text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.scim_revoke(tenant uuid, user_name text) FROM PUBLIC;


--
-- Name: FUNCTION scim_set_active(token_hash text, target uuid, active boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.scim_set_active(token_hash text, target uuid, active boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.scim_set_active(token_hash text, target uuid, active boolean) TO anon;


--
-- Name: FUNCTION scim_upsert_user(token_hash text, user_name text, external_id text, active boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.scim_upsert_user(token_hash text, user_name text, external_id text, active boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.scim_upsert_user(token_hash text, user_name text, external_id text, active boolean) TO anon;


--
-- Name: FUNCTION scim_user_count(token_hash text, filter_name text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.scim_user_count(token_hash text, filter_name text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.scim_user_count(token_hash text, filter_name text) TO anon;


--
-- Name: FUNCTION scim_users(token_hash text, filter_name text, target uuid, page_offset integer, page_size integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.scim_users(token_hash text, filter_name text, target uuid, page_offset integer, page_size integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.scim_users(token_hash text, filter_name text, target uuid, page_offset integer, page_size integer) TO anon;


--
-- Name: FUNCTION servicenow_hook(token_hash text, number text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.servicenow_hook(token_hash text, number text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.servicenow_hook(token_hash text, number text) TO anon;


--
-- Name: FUNCTION set_ai_profile(profile text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_ai_profile(profile text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_ai_profile(profile text) TO authenticated;


--
-- Name: FUNCTION set_auto_diagnosis(enabled boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_auto_diagnosis(enabled boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_auto_diagnosis(enabled boolean) TO authenticated;


--
-- Name: FUNCTION set_dedicated_ai(tenant uuid, project text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_dedicated_ai(tenant uuid, project text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_dedicated_ai(tenant uuid, project text) TO service_role;


--
-- Name: FUNCTION set_export_policy(raw_log_roles text[], report_roles text[]); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_export_policy(raw_log_roles text[], report_roles text[]) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_export_policy(raw_log_roles text[], report_roles text[]) TO authenticated;


--
-- Name: FUNCTION set_import_mapping(integration uuid, columns jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_import_mapping(integration uuid, columns jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_import_mapping(integration uuid, columns jsonb) TO authenticated;


--
-- Name: FUNCTION set_llm_enabled(enabled boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_llm_enabled(enabled boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_llm_enabled(enabled boolean) TO authenticated;


--
-- Name: FUNCTION set_local_ai(tenant uuid, transport text, agent uuid, endpoint_url text, model text, timeout_seconds integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_local_ai(tenant uuid, transport text, agent uuid, endpoint_url text, model text, timeout_seconds integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_local_ai(tenant uuid, transport text, agent uuid, endpoint_url text, model text, timeout_seconds integer) TO service_role;


--
-- Name: FUNCTION set_require_mfa(enabled boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_require_mfa(enabled boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_require_mfa(enabled boolean) TO authenticated;


--
-- Name: FUNCTION set_retention_policy(data_class text, days integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_retention_policy(data_class text, days integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_retention_policy(data_class text, days integer) TO authenticated;


--
-- Name: FUNCTION set_sanitization_rules(patterns jsonb, detect_ips boolean, allow_private_ips boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_sanitization_rules(patterns jsonb, detect_ips boolean, allow_private_ips boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_sanitization_rules(patterns jsonb, detect_ips boolean, allow_private_ips boolean) TO authenticated;


--
-- Name: FUNCTION set_scim_token(token_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_scim_token(token_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_scim_token(token_hash text) TO authenticated;


--
-- Name: FUNCTION set_sso_groups(mapping jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_sso_groups(mapping jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_sso_groups(mapping jsonb) TO authenticated;


--
-- Name: FUNCTION set_sso_provider(connection uuid, provider uuid, status text, error text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_sso_provider(connection uuid, provider uuid, status text, error text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_sso_provider(connection uuid, provider uuid, status text, error text) TO service_role;


--
-- Name: FUNCTION set_updated_at(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_updated_at() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_updated_at() TO authenticated;
GRANT ALL ON FUNCTION soren.set_updated_at() TO service_role;


--
-- Name: FUNCTION set_usage(tenant uuid, resource text, value bigint); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.set_usage(tenant uuid, resource text, value bigint) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.set_usage(tenant uuid, resource text, value bigint) TO service_role;


--
-- Name: FUNCTION sso_discover(email text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.sso_discover(email text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.sso_discover(email text) TO anon;
GRANT ALL ON FUNCTION soren.sso_discover(email text) TO authenticated;


--
-- Name: FUNCTION sso_provision(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.sso_provision() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.sso_provision() TO authenticated;


--
-- Name: FUNCTION sso_rank(role text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.sso_rank(role text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.sso_rank(role text) TO service_role;


--
-- Name: FUNCTION sso_scim_enabled(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.sso_scim_enabled() FROM PUBLIC;
GRANT ALL ON FUNCTION soren.sso_scim_enabled() TO authenticated;


--
-- Name: FUNCTION start_itsm_oauth(state_hash text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.start_itsm_oauth(state_hash text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.start_itsm_oauth(state_hash text) TO authenticated;


--
-- Name: TABLE diagnosis_feedback; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.diagnosis_feedback TO service_role;
GRANT SELECT ON TABLE soren.diagnosis_feedback TO authenticated;


--
-- Name: FUNCTION submit_diagnosis_feedback(target uuid, verdict text, correct_category text, correct_cause text, responsible_system text, comment text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.submit_diagnosis_feedback(target uuid, verdict text, correct_category text, correct_cause text, responsible_system text, comment text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.submit_diagnosis_feedback(target uuid, verdict text, correct_category text, correct_cause text, responsible_system text, comment text) TO authenticated;


--
-- Name: FUNCTION switch_organization(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.switch_organization(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.switch_organization(target uuid) TO authenticated;


--
-- Name: FUNCTION sync_ai_profile(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.sync_ai_profile() FROM PUBLIC;


--
-- Name: FUNCTION tenant_access(tenant uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.tenant_access(tenant uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.tenant_access(tenant uuid) TO authenticated;
GRANT ALL ON FUNCTION soren.tenant_access(tenant uuid) TO service_role;


--
-- Name: FUNCTION update_agent_config(target uuid, config jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.update_agent_config(target uuid, config jsonb) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.update_agent_config(target uuid, config jsonb) TO authenticated;


--
-- Name: FUNCTION update_connector(target uuid, name text, config jsonb, sync_interval_seconds integer); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.update_connector(target uuid, name text, config jsonb, sync_interval_seconds integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.update_connector(target uuid, name text, config jsonb, sync_interval_seconds integer) TO authenticated;


--
-- Name: FUNCTION update_incident(target uuid, new_status text, new_severity text, new_assignee uuid, set_assignee boolean, note text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.update_incident(target uuid, new_status text, new_severity text, new_assignee uuid, set_assignee boolean, note text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.update_incident(target uuid, new_status text, new_severity text, new_assignee uuid, set_assignee boolean, note text) TO authenticated;


--
-- Name: FUNCTION update_member_role(target uuid, role text); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.update_member_role(target uuid, role text) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.update_member_role(target uuid, role text) TO authenticated;


--
-- Name: FUNCTION update_webhook(target uuid, url text, events text[], enabled boolean); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.update_webhook(target uuid, url text, events text[], enabled boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.update_webhook(target uuid, url text, events text[], enabled boolean) TO authenticated;


--
-- Name: FUNCTION usage_period(resource text, at timestamp with time zone); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.usage_period(resource text, at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.usage_period(resource text, at timestamp with time zone) TO authenticated;
GRANT ALL ON FUNCTION soren.usage_period(resource text, at timestamp with time zone) TO service_role;


--
-- Name: FUNCTION usage_thresholds(tenant uuid, resource text, before bigint, after bigint); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.usage_thresholds(tenant uuid, resource text, before bigint, after bigint) FROM PUBLIC;


--
-- Name: FUNCTION utc_hour(moment timestamp with time zone); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.utc_hour(moment timestamp with time zone) FROM PUBLIC;


--
-- Name: FUNCTION verify_sso_domain(target uuid); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.verify_sso_domain(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren.verify_sso_domain(target uuid) TO authenticated;


--
-- Name: FUNCTION webhook_from_diagnosis(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.webhook_from_diagnosis() FROM PUBLIC;


--
-- Name: FUNCTION webhook_from_incident(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.webhook_from_incident() FROM PUBLIC;


--
-- Name: FUNCTION webhook_from_review(); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.webhook_from_review() FROM PUBLIC;


--
-- Name: FUNCTION write_audit(tenant uuid, action text, resource_type text, resource_id text, before jsonb, after jsonb); Type: ACL; Schema: soren; Owner: -
--

REVOKE ALL ON FUNCTION soren.write_audit(tenant uuid, action text, resource_type text, resource_id text, before jsonb, after jsonb) FROM PUBLIC;


--
-- Name: FUNCTION agents(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.agents() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.agents() TO authenticated;


--
-- Name: FUNCTION alerts(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.alerts() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.alerts() TO authenticated;


--
-- Name: FUNCTION connector(target uuid); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.connector(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.connector(target uuid) TO authenticated;


--
-- Name: FUNCTION connectors(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.connectors() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.connectors() TO authenticated;


--
-- Name: FUNCTION correlation_mappings(integration uuid); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.correlation_mappings(integration uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.correlation_mappings(integration uuid) TO authenticated;


--
-- Name: FUNCTION dashboard(period text, environment text, integration uuid); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.dashboard(period text, environment text, integration uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.dashboard(period text, environment text, integration uuid) TO authenticated;


--
-- Name: FUNCTION event(target uuid, at timestamp with time zone); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.event(target uuid, at timestamp with time zone) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.event(target uuid, at timestamp with time zone) TO authenticated;


--
-- Name: FUNCTION execution(target uuid); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.execution(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.execution(target uuid) TO authenticated;


--
-- Name: FUNCTION executions(status text, integration uuid, environment text, since timestamp with time zone, until timestamp with time zone, cursor_at timestamp with time zone, cursor_id uuid, lim integer); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.executions(status text, integration uuid, environment text, since timestamp with time zone, until timestamp with time zone, cursor_at timestamp with time zone, cursor_id uuid, lim integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.executions(status text, integration uuid, environment text, since timestamp with time zone, until timestamp with time zone, cursor_at timestamp with time zone, cursor_id uuid, lim integer) TO authenticated;


--
-- Name: FUNCTION imports(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.imports() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.imports() TO authenticated;


--
-- Name: FUNCTION incident(target uuid, wanted integer, itsm boolean); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.incident(target uuid, wanted integer, itsm boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.incident(target uuid, wanted integer, itsm boolean) TO authenticated;


--
-- Name: FUNCTION incident_report(target uuid); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.incident_report(target uuid) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.incident_report(target uuid) TO authenticated;


--
-- Name: FUNCTION incidents(status text[], severity text[], category text, integration uuid, environment text, assignee uuid, since timestamp with time zone, until timestamp with time zone, cursor_at timestamp with time zone, cursor_id uuid, lim integer); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.incidents(status text[], severity text[], category text, integration uuid, environment text, assignee uuid, since timestamp with time zone, until timestamp with time zone, cursor_at timestamp with time zone, cursor_id uuid, lim integer) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.incidents(status text[], severity text[], category text, integration uuid, environment text, assignee uuid, since timestamp with time zone, until timestamp with time zone, cursor_at timestamp with time zone, cursor_id uuid, lim integer) TO authenticated;


--
-- Name: FUNCTION integrations(include_archived boolean); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.integrations(include_archived boolean) FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.integrations(include_archived boolean) TO authenticated;


--
-- Name: FUNCTION knowledge(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.knowledge() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.knowledge() TO authenticated;


--
-- Name: FUNCTION me(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.me() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.me() TO authenticated;


--
-- Name: FUNCTION members(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.members() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.members() TO authenticated;


--
-- Name: FUNCTION sanitization(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.sanitization() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.sanitization() TO authenticated;


--
-- Name: FUNCTION usage(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.usage() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.usage() TO authenticated;


--
-- Name: FUNCTION webhooks(); Type: ACL; Schema: soren_read; Owner: -
--

REVOKE ALL ON FUNCTION soren_read.webhooks() FROM PUBLIC;
GRANT ALL ON FUNCTION soren_read.webhooks() TO authenticated;


--
-- Name: TABLE admins; Type: ACL; Schema: public; Owner: -
--

GRANT ALL ON TABLE public.admins TO service_role;


--
-- Name: TABLE organization_members; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.organization_members TO authenticated;
GRANT ALL ON TABLE public.organization_members TO service_role;


--
-- Name: TABLE organizations; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN ON TABLE public.organizations TO authenticated;
GRANT ALL ON TABLE public.organizations TO service_role;


--
-- Name: TABLE profiles; Type: ACL; Schema: public; Owner: -
--

GRANT SELECT,REFERENCES,TRIGGER,MAINTAIN,UPDATE ON TABLE public.profiles TO authenticated;
GRANT ALL ON TABLE public.profiles TO service_role;


--
-- Name: TABLE agents; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.agents TO service_role;


--
-- Name: COLUMN agents.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.integration_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(integration_id) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.name; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(name) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.status; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(status) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.config; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(config) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.config_version; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(config_version) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.registration_expires_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(registration_expires_at) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.cert_fingerprint; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(cert_fingerprint) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.version; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(version) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.last_seen_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_seen_at) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.registered_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(registered_at) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.revoked_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(revoked_at) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.created_by; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_by) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.agents TO authenticated;


--
-- Name: COLUMN agents.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.agents TO authenticated;


--
-- Name: TABLE ai_profile_checks; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.ai_profile_checks TO service_role;


--
-- Name: TABLE alert_preferences; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.alert_preferences TO service_role;
GRANT SELECT ON TABLE soren.alert_preferences TO authenticated;


--
-- Name: COLUMN alert_preferences.quiet_hours; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(quiet_hours),UPDATE(quiet_hours) ON TABLE soren.alert_preferences TO authenticated;


--
-- Name: TABLE alert_rules; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.alert_rules TO service_role;
GRANT SELECT,DELETE ON TABLE soren.alert_rules TO authenticated;


--
-- Name: COLUMN alert_rules.name; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(name),UPDATE(name) ON TABLE soren.alert_rules TO authenticated;


--
-- Name: COLUMN alert_rules.enabled; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(enabled),UPDATE(enabled) ON TABLE soren.alert_rules TO authenticated;


--
-- Name: COLUMN alert_rules.conditions; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(conditions),UPDATE(conditions) ON TABLE soren.alert_rules TO authenticated;


--
-- Name: COLUMN alert_rules.channels; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(channels),UPDATE(channels) ON TABLE soren.alert_rules TO authenticated;


--
-- Name: COLUMN alert_rules.quiet_hours; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(quiet_hours),UPDATE(quiet_hours) ON TABLE soren.alert_rules TO authenticated;


--
-- Name: TABLE audit_logs; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT,INSERT ON TABLE soren.audit_logs TO service_role;
GRANT SELECT ON TABLE soren.audit_logs TO authenticated;


--
-- Name: SEQUENCE audit_log_ids; Type: ACL; Schema: soren; Owner: -
--

GRANT USAGE ON SEQUENCE soren.audit_log_ids TO service_role;


--
-- Name: TABLE connector_syncs; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.connector_syncs TO service_role;
GRANT SELECT ON TABLE soren.connector_syncs TO authenticated;


--
-- Name: TABLE correlation_mappings; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.correlation_mappings TO service_role;
GRANT SELECT,DELETE ON TABLE soren.correlation_mappings TO authenticated;


--
-- Name: COLUMN correlation_mappings.integration_id; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(integration_id) ON TABLE soren.correlation_mappings TO authenticated;


--
-- Name: COLUMN correlation_mappings.name; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(name),UPDATE(name) ON TABLE soren.correlation_mappings TO authenticated;


--
-- Name: COLUMN correlation_mappings.keys; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(keys),UPDATE(keys) ON TABLE soren.correlation_mappings TO authenticated;


--
-- Name: COLUMN correlation_mappings.window_minutes; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(window_minutes),UPDATE(window_minutes) ON TABLE soren.correlation_mappings TO authenticated;


--
-- Name: COLUMN correlation_mappings.reconcile; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(reconcile),UPDATE(reconcile) ON TABLE soren.correlation_mappings TO authenticated;


--
-- Name: COLUMN correlation_mappings.lookup; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(lookup),UPDATE(lookup) ON TABLE soren.correlation_mappings TO authenticated;


--
-- Name: TABLE deletion_receipts; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.deletion_receipts TO service_role;


--
-- Name: TABLE diagnosis_evidence; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.diagnosis_evidence TO service_role;
GRANT SELECT ON TABLE soren.diagnosis_evidence TO authenticated;


--
-- Name: TABLE diagnosis_hypotheses; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.diagnosis_hypotheses TO service_role;
GRANT SELECT ON TABLE soren.diagnosis_hypotheses TO authenticated;


--
-- Name: TABLE diagnosis_recommendations; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.diagnosis_recommendations TO service_role;
GRANT SELECT ON TABLE soren.diagnosis_recommendations TO authenticated;


--
-- Name: TABLE enrichments; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.enrichments TO service_role;
GRANT SELECT ON TABLE soren.enrichments TO authenticated;


--
-- Name: TABLE events; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.events TO service_role;
GRANT SELECT ON TABLE soren.events TO authenticated;


--
-- Name: TABLE execution_merges; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.execution_merges TO service_role;
GRANT SELECT ON TABLE soren.execution_merges TO authenticated;


--
-- Name: TABLE execution_stats_dirty; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.execution_stats_dirty TO service_role;


--
-- Name: TABLE execution_stats_hourly; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.execution_stats_hourly TO service_role;
GRANT SELECT ON TABLE soren.execution_stats_hourly TO authenticated;


--
-- Name: TABLE executions; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.executions TO service_role;
GRANT SELECT ON TABLE soren.executions TO authenticated;


--
-- Name: TABLE global_knowledge_chunks; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.global_knowledge_chunks TO service_role;
GRANT SELECT ON TABLE soren.global_knowledge_chunks TO authenticated;


--
-- Name: TABLE global_knowledge_documents; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.global_knowledge_documents TO service_role;
GRANT SELECT ON TABLE soren.global_knowledge_documents TO authenticated;


--
-- Name: TABLE idempotency_keys; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.idempotency_keys TO service_role;
GRANT SELECT,INSERT,DELETE ON TABLE soren.idempotency_keys TO authenticated;


--
-- Name: COLUMN idempotency_keys.response_status; Type: ACL; Schema: soren; Owner: -
--

GRANT UPDATE(response_status) ON TABLE soren.idempotency_keys TO authenticated;


--
-- Name: COLUMN idempotency_keys.response_body; Type: ACL; Schema: soren; Owner: -
--

GRANT UPDATE(response_body) ON TABLE soren.idempotency_keys TO authenticated;


--
-- Name: TABLE import_mappings; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.import_mappings TO service_role;


--
-- Name: COLUMN import_mappings.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.import_mappings TO authenticated;


--
-- Name: COLUMN import_mappings.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.import_mappings TO authenticated;


--
-- Name: COLUMN import_mappings.integration_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(integration_id) ON TABLE soren.import_mappings TO authenticated;


--
-- Name: COLUMN import_mappings.columns; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(columns) ON TABLE soren.import_mappings TO authenticated;


--
-- Name: COLUMN import_mappings.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.import_mappings TO authenticated;


--
-- Name: TABLE import_rejections; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.import_rejections TO service_role;
GRANT SELECT ON TABLE soren.import_rejections TO authenticated;


--
-- Name: TABLE imports; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.imports TO service_role;
GRANT SELECT ON TABLE soren.imports TO authenticated;


--
-- Name: TABLE incident_comments; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.incident_comments TO service_role;
GRANT SELECT ON TABLE soren.incident_comments TO authenticated;


--
-- Name: TABLE incident_counters; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.incident_counters TO service_role;


--
-- Name: TABLE incident_executions; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.incident_executions TO service_role;
GRANT SELECT ON TABLE soren.incident_executions TO authenticated;


--
-- Name: TABLE incident_history; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.incident_history TO service_role;
GRANT SELECT ON TABLE soren.incident_history TO authenticated;


--
-- Name: TABLE incident_tickets; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.incident_tickets TO service_role;
GRANT SELECT ON TABLE soren.incident_tickets TO authenticated;


--
-- Name: TABLE ingestion_batches; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.ingestion_batches TO service_role;


--
-- Name: TABLE ingestion_tokens; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.ingestion_tokens TO service_role;


--
-- Name: COLUMN ingestion_tokens.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: COLUMN ingestion_tokens.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: COLUMN ingestion_tokens.name; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(name) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: COLUMN ingestion_tokens.integration_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(integration_id) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: COLUMN ingestion_tokens.prefix; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(prefix) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: COLUMN ingestion_tokens.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: COLUMN ingestion_tokens.last_used_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_used_at) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: COLUMN ingestion_tokens.revoked_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(revoked_at) ON TABLE soren.ingestion_tokens TO authenticated;


--
-- Name: TABLE invitations; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.invitations TO service_role;


--
-- Name: TABLE itsm_connections; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.itsm_connections TO service_role;


--
-- Name: COLUMN itsm_connections.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.provider; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(provider) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.status; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(status) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.sites; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(sites) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.cloud_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(cloud_id) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.site_url; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(site_url) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.project_key; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(project_key) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.issue_type; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(issue_type) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.priority_map; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(priority_map) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.custom_fields; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(custom_fields) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.sync_status; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(sync_status) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.jira_webhook_expires_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(jira_webhook_expires_at) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.last_error; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_error) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.instance_url; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(instance_url) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.client_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(client_id) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.impact_map; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(impact_map) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.assignment_groups; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(assignment_groups) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: COLUMN itsm_connections.default_group; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(default_group) ON TABLE soren.itsm_connections TO authenticated;


--
-- Name: TABLE itsm_oauth_states; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.itsm_oauth_states TO service_role;


--
-- Name: TABLE knowledge_chunks; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.knowledge_chunks TO service_role;
GRANT SELECT ON TABLE soren.knowledge_chunks TO authenticated;


--
-- Name: TABLE knowledge_documents; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.knowledge_documents TO service_role;


--
-- Name: COLUMN knowledge_documents.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.title; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(title) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.source; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(source) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.storage_path; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(storage_path) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.incident_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(incident_id) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.content_type; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(content_type) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.size_bytes; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(size_bytes) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.status; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(status) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.chunk_count; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(chunk_count) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.embedding_model; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(embedding_model) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.reindex_queued_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(reindex_queued_at) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.error; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(error) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.created_by; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_by) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: COLUMN knowledge_documents.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.knowledge_documents TO authenticated;


--
-- Name: TABLE local_ai_settings; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.local_ai_settings TO service_role;


--
-- Name: COLUMN local_ai_settings.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: COLUMN local_ai_settings.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: COLUMN local_ai_settings.transport; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(transport) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: COLUMN local_ai_settings.agent_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(agent_id) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: COLUMN local_ai_settings.model; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(model) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: COLUMN local_ai_settings.timeout_seconds; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(timeout_seconds) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: COLUMN local_ai_settings.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: COLUMN local_ai_settings.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.local_ai_settings TO authenticated;


--
-- Name: TABLE local_llm_requests; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.local_llm_requests TO service_role;


--
-- Name: TABLE membership_removals; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.membership_removals TO service_role;


--
-- Name: TABLE notification_channels; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.notification_channels TO service_role;


--
-- Name: COLUMN notification_channels.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: COLUMN notification_channels.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: COLUMN notification_channels.type; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(type) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: COLUMN notification_channels.name; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(name) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: COLUMN notification_channels.config; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(config) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: COLUMN notification_channels.created_by; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_by) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: COLUMN notification_channels.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: COLUMN notification_channels.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.notification_channels TO authenticated;


--
-- Name: TABLE notification_deliveries; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.notification_deliveries TO service_role;
GRANT SELECT ON TABLE soren.notification_deliveries TO authenticated;


--
-- Name: TABLE outbox_messages; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.outbox_messages TO service_role;


--
-- Name: TABLE plan_limits; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.plan_limits TO service_role;
GRANT SELECT ON TABLE soren.plan_limits TO authenticated;


--
-- Name: TABLE platform_jobs; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.platform_jobs TO service_role;


--
-- Name: TABLE push_subscriptions; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.push_subscriptions TO service_role;
GRANT DELETE ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.user_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(user_id) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.endpoint; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(endpoint),INSERT(endpoint) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.p256dh; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(p256dh) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.auth; Type: ACL; Schema: soren; Owner: -
--

GRANT INSERT(auth) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.user_agent; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(user_agent),INSERT(user_agent) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.last_success_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_success_at) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: COLUMN push_subscriptions.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.push_subscriptions TO authenticated;


--
-- Name: TABLE raw_log_objects; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.raw_log_objects TO service_role;
GRANT SELECT ON TABLE soren.raw_log_objects TO authenticated;


--
-- Name: TABLE reports; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.reports TO service_role;
GRANT SELECT ON TABLE soren.reports TO authenticated;


--
-- Name: TABLE retention_policies; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.retention_policies TO service_role;
GRANT SELECT ON TABLE soren.retention_policies TO authenticated;


--
-- Name: TABLE rule_definitions; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.rule_definitions TO service_role;
GRANT SELECT ON TABLE soren.rule_definitions TO authenticated;


--
-- Name: TABLE rule_matches; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.rule_matches TO service_role;
GRANT SELECT ON TABLE soren.rule_matches TO authenticated;


--
-- Name: TABLE sanitization_rules; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.sanitization_rules TO service_role;


--
-- Name: COLUMN sanitization_rules.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.sanitization_rules TO authenticated;


--
-- Name: COLUMN sanitization_rules.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.sanitization_rules TO authenticated;


--
-- Name: COLUMN sanitization_rules.extra_patterns; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(extra_patterns) ON TABLE soren.sanitization_rules TO authenticated;


--
-- Name: COLUMN sanitization_rules.detect_ips; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(detect_ips) ON TABLE soren.sanitization_rules TO authenticated;


--
-- Name: COLUMN sanitization_rules.allow_private_ips; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(allow_private_ips) ON TABLE soren.sanitization_rules TO authenticated;


--
-- Name: COLUMN sanitization_rules.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.sanitization_rules TO authenticated;


--
-- Name: TABLE sso_connections; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.sso_connections TO service_role;
GRANT SELECT ON TABLE soren.sso_connections TO supabase_auth_admin;


--
-- Name: COLUMN sso_connections.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.status; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(status) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.metadata_url; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(metadata_url) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.provider_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(provider_id) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.require_sso; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(require_sso) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.default_role; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(default_role) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.last_error; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_error) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: COLUMN sso_connections.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.sso_connections TO authenticated;


--
-- Name: TABLE sso_domains; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.sso_domains TO service_role;
GRANT SELECT ON TABLE soren.sso_domains TO authenticated;
GRANT SELECT ON TABLE soren.sso_domains TO supabase_auth_admin;


--
-- Name: TABLE sso_group_roles; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.sso_group_roles TO service_role;
GRANT SELECT ON TABLE soren.sso_group_roles TO authenticated;


--
-- Name: TABLE sso_scim_users; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.sso_scim_users TO service_role;


--
-- Name: COLUMN sso_scim_users.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.sso_scim_users TO authenticated;


--
-- Name: COLUMN sso_scim_users.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.sso_scim_users TO authenticated;


--
-- Name: COLUMN sso_scim_users.user_name; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(user_name) ON TABLE soren.sso_scim_users TO authenticated;


--
-- Name: COLUMN sso_scim_users.active; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(active) ON TABLE soren.sso_scim_users TO authenticated;


--
-- Name: COLUMN sso_scim_users.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.sso_scim_users TO authenticated;


--
-- Name: COLUMN sso_scim_users.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.sso_scim_users TO authenticated;


--
-- Name: TABLE tenants; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.tenants TO service_role;
GRANT SELECT ON TABLE soren.tenants TO authenticated;


--
-- Name: COLUMN tenants.segment; Type: ACL; Schema: soren; Owner: -
--

GRANT UPDATE(segment) ON TABLE soren.tenants TO authenticated;


--
-- Name: COLUMN tenants.raw_log_download_roles; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(raw_log_download_roles) ON TABLE soren.tenants TO authenticated;


--
-- Name: COLUMN tenants.report_download_roles; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(report_download_roles) ON TABLE soren.tenants TO authenticated;


--
-- Name: TABLE usage_alerts; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.usage_alerts TO service_role;
GRANT SELECT ON TABLE soren.usage_alerts TO authenticated;


--
-- Name: TABLE usage_deltas; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.usage_deltas TO service_role;


--
-- Name: TABLE usage_llm; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.usage_llm TO service_role;
GRANT SELECT ON TABLE soren.usage_llm TO authenticated;


--
-- Name: TABLE usage_records; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.usage_records TO service_role;
GRANT SELECT ON TABLE soren.usage_records TO authenticated;


--
-- Name: TABLE user_active_tenant; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.user_active_tenant TO service_role;
GRANT SELECT ON TABLE soren.user_active_tenant TO authenticated;


--
-- Name: TABLE webhook_deliveries; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.webhook_deliveries TO service_role;
GRANT SELECT ON TABLE soren.webhook_deliveries TO authenticated;


--
-- Name: TABLE webhooks; Type: ACL; Schema: soren; Owner: -
--

GRANT ALL ON TABLE soren.webhooks TO service_role;


--
-- Name: COLUMN webhooks.id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(id) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.tenant_id; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(tenant_id) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.name; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(name) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.url; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(url) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.events; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(events) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.enabled; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(enabled) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.failure_count; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(failure_count) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.last_status; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_status) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.last_delivery_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(last_delivery_at) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.disabled_reason; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(disabled_reason) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.created_by; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_by) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.created_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(created_at) ON TABLE soren.webhooks TO authenticated;


--
-- Name: COLUMN webhooks.updated_at; Type: ACL; Schema: soren; Owner: -
--

GRANT SELECT(updated_at) ON TABLE soren.webhooks TO authenticated;


--
-- Name: DEFAULT PRIVILEGES FOR SEQUENCES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON SEQUENCES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR FUNCTIONS; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON FUNCTIONS TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: public; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO anon;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO authenticated;
ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA public GRANT ALL ON TABLES TO service_role;


--
-- Name: DEFAULT PRIVILEGES FOR TABLES; Type: DEFAULT ACL; Schema: soren; Owner: -
--

ALTER DEFAULT PRIVILEGES FOR ROLE postgres IN SCHEMA soren GRANT ALL ON TABLES TO service_role;

-- Embedding search: the index covers the two dimensions the models use
-- (1024 and 768). They come after the tables because they depend on the `vector` extension.
CREATE INDEX knowledge_chunks_voyage_idx ON soren.knowledge_chunks
  USING hnsw ((embedding::extensions.vector(1024)) extensions.vector_cosine_ops)
  WHERE embedding_model = 'voyage-3';
CREATE INDEX knowledge_chunks_vertex_idx ON soren.knowledge_chunks
  USING hnsw ((embedding::extensions.vector(768)) extensions.vector_cosine_ops)
  WHERE embedding_model = 'text-embedding-005';
CREATE INDEX global_knowledge_chunks_voyage_idx ON soren.global_knowledge_chunks
  USING hnsw ((embedding::extensions.vector(1024)) extensions.vector_cosine_ops)
  WHERE embedding_model = 'voyage-3';
CREATE INDEX global_knowledge_chunks_vertex_idx ON soren.global_knowledge_chunks
  USING hnsw ((embedding::extensions.vector(768)) extensions.vector_cosine_ops)
  WHERE embedding_model = 'text-embedding-005';

--
-- Storage policies (buckets of the raw logs, of the Knowledge base, of the
-- Reports and of the avatars)
--
CREATE POLICY "avatars: owner deletes" ON storage.objects AS Permissive FOR DELETE TO authenticated USING (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND ( SELECT public.second_factor_ok() AS second_factor_ok)));
CREATE POLICY "avatars: owner uploads" ON storage.objects AS Permissive FOR INSERT TO authenticated WITH CHECK (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND ( SELECT public.second_factor_ok() AS second_factor_ok)));
CREATE POLICY "avatars: owner lists" ON storage.objects AS Permissive FOR SELECT TO authenticated USING (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND ( SELECT public.second_factor_ok() AS second_factor_ok)));
CREATE POLICY "avatars: owner replaces" ON storage.objects AS Permissive FOR UPDATE TO authenticated USING (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND ( SELECT public.second_factor_ok() AS second_factor_ok))) WITH CHECK (((bucket_id = 'avatars'::text) AND ((storage.foldername(name))[1] = (( SELECT auth.uid() AS uid))::text) AND ( SELECT public.second_factor_ok() AS second_factor_ok)));
CREATE POLICY soren_knowledge_delete ON storage.objects AS Permissive FOR DELETE TO authenticated USING (((bucket_id = 'soren-knowledge'::text) AND ((storage.foldername(name))[1] = (( SELECT soren.current_tenant_id() AS current_tenant_id))::text) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AS has_member_role)));
CREATE POLICY soren_knowledge_insert ON storage.objects AS Permissive FOR INSERT TO authenticated WITH CHECK (((bucket_id = 'soren-knowledge'::text) AND ((storage.foldername(name))[1] = (( SELECT soren.current_tenant_id() AS current_tenant_id))::text) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AS has_member_role) AND (EXISTS ( SELECT 1
   FROM soren.knowledge_documents d
  WHERE ((d.tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (d.status = 'pending'::text) AND (d.storage_path = objects.name))))));
CREATE POLICY soren_knowledge_select ON storage.objects AS Permissive FOR SELECT TO authenticated USING (((bucket_id = 'soren-knowledge'::text) AND ((storage.foldername(name))[1] = (( SELECT soren.current_tenant_id() AS current_tenant_id))::text) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AS has_member_role)));
CREATE POLICY soren_raw_logs_insert ON storage.objects AS Permissive FOR INSERT TO authenticated WITH CHECK (((bucket_id = 'soren-raw-logs'::text) AND ((storage.foldername(name))[1] = (( SELECT soren.current_tenant_id() AS current_tenant_id))::text) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AS has_member_role) AND (EXISTS ( SELECT 1
   FROM soren.imports i
  WHERE ((i.tenant_id = ( SELECT soren.current_tenant_id() AS current_tenant_id)) AND (i.status = 'pending'::text) AND (objects.name = soren.import_storage_path(i.tenant_id, i.id, i.format)))))));
CREATE POLICY soren_raw_logs_select ON storage.objects AS Permissive FOR SELECT TO authenticated USING (((bucket_id = 'soren-raw-logs'::text) AND ((storage.foldername(name))[1] = (( SELECT soren.current_tenant_id() AS current_tenant_id))::text) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text]) AS has_member_role) AND ( SELECT soren.can_export('raw_log'::text) AS can_export)));
CREATE POLICY soren_reports_select ON storage.objects AS Permissive FOR SELECT TO authenticated USING (((bucket_id = 'soren-reports'::text) AND ((storage.foldername(name))[1] = (( SELECT soren.current_tenant_id() AS current_tenant_id))::text) AND ( SELECT soren.has_member_role(VARIADIC ARRAY['owner'::text, 'admin'::text, 'analyst'::text, 'viewer'::text]) AS has_member_role) AND ( SELECT soren.can_export('report'::text) AS can_export)));

--
-- Dados de referência
--
SET row_security = off;

--
-- Data for Name: plan_limits; Type: TABLE DATA; Schema: soren; Owner: -
--

INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('pilot', 'events_ingested', 'month', 3000000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('pilot', 'diagnoses_llm', 'month', 1000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('pilot', 'storage_bytes', 'none', 50000000000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('pilot', 'connectors_active', 'none', 5);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('pilot', 'members', 'none', 20);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('professional', 'events_ingested', 'month', 30000000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('professional', 'diagnoses_llm', 'month', 10000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('professional', 'storage_bytes', 'none', 500000000000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('professional', 'connectors_active', 'none', 20);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('professional', 'members', 'none', 100);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('enterprise', 'events_ingested', 'month', 300000000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('enterprise', 'diagnoses_llm', 'month', 100000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('enterprise', 'storage_bytes', 'none', 5000000000000);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('enterprise', 'connectors_active', 'none', 200);
INSERT INTO soren.plan_limits (plan, resource, period, "limit") VALUES ('enterprise', 'members', 'none', 1000);


--
-- Data for Name: rule_definitions; Type: TABLE DATA; Schema: soren; Owner: -
--

INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-001', '2026.10.1', 'AUTH', 'high', 'O destino recusou a autenticação ou a autorização (HTTP 401/403).', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-002', '2026.10.1', 'RATE_LIMIT', 'medium', 'O destino limitou as chamadas (HTTP 429).', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-003', '2026.10.1', 'TIMEOUT', 'high', 'Tempo esgotado (HTTP 504 ou timeout): o resultado no destino é indeterminado.', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-004', '2026.10.1', 'VALIDATION', 'medium', 'O payload foi recusado na validação (HTTP 400/422).', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-005', '2026.10.1', 'BUSINESS_REJECTION', 'high', 'O SAP rejeitou por regra de negócio (BAPIRET2 tipo E/A, mensagens V1/VL).', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-006', '2026.10.1', 'DUPLICATE', 'low', 'O identificador já existe no destino (duplicidade).', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-007', '2026.10.1', 'PENDING_CONFIRMATION', 'medium', 'Enviado, sem confirmação do destino dentro do prazo.', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-008', '2026.10.1', 'DIVERGENCE', 'high', 'Origem e destino divergem em contagem ou status.', true, '2026-12-09 21:44:55.12848+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-001', '2026.11.1', 'AUTH', 'high', 'O destino recusou a autenticação ou a autorização (HTTP 401/403).', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-002', '2026.11.1', 'RATE_LIMIT', 'medium', 'O destino limitou as chamadas (HTTP 429).', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-003', '2026.11.1', 'TIMEOUT', 'high', 'Tempo esgotado (HTTP 504 ou timeout): o resultado no destino é indeterminado.', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-004', '2026.11.1', 'VALIDATION', 'medium', 'O payload foi recusado na validação (HTTP 400/422).', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-005', '2026.11.1', 'BUSINESS_REJECTION', 'high', 'O SAP rejeitou por regra de negócio (BAPIRET2 tipo E/A, mensagens V1/VL).', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-006', '2026.11.1', 'DUPLICATE', 'low', 'O identificador já existe no destino (duplicidade).', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-007', '2026.11.1', 'PENDING_CONFIRMATION', 'medium', 'Enviado, sem confirmação do destino dentro do prazo.', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-008', '2026.11.1', 'DIVERGENCE', 'high', 'Origem e destino divergem em contagem ou status.', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-009', '2026.11.1', 'SAP_LOCK', 'medium', 'O objeto estava bloqueado por outro usuário no SAP (ex.: MC 601); tende a passar numa nova tentativa.', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-010', '2026.11.1', 'IDOC_ERROR', 'high', 'IDoc com status 51: o documento de aplicação não foi lançado no SAP.', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-011', '2026.11.1', 'SAP_AUTHORIZATION', 'high', 'O usuário técnico não tem autorização no SAP para a operação.', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-012', '2026.11.1', 'MASTER_DATA', 'medium', 'Cadastro mestre faltante ou incompleto no SAP (ex.: material não mantido no centro, M3 305).', true, '2026-12-09 21:44:55.607443+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-001', '2026.11.2', 'AUTH', 'high', 'O destino recusou a autenticação ou a autorização (HTTP 401/403).', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-002', '2026.11.2', 'RATE_LIMIT', 'medium', 'O destino limitou as chamadas (HTTP 429).', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-003', '2026.11.2', 'TIMEOUT', 'high', 'Tempo esgotado (HTTP 504 ou timeout): o resultado no destino é indeterminado.', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-004', '2026.11.2', 'VALIDATION', 'medium', 'O payload foi recusado na validação (HTTP 400/422).', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-005', '2026.11.2', 'BUSINESS_REJECTION', 'high', 'O SAP rejeitou por regra de negócio (BAPIRET2 tipo E/A, mensagens V1/VL).', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-006', '2026.11.2', 'DUPLICATE', 'low', 'O identificador já existe no destino (duplicidade).', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-007', '2026.11.2', 'PENDING_CONFIRMATION', 'medium', 'Enviado, sem confirmação do destino dentro do prazo.', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-008', '2026.11.2', 'DIVERGENCE', 'high', 'Origem e destino divergem em contagem ou status, ou o registro da origem não chegou ao destino.', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-009', '2026.11.2', 'SAP_LOCK', 'medium', 'O objeto estava bloqueado por outro usuário no SAP (ex.: MC 601); tende a passar numa nova tentativa.', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-010', '2026.11.2', 'IDOC_ERROR', 'high', 'IDoc com status 51: o documento de aplicação não foi lançado no SAP.', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-011', '2026.11.2', 'SAP_AUTHORIZATION', 'high', 'O usuário técnico não tem autorização no SAP para a operação.', true, '2026-12-09 21:44:55.740694+00');
INSERT INTO soren.rule_definitions (code, version, category, severity_hint, description, active, created_at) VALUES ('INT-012', '2026.11.2', 'MASTER_DATA', 'medium', 'Cadastro mestre faltante ou incompleto no SAP (ex.: material não mantido no centro, M3 305).', true, '2026-12-09 21:44:55.740694+00');


--
-- Data for Name: buckets; Type: TABLE DATA; Schema: storage; Owner: -
--

INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types) VALUES ('avatars', 'avatars', true, 1048576, '{image/webp,image/png,image/jpeg}');
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types) VALUES ('soren-raw-logs', 'soren-raw-logs', false, 52428800, NULL);
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types) VALUES ('soren-knowledge', 'soren-knowledge', false, 20971520, '{application/pdf,text/markdown,text/plain,application/vnd.openxmlformats-officedocument.wordprocessingml.document}');
INSERT INTO storage.buckets (id, name, public, file_size_limit, allowed_mime_types) VALUES ('soren-reports', 'soren-reports', false, 10485760, '{application/pdf,text/markdown}');



--
-- Realtime
--
-- The site subscribes to soren.incidents (LiveRefresh). Realtime checks the
-- table's SELECT policy with the subscriber's JWT claims, and that is all
-- soren.current_tenant_id() reads (auth.jwt() and the membership table), so no
-- request header is involved and the tenant line holds on the socket too.
--
-- The publication belongs to the Supabase platform, not to this schema: on a
-- bare Postgres (CI) it may not exist, so it is only touched where it does, and
-- only when the table is not there yet.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime')
     and not exists (
       select 1
       from pg_publication_tables
       where pubname = 'supabase_realtime'
         and schemaname = 'soren'
         and tablename = 'incidents'
     )
  then
    alter publication supabase_realtime add table soren.incidents;
  end if;
end
$$;
