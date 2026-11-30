-- Real gap found building the upload UI (10 Aug 2026): current_party_id
-- and is_own_party's invitee branch depended on current_setting
-- ('app.party_id', true), a session GUC nothing client-side ever sets
-- and, for magic-link (non-Auth-session) invitees, has no reliable
-- mechanism to set at all across separate stateless PostgREST calls.
-- Verified live: the GUC is null on every real request. Every invitee
-- RPC call would have failed 'not authorized' in production despite
-- passing the earlier sandbox test (which used set_config bundled into
-- the SAME execute_sql call — not something a browser request can do).
--
-- Fix: both functions now accept an optional p_invitee_token, validated
-- directly against parties.magic_link_token — same pattern
-- invitee_get_match already used correctly. Default null keeps every
-- existing licensor call (auth.uid() path) working unchanged.

create or replace function public.current_party_id(target_match_id uuid, p_invitee_token uuid default null)
returns uuid
language sql stable security definer
set search_path to 'public'
as $$
  select parties.id
  from parties
  where parties.match_id = target_match_id
  and (
    (parties.role = 'licensor' and parties.user_id = auth.uid())
    or
    (parties.role = 'invitee' and p_invitee_token is not null and parties.magic_link_token = p_invitee_token)
  );
$$;

create or replace function public.is_own_party(target_party_id uuid, p_invitee_token uuid default null)
returns boolean
language sql stable security definer
set search_path to 'public'
as $$
  select exists (
    select 1 from parties
    where parties.id = target_party_id
    and (
      (parties.role = 'licensor' and parties.user_id = auth.uid())
      or
      (parties.role = 'invitee' and p_invitee_token is not null and parties.magic_link_token = p_invitee_token)
    )
  );
$$;

-- New: dedicated salt fetch for invitees. orchestrator.js's loadSalt()
-- previously did a direct `.from('matches').select('salt')`, gated by
-- the matches_party_access RLS policy — which calls has_match_access(id)
-- with no way to pass a token (RLS policies can't accept caller-supplied
-- params). Licensors keep using the direct select (RLS already works
-- for them via auth.uid()); invitees use this instead.
create or replace function public.get_match_salt(p_token uuid)
returns text
language sql stable security definer
set search_path to 'public'
as $$
  select matches.salt
  from matches
  join parties on parties.match_id = matches.id
  where parties.magic_link_token = p_token
  and parties.role = 'invitee';
$$;

-- Orchestrator RPCs: add p_invitee_token (default null), pass through
-- to current_party_id/is_own_party instead of relying on the GUC.

create or replace function public.queue_source_upload(
  p_match_id uuid,
  p_filename text,
  p_source_type text default null,
  p_invitee_token uuid default null
)
returns table(source_id uuid, file_seq text)
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_party_id uuid;
  v_next_seq int;
  v_file_seq text;
  v_new_id uuid;
begin
  v_party_id := current_party_id(p_match_id, p_invitee_token);
  if v_party_id is null then
    raise exception 'not authorized for this match';
  end if;

  perform pg_advisory_xact_lock(hashtext(v_party_id::text));

  select count(*) + 1 into v_next_seq
  from sources
  where party_id = v_party_id;

  v_file_seq := upper(lpad(to_hex(v_next_seq), 4, '0'));

  insert into sources (party_id, match_id, file_seq, display_name, source_type, status)
  values (v_party_id, p_match_id, v_file_seq, p_filename, p_source_type, 'queued')
  returning id into v_new_id;

  return query select v_new_id, v_file_seq;
end;
$$;

create or replace function public.mark_source_processed(
  p_source_id uuid,
  p_company_records jsonb,
  p_contact_records jsonb,
  p_final boolean default true,
  p_invitee_token uuid default null
)
returns void
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_party_id uuid;
  v_match_id uuid;
begin
  select party_id, match_id into v_party_id, v_match_id
  from sources where id = p_source_id;

  if v_party_id is null then
    raise exception 'source not found';
  end if;
  if not is_own_party(v_party_id, p_invitee_token) then
    raise exception 'not authorized for this source';
  end if;

  with ins_company as (
    insert into company_hashes (
      source_id, party_id, match_id, client_record_id, country_display,
      org_exact, org_algo_1, org_algo_2, org_algo_3, org_algo_4,
      domain_standardised, country_standardised, postcode_exact,
      zip_standardised, part_zip_standardised
    )
    select
      p_source_id, v_party_id, v_match_id,
      r.client_record_id, r.country_display,
      r.org_exact, r.org_algo_1, r.org_algo_2, r.org_algo_3, r.org_algo_4,
      r.domain_standardised, r.country_standardised, r.postcode_exact,
      r.zip_standardised, r.part_zip_standardised
    from jsonb_to_recordset(p_company_records) as r(
      client_record_id text, country_display text,
      org_exact text, org_algo_1 text, org_algo_2 text, org_algo_3 text, org_algo_4 text,
      domain_standardised text, country_standardised text, postcode_exact text,
      zip_standardised text, part_zip_standardised text
    )
    returning id, client_record_id
  )
  insert into contact_hashes (
    source_id, party_id, match_id, company_hash_id, client_record_id,
    email_name, email_domain, firstname_standardised, firstname_canonical,
    firstname_initial, surname_standardised, telephone_standardised
  )
  select
    p_source_id, v_party_id, v_match_id, ins_company.id,
    r.client_record_id, r.email_name, r.email_domain, r.firstname_standardised,
    r.firstname_canonical, r.firstname_initial, r.surname_standardised,
    r.telephone_standardised
  from jsonb_to_recordset(p_contact_records) as r(
    client_record_id text, email_name text, email_domain text,
    firstname_standardised text, firstname_canonical text, firstname_initial text,
    surname_standardised text, telephone_standardised text
  )
  join ins_company on ins_company.client_record_id = r.client_record_id;

  update sources
  set company_count = coalesce(company_count, 0) + jsonb_array_length(p_company_records),
      contact_count = coalesce(contact_count, 0) + jsonb_array_length(p_contact_records),
      status = case when p_final then 'ready' else status end,
      loaded_at = case when p_final then now() else loaded_at end
  where id = p_source_id;
end;
$$;

create or replace function public.acknowledge_source(p_source_id uuid, p_invitee_token uuid default null)
returns void
language plpgsql security definer
set search_path to 'public'
as $$
declare
  v_party_id uuid;
begin
  select party_id into v_party_id from sources where id = p_source_id;

  if v_party_id is null then
    raise exception 'source not found';
  end if;
  if not is_own_party(v_party_id, p_invitee_token) then
    raise exception 'not authorized for this source';
  end if;

  update sources set status = 'acknowledged'
  where id = p_source_id and status = 'ready';

  if not found then
    raise exception 'source not in ready state';
  end if;
end;
$$;
