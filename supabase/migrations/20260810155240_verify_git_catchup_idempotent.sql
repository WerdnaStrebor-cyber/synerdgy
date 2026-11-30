-- verification run only — content is the catch-up file, applied against
-- the already-live schema to confirm it's truly idempotent before
-- treating it as safe to commit to git.

alter table clients add column if not exists created_by uuid default auth.uid();

drop policy if exists "clients_owner_access" on clients;
drop policy if exists "clients_owner_select" on clients;
drop policy if exists "clients_owner_insert" on clients;

create policy "clients_owner_select" on clients
  for select using (created_by = auth.uid());

create policy "clients_owner_insert" on clients
  for insert with check (created_by = auth.uid());

drop policy if exists "matches_client_owner_select" on matches;

create policy "matches_client_owner_select" on matches
  for select using (
    exists (
      select 1 from clients
      where clients.id = matches.client_id
      and clients.created_by = auth.uid()
    )
  );

alter table sources drop constraint if exists sources_status_check;
alter table sources add constraint sources_status_check
  check (status in ('queued', 'processing', 'ready', 'acknowledged'));

alter table contact_hashes drop column if exists email;
alter table contact_hashes add column if not exists email_name char(64);
alter table contact_hashes add column if not exists email_domain char(64);
alter table contact_hashes add column if not exists firstname_canonical char(64);

insert into storage.buckets (id, name, public)
values ('lookup-tables', 'lookup-tables', true)
on conflict (id) do nothing;

drop policy if exists "lookup_tables_public_read" on storage.objects;
create policy "lookup_tables_public_read" on storage.objects
  for select using (bucket_id = 'lookup-tables');
