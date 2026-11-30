-- Match creation becomes one SECURITY DEFINER RPC, and direct writes from
-- the browser are closed off (30 Nov 2026).
--
-- Before: CreateMatchForm.jsx inserted clients, matches and both parties
-- rows as four separate requests. A failure part-way left half-built
-- matches (two exist in the live data), and the INSERT policies that made
-- it possible were too wide:
--   - parties_insert_own_match_setup never checked that the caller owns
--     the match, so any licensor who knew a match id could add themselves
--     as a party to someone else's match and gain access to it;
--   - matches_insert_authenticated let any licensor create a match under
--     any client;
--   - parties_update_own let a party rewrite its own row (match_id, slot,
--     role, done_at, magic_link_token);
--   - sources_own_party_access allowed direct insert/update/delete of
--     source rows, bypassing the queue/ack RPCs (spec C.2-8).
--
-- After: create_match() does all four inserts in one transaction, generates
-- the codes server-side, and sets designated_viewer_party_id to the slot 2
-- party at creation (spec A2: the viewer is always slot 2). Browser roles
-- keep SELECT only; every write goes through a SECURITY DEFINER RPC.

-- ---------------------------------------------------------------------------
-- create_match
-- ---------------------------------------------------------------------------
create function public.create_match(
  p_name text,
  p_match_type smallint,
  p_invitee_name text,
  p_invitee_email text
)
returns table(match_id uuid, match_code text, client_code text, magic_link_token uuid)
language plpgsql
security definer
set search_path to 'public'
as $$
#variable_conflict use_column
declare
  v_uid uuid := auth.uid();
  v_email text;
  v_client_id uuid;
  v_client_code text;
  v_match_id uuid;
  v_match_code text;
  v_licensor_party uuid;
  v_invitee_party uuid;
  v_token uuid;
  v_attempt int := 0;
begin
  if v_uid is null then
    raise exception 'must be signed in as a licensor';
  end if;
  if coalesce(btrim(p_name), '') = '' then
    raise exception 'match name is required';
  end if;
  if p_match_type is null or p_match_type not in (1, 2) then
    raise exception 'match type must be 1 or 2';
  end if;
  if coalesce(btrim(p_invitee_email), '') = '' then
    raise exception 'invitee email is required';
  end if;

  select email into v_email from auth.users where id = v_uid;

  -- One client row per licensor. Lock per licensor so two simultaneous
  -- first matches cannot create two client rows.
  perform pg_advisory_xact_lock(hashtext('create_match:' || v_uid::text));

  select id, clients.client_code into v_client_id, v_client_code
  from clients where created_by = v_uid
  order by created_at
  limit 1;

  if v_client_id is null then
    loop
      v_attempt := v_attempt + 1;
      v_client_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 5));
      begin
        insert into clients (name, client_code, created_by)
        values (coalesce(v_email, v_uid::text), v_client_code, v_uid)
        returning id into v_client_id;
        exit;
      exception when unique_violation then
        if v_attempt >= 10 then raise; end if;
      end;
    end loop;
  end if;

  v_attempt := 0;
  loop
    v_attempt := v_attempt + 1;
    v_match_code := upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, 5));
    begin
      insert into matches (client_id, name, match_code, match_type, status)
      values (v_client_id, btrim(p_name), v_match_code, p_match_type, 'invited')
      returning id into v_match_id;
      exit;
    exception when unique_violation then
      if v_attempt >= 10 then raise; end if;
    end;
  end loop;

  -- Type 1: licensor is slot 1. Type 2: licensor is slot 2 (spec A2).
  insert into parties (match_id, role, slot, user_id, magic_link_token, email)
  values (v_match_id, 'licensor', case when p_match_type = 1 then 1 else 2 end,
          v_uid, null, coalesce(v_email, ''))
  returning id into v_licensor_party;

  insert into parties (match_id, role, slot, email, invitee_name)
  values (v_match_id, 'invitee', case when p_match_type = 1 then 2 else 1 end,
          btrim(p_invitee_email), nullif(btrim(p_invitee_name), ''))
  returning id, parties.magic_link_token into v_invitee_party, v_token;

  update matches
  set designated_viewer_party_id =
        case when p_match_type = 1 then v_invitee_party else v_licensor_party end
  where id = v_match_id;

  return query select v_match_id, v_match_code, v_client_code, v_token;
end;
$$;

revoke execute on function public.create_match(text, smallint, text, text) from public, anon;
grant execute on function public.create_match(text, smallint, text, text) to authenticated;

-- Backfill the viewer on existing matches: always the slot 2 party.
update matches m
set designated_viewer_party_id = p.id
from parties p
where p.match_id = m.id and p.slot = 2
and m.designated_viewer_party_id is null;

-- ---------------------------------------------------------------------------
-- Close direct writes from the browser
-- ---------------------------------------------------------------------------
drop policy if exists "clients_owner_insert" on clients;
drop policy if exists "matches_insert_authenticated" on matches;
drop policy if exists "parties_insert_own_match_setup" on parties;
drop policy if exists "parties_update_own" on parties;
drop policy if exists "company_hashes_insert_own_party" on company_hashes;
drop policy if exists "contact_hashes_insert_own_party" on contact_hashes;

drop policy if exists "sources_own_party_access" on sources;
create policy "sources_own_party_select" on sources
  for select
  using (is_own_party(party_id));

revoke insert, update, delete on table
  public.clients, public.matches, public.parties, public.sources, public.match_records
  from anon, authenticated;
revoke insert on table public.company_hashes, public.contact_hashes from anon, authenticated;

-- invitee_get_match lost its explicit grant when it was dropped and
-- recreated on 10 Aug; it only worked through the PUBLIC default.
grant execute on function public.invitee_get_match(uuid) to anon, authenticated;
