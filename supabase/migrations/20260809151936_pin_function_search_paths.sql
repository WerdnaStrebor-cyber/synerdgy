-- Advisor flagged mutable search_path on these three functions (WARN,
-- SECURITY) — pinning it closes a theoretical schema-shadowing privilege
-- escalation vector. validate_invitee_access already had this set.

create or replace function has_match_access(target_match_id uuid)
returns boolean
language sql
stable
set search_path = public
as $$
  select exists (
    select 1 from parties
    where parties.match_id = target_match_id
    and (
      (parties.role = 'licensor' and parties.user_id = auth.uid())
      or
      (parties.role = 'invitee' and parties.id = nullif(current_setting('app.party_id', true), '')::uuid)
    )
  );
$$;

create or replace function is_own_party(target_party_id uuid)
returns boolean
language sql
stable
set search_path = public
as $$
  select exists (
    select 1 from parties
    where parties.id = target_party_id
    and (
      (parties.role = 'licensor' and parties.user_id = auth.uid())
      or
      (parties.role = 'invitee' and parties.id = nullif(current_setting('app.party_id', true), '')::uuid)
    )
  );
$$;

create or replace function update_updated_at()
returns trigger
language plpgsql
set search_path = public
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;
