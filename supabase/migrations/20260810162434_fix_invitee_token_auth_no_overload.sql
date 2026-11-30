-- Correction to the previous migration: giving is_own_party/
-- current_party_id a second (token-accepting) overload was the wrong
-- move. RLS policies (parties_update_own, sources_own_party_access,
-- company_hashes_insert_own_party, contact_hashes_insert_own_party,
-- match_records_designated_viewer_only) are pinned to the exact 1-arg
-- is_own_party(uuid) by OID — can't drop it without CASCADE dropping
-- those policies too. Worse: leaving both overloads in place would make
-- every ordinary 1-arg call (which is all RLS policies ever do)
-- ambiguous, the same "not unique" failure queue_source_upload hit
-- moments ago, but this time breaking every existing RLS-gated table
-- access in the app, not just one new RPC.
--
-- Drop the 2-arg overloads created a moment ago (unused — nothing
-- outside this migration ever called them):
drop function if exists public.current_party_id(uuid, uuid);
drop function if exists public.is_own_party(uuid, uuid);

-- Fix: the three orchestrator RPCs resolve/check the calling party
-- with inline logic instead of calling a shared helper — no overload
-- surface at all. is_own_party(uuid)/current_party_id(uuid) go back to
-- being used exactly as before (still GUC-based, still only exercised
-- by the licensor path, which was never broken).

drop function if exists public.acknowledge_source(uuid);
drop function if exists public.mark_source_processed(uuid, jsonb, jsonb, boolean);
drop function if exists public.queue_source_upload(uuid, text, text);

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
  select id into v_party_id
  from parties
  where match_id = p_match_id
  and (
    (role = 'licensor' and user_id = auth.uid())
    or
    (role = 'invitee' and p_invitee_token is not null and magic_link_token = p_invitee_token)
  );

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

  if not exists (
    select 1 from parties
    where id = v_party_id
    and (
      (role = 'licensor' and user_id = auth.uid())
      or
      (role = 'invitee' and p_invitee_token is not null and magic_link_token = p_invitee_token)
    )
  ) then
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

  if not exists (
    select 1 from parties
    where id = v_party_id
    and (
      (role = 'licensor' and user_id = auth.uid())
      or
      (role = 'invitee' and p_invitee_token is not null and magic_link_token = p_invitee_token)
    )
  ) then
    raise exception 'not authorized for this source';
  end if;

  update sources set status = 'acknowledged'
  where id = p_source_id and status = 'ready';

  if not found then
    raise exception 'source not in ready state';
  end if;
end;
$$;
