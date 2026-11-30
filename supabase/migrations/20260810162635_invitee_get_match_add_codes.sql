-- invitee_get_match didn't return match_code/client_code — the
-- orchestrator needs both for SYN ID generation (spec §4:
-- SYN-[projectCode]-[clientCode]-...) and the invitee has no other
-- RLS-safe way to fetch them (direct .from('matches')/.from('clients')
-- selects hit the same GUC problem as everything else invitee-side).
-- CREATE OR REPLACE can't change a function's return type, so this is
-- drop-then-create, not another overload — single signature throughout.

drop function if exists public.invitee_get_match(uuid);

create function public.invitee_get_match(token uuid)
returns table(
  match_id uuid, match_name text, match_type smallint, match_status text,
  match_code text, client_code text,
  party_id uuid, party_slot smallint, invitee_name text, invitee_email text
)
language sql stable security definer
set search_path to 'public'
as $$
  select
    matches.id, matches.name, matches.match_type, matches.status,
    matches.match_code, clients.client_code,
    parties.id, parties.slot, parties.invitee_name, parties.email
  from parties
  join matches on matches.id = parties.match_id
  join clients on clients.id = matches.client_id
  where parties.magic_link_token = token
  and parties.role = 'invitee';
$$;
