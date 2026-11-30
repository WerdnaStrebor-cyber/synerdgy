-- Add 'ready' to sources.status: spec §3a distinguishes "processing
-- finished, waiting on ack" from "acknowledged" — these collapsed into
-- one value in the Phase 1 schema, splitting them out now.
alter table public.sources drop constraint sources_status_check;
alter table public.sources add constraint sources_status_check
  check (status = any (array['queued', 'processing', 'ready', 'acknowledged']));

-- ---------------------------------------------------------------------
-- current_party_id: resolves the calling party's id within a given
-- match, using the same licensor/invitee auth pattern as
-- has_match_access/is_own_party. Returns null if the caller has no
-- party in this match (RPCs below turn that into an explicit exception
-- rather than silently proceeding).
-- ---------------------------------------------------------------------
create or replace function public.current_party_id(target_match_id uuid)
returns uuid
language sql
stable security definer
set search_path = public
as $$
  select parties.id
  from parties
  where parties.match_id = target_match_id
  and (
    (parties.role = 'licensor' and parties.user_id = auth.uid())
    or
    (parties.role = 'invitee' and parties.id = nullif(current_setting('app.party_id', true), '')::uuid)
  );
$$;

-- ---------------------------------------------------------------------
-- queue_source_upload: called the instant mapping is confirmed (3c),
-- before hashing starts. Assigns fileSeq atomically per party (advisory
-- lock scoped to the party id serialises concurrent calls), inserts the
-- sources row as 'queued'. No field_mapping param — per spec §9, field
-- mapping is never stored server-side, it stays in the local mapping
-- CSV only.
-- ---------------------------------------------------------------------
create or replace function public.queue_source_upload(
  p_match_id uuid,
  p_filename text,
  p_source_type text default null
)
returns table(source_id uuid, file_seq text)
language plpgsql
security definer
set search_path = public
as $$
declare
  v_party_id uuid;
  v_next_seq int;
  v_file_seq text;
  v_new_id uuid;
begin
  v_party_id := current_party_id(p_match_id);
  if v_party_id is null then
    raise exception 'not authorized for this match';
  end if;

  -- Serialise fileSeq assignment per party — two files confirmed in
  -- quick succession must not race for the same number.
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

-- ---------------------------------------------------------------------
-- mark_source_processed: called after the worker finishes hashing.
-- Bulk-inserts company_hashes and contact_hashes rows tied to the
-- source, flips status to 'ready'. p_company_records and
-- p_contact_records are jsonb arrays; contact rows are correlated to
-- their parent company row via client_record_id (unique per record —
-- fileSeq+recordSeq — within a match) rather than requiring the client
-- to know company_hashes.id in advance.
-- ---------------------------------------------------------------------
create or replace function public.mark_source_processed(
  p_source_id uuid,
  p_company_records jsonb,
  p_contact_records jsonb
)
returns void
language plpgsql
security definer
set search_path = public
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
  if not is_own_party(v_party_id) then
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
      org_exact char, org_algo_1 char, org_algo_2 char, org_algo_3 char, org_algo_4 char,
      domain_standardised char, country_standardised char, postcode_exact char,
      zip_standardised char, part_zip_standardised char
    )
    returning id, client_record_id
  )
  insert into contact_hashes (
    source_id, party_id, match_id, company_hash_id, client_record_id,
    email, firstname_standardised, firstname_initial, surname_standardised,
    telephone_standardised
  )
  select
    p_source_id, v_party_id, v_match_id, ins_company.id,
    r.client_record_id, r.email, r.firstname_standardised, r.firstname_initial,
    r.surname_standardised, r.telephone_standardised
  from jsonb_to_recordset(p_contact_records) as r(
    client_record_id text, email char, firstname_standardised char,
    firstname_initial char, surname_standardised char, telephone_standardised char
  )
  join ins_company on ins_company.client_record_id = r.client_record_id;

  update sources set status = 'ready', loaded_at = now()
  where id = p_source_id;
end;
$$;

-- ---------------------------------------------------------------------
-- acknowledge_source: called when the user confirms both output files
-- (mapping CSV + lookup workbook) are saved (3f). Trivial status flip,
-- separate RPC because it's a UI-triggered event, not a processing one.
-- ---------------------------------------------------------------------
create or replace function public.acknowledge_source(p_source_id uuid)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_party_id uuid;
begin
  select party_id into v_party_id from sources where id = p_source_id;

  if v_party_id is null then
    raise exception 'source not found';
  end if;
  if not is_own_party(v_party_id) then
    raise exception 'not authorized for this source';
  end if;

  update sources set status = 'acknowledged'
  where id = p_source_id and status = 'ready';

  if not found then
    raise exception 'source not in ready state';
  end if;
end;
$$;
