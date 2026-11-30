-- Phase 1 only wrote SELECT/UPDATE policies — no one could actually create
-- a match. This adds the missing INSERT paths for the licensor-initiated
-- "create a match" flow (spec §3 step 1).

-- Any authenticated user can create their own client record — first-time
-- licensors have no clients row yet, so this can't be ownership-gated at
-- insert time the way later reads are.
create policy "clients_insert_own" on clients
  for insert
  to authenticated
  with check (true);

-- Any authenticated user can create a match — ownership is established by
-- the parties row created in the same flow immediately after.
create policy "matches_insert_authenticated" on matches
  for insert
  to authenticated
  with check (true);

-- A licensor can only insert a party row as THEMSELVES (user_id must match
-- their own auth.uid()) — prevents impersonating another user's licensor
-- slot. The invitee row has no user_id to check against, so it's allowed
-- freely as long as it's shaped like an invitee row (enforced already by
-- the parties_auth_matches_role check constraint from Phase 1).
create policy "parties_insert_own_match_setup" on parties
  for insert
  to authenticated
  with check (
    (role = 'licensor' and user_id = auth.uid())
    or
    (role = 'invitee')
  );

-- Read-only RPC for the invitee landing page — returns only what's safe to
-- show before any upload happens: match name/type/status and the invitee's
-- own party details. No hash tables touched at all in Phase 2.
create or replace function invitee_get_match(token uuid)
returns table (
  match_id      uuid,
  match_name    text,
  match_type    smallint,
  match_status  text,
  party_id      uuid,
  party_slot    smallint,
  invitee_name  text,
  invitee_email text
)
language sql
security definer
stable
set search_path = public
as $$
  select
    matches.id, matches.name, matches.match_type, matches.status,
    parties.id, parties.slot, parties.invitee_name, parties.email
  from parties
  join matches on matches.id = parties.match_id
  where parties.magic_link_token = token
  and parties.role = 'invitee';
$$;

grant execute on function invitee_get_match(uuid) to anon, authenticated;
