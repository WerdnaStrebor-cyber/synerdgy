-- Storage bucket for the seven lookup reference files (word handling
-- rules, country maps, postcode patterns, free-domain blocklist) that
-- synerdgy-lookup-loader.js needs at session start. Public bucket —
-- these are generic reference data (word lists, country name mappings),
-- no PII, no per-client data, shared identically across every match.
-- Public also sidesteps needing storage RLS policies that understand our
-- RPC-based invitee identity model, which would add complexity for no
-- real security benefit here.

insert into storage.buckets (id, name, public)
values ('lookup-tables', 'lookup-tables', true)
on conflict (id) do nothing;
