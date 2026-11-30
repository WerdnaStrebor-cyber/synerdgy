# Superseded migration files — do not apply

These two files were the repo's only migrations until 30 Nov 2026. They do
**not** reproduce the live database:

- `20260809150921_exchange_schema.sql` — an annotated draft of the Phase 1
  schema. Its version number was never applied to the live database (the
  live equivalent is `20260809151815_exchange_schema.sql`).
- `20260810160000_git_catchup_10_aug_2026.sql` — a schema-equivalent
  catch-up written before the invitee-token work. It lacks
  `p_invitee_token` on the upload RPCs, `get_match_salt`, the
  `invitee_get_match` codes, and the `matches`/`parties` INSERT policies.

They were moved out of `supabase/migrations/` so that the Supabase CLI does
not try to apply them. They are kept for their design comments only.

`supabase/migrations/` now holds the 17 migrations exactly as recorded in the
live project's `supabase_migrations.schema_migrations` table, one file per
version. Each file was checked against the MD5 of the stored SQL on
30 Nov 2026. Replaying them in order reproduces the live schema.
