-- Fixes infinite recursion: these two functions are used inside parties'
-- own RLS policies, but also query the parties table internally. Without
-- SECURITY DEFINER, that internal query re-triggers the same policy,
-- which calls the function again, forever — "stack depth limit exceeded".
-- SECURITY DEFINER makes the internal lookup bypass RLS, same pattern
-- already used correctly on validate_invitee_access/invitee_get_match.

create or replace function has_match_access(target_match_id uuid)
returns boolean
language sql
stable
security definer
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
security definer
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
