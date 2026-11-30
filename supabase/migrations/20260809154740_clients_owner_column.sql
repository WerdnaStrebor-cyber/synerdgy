-- Fixes the chicken-and-egg RLS problem: the old clients_owner_access
-- policy proved ownership only via an existing match/party link, which
-- doesn't exist yet on a licensor's very first client row. Direct
-- ownership column instead — also gives the app a real way to look up
-- "this licensor's existing client record" on repeat matches, closing
-- the known gap flagged in Phase 2's build-plan notes.

alter table clients
  add column created_by uuid references auth.users(id) default auth.uid();

update clients set created_by = null where created_by is null; -- no-op, table's empty

drop policy if exists "clients_owner_access" on clients;
drop policy if exists "clients_insert_own" on clients;

create policy "clients_owner_select" on clients
  for select
  using (created_by = auth.uid());

create policy "clients_owner_insert" on clients
  for insert
  to authenticated
  with check (created_by = auth.uid());
