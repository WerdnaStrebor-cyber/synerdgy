-- Replace the single 'email' hash column with 'email_name' + 'email_domain',
-- matching what the recovered M2 SQL actually joins on (contact_exact =
-- both equal; contact_email_name = email_name equal, domain ignored).
-- A single whole-email hash couldn't support contact_email_name at all
-- since the local part was never separable from an opaque hash.
alter table public.contact_hashes drop column email;
alter table public.contact_hashes add column email_name char(64);
alter table public.contact_hashes add column email_domain char(64);

-- Update mark_source_processed to insert the two new columns instead of one.
create or replace function public.mark_source_processed(
  p_source_id uuid,
  p_company_records jsonb,
  p_contact_records jsonb,
  p_final boolean default true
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
      org_exact text, org_algo_1 text, org_algo_2 text, org_algo_3 text, org_algo_4 text,
      domain_standardised text, country_standardised text, postcode_exact text,
      zip_standardised text, part_zip_standardised text
    )
    returning id, client_record_id
  )
  insert into contact_hashes (
    source_id, party_id, match_id, company_hash_id, client_record_id,
    email_name, email_domain, firstname_standardised, firstname_initial,
    surname_standardised, telephone_standardised
  )
  select
    p_source_id, v_party_id, v_match_id, ins_company.id,
    r.client_record_id, r.email_name, r.email_domain, r.firstname_standardised,
    r.firstname_initial, r.surname_standardised, r.telephone_standardised
  from jsonb_to_recordset(p_contact_records) as r(
    client_record_id text, email_name text, email_domain text,
    firstname_standardised text, firstname_initial text,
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
