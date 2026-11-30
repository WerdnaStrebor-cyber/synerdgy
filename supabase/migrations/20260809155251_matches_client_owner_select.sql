-- Same chicken-and-egg as the clients fix, one step further down the
-- creation chain: matches_party_access requires an existing parties row,
-- which doesn't exist yet at the moment a match is first created (parties
-- get inserted in the step right after). Add a second, legitimate access
-- path via client ownership — a licensor owns their client record before
-- any parties rows exist, so this isn't a workaround, it's a real
-- ownership relation that was just missing.

create policy "matches_client_owner_select" on matches
  for select
  using (
    exists (
      select 1 from clients
      where clients.id = matches.client_id
      and clients.created_by = auth.uid()
    )
  );
