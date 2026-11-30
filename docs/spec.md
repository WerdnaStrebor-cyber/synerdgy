# SyNerdgy Exchange (SX) — Spec and Build Handoff

Refreshed 30 Nov 2026 for transfer of the build to Claude Code. Replaces the
design-only `spec.md` of 6–10 Aug 2026. Product owner: Sid (Andrew Roberts),
Blue Tortoise.

**As-of state (30 Nov 2026).** Branch `claude/baseline-and-security` on top
of `main` `d4fe109`. The live database was re-verified on 30 Nov 2026: data
intact (5 Aug test matches plus one 30 Nov test match, the 1964-row test
upload, 8 lookup files). Part B now describes the live schema as dumped that
day; corrections from the 30 Nov review are marked **(30 Nov)**.

**Legend.**
✅ built and verified in a real browser against the live database ·
🔶 built and tested in isolation (Node, SQL), not yet in the real flow ·
❌ not built · ⚠️ known defect.

**Document map.** Part A — product design (what SX is and the rules it must
obey). Part B — as-built (what exists, how it is wired). Part C — defects,
drift and risks. Part D — remaining work and decisions needed. Part E —
working conventions.

---

# Part A — Product design

## A1. What SX is

A two-party, privacy-preserving data-matching service built on the existing
SyNerdgy matching engine. A **licensor** and an **invitee** each upload
organisation/contact files. Every record is normalised and hashed **in the
browser** (salted SHA-256) before anything reaches the server. The server
matches hashes and returns SYN-ID-level results; the real record identities
are rejoined **locally** by the party that is allowed to see matches, using a
mapping file only they hold.

Fixed design rule, inherited from ClearCrypt: **whoever uploads second sees
the matches.** Licensor identity and match visibility are independent.

Alpha reference volume: one alpha client works with **11 files per party**.

## A2. Roles and match types

- **Licensor** — standing account, email + password (Supabase Auth). Accounts
  are created manually in the Supabase dashboard; there is no self-serve signup.
- **Invitee** — no account. Magic link `/invite/:token`, sent to the email the
  licensor supplies.
- **Type 1** — licensor is party 1 (uploads first); invitee is party 2 and sees
  matches.
- **Type 2** — licensor is party 2; invitee uploads first; licensor sees
  matches.
- The **designated viewer** is always the **slot 2** party.

## A3. End-to-end flow

1. Licensor logs in, creates a match: name, type, invitee name and email.
2. Magic link goes to the invitee (manual copy/paste today; email is Phase 7).
3. Party 1 loads files one at a time. Per file: parse in browser → fields
   auto-detected, user confirms mapping → processing (SYN IDs, normalisation,
   hashing) → consolidated mapping CSV and lookup workbook download → user
   acknowledges they have saved **both** files.
4. After each acknowledged file the user chooses "load another file" or an
   explicit **Done**. Only Done advances the match; file counts never do. Done
   is blocked until every queued file is processed **and** acknowledged.
5. Party 1 Done → party 2 is notified it is their turn.
6. Party 2 loads files the same way, then Done → matching is queued and runs
   in the background (see Phase 4c: it cannot run inside the Done request).
7. Matching produces org and contact match records (§A7).
8. Aggregate Venn (counts only) becomes visible to **both** parties (§A8).
9. The designated viewer re-selects their saved mapping file; the app
   validates its `session_id`, joins matched SYN IDs locally and produces a
   flagged extract (§A9).
10. Any enrichment transfer happens **outside SX**. SX only ever handles
    hashes and SYN IDs.

## A4. Concurrent file processing (decided 10 Aug 2026)

Mapping a file is human-paced; hashing is compute-paced. They overlap by
design: a user can map file 2 while file 1 hashes. Rules:

- `fileSeq` is assigned at **queue entry** (when the mapping is confirmed),
  not at processing completion, using `pg_advisory_xact_lock` per party.
- The consolidated mapping file is written in **`fileSeq` order**, not
  completion order.
- The `ready`-state prompt (re-download/acknowledge) never interrupts mapping
  of a later file; it surfaces at the "load another / Done" choice point.
- Per-file status has four values: `queued | processing | ready |
  acknowledged` (plus a client-only `error`).
- Fixed pool of **3** Web Workers, tunable constant. The dispatcher always
  pulls the oldest queued file (lowest `fileSeq`); no preemption.

## A5. SYN ID

```
SYN-[matchCode 5 hex]-[clientCode 5 hex]-[fileSeq 4 hex]-[recordSeq 8 hex]
e.g. SYN-A3F7C-2A9F1-0001-00000001   (29 chars)
```

`matchCode` is the "projectCode" segment. `recordSeq` is the 1-indexed row
position in the file. The same SYN ID is used for a row's company hash row and
its contact hash row. The format is enforced by a check constraint on
`company_hashes` and `contact_hashes`.

**(30 Nov) SYN IDs are unique per party, not per match.** Both parties share
the match's `matchCode` and the licensor's `clientCode`, and `fileSeq` is
numbered per party, so party 1's file 0001 row 1 and party 2's file 0001 row 1
get the same SYN ID. Storage is safe (`mark_source_processed` links contacts
to companies only within the rows inserted in the same call). **Rule: every
query that resolves a SYN ID — matching, results, Venn — must also filter by
`party_id`.** `match_records` is unambiguous because `record_id_a` is always
the slot 1 party and `record_id_b` the slot 2 party.

## A6. Consolidated mapping file and lookup workbook

One mapping CSV per party per match, re-downloaded after **every** file load.
Each file appends a block:

```
# fileSeq: 0001
# filename: salesforce_export.csv
# uploaded: 2026-08-06T14:32:07Z
# field_mapping: name=Full Name, email=Email, unique_id=SF ID, country=Country
synerdgy_id, unique_id, source_filename, fileSeq
SYN-A3F7C-2A9F1-0001-00000001, XYZ3456DA, salesforce_export.csv, 0001
```

Local only; never sent to the server. A second file, the **lookup workbook**
(`.xlsx`), is produced at the same download point because the CSV's `#` lines
break XLOOKUP ranges: Sheet `Data` (`synerdgy_id | unique_id |
source_filename | fileSeq`, no gaps) and Sheet `Audit` (the header-block
content as a table). Both files matter equally; the CSV is the audit record,
the workbook is the lookup convenience. Both parties get both.

When a row has no usable unique ID (no column mapped, or blank cell),
`unique_id` falls back to the row's 1-indexed position in its file.

## A7. Match-level flagging

`match_records` carries `match_scope` (`organisation | contact`),
`site_match` (organisation rows only: `none | partial | full` — full =
postcode exact, partial = part-postcode, none = org matched but location did
not), `match_key` and `match_level`. **`match_level` has two vocabularies
depending on `match_scope`** — always filter on scope first:

- Organisation: `strict | standard | broad | loose`.
- Contact: `contact_exact | contact_email_name | contact_name | contact_fuzzy
  | contact_telephone`, evaluated strongest first, no double counting.

Org intent to key mapping (recovered SQL is ground truth):

| Intent | Keys | Logic |
|---|---|---|
| strict | `org_exact` | — |
| standard | `org_algo_1` + `domain_standardised` | AND |
| broad | `org_algo_2` OR `org_algo_3` | OR |
| loose | `org_algo_3` OR `org_algo_4` | OR |
| baseline (always computed) | `org_algo_3` + `country_standardised` | AND |

Contact levels:

| Level | Join |
|---|---|
| `contact_exact` | `email_name` + `email_domain` |
| `contact_email_name` | `email_name` |
| `contact_name` | `firstname_canonical` + `surname_standardised` |
| `contact_fuzzy` | consonant skeletons, or `firstname_initial` + `surname_standardised` — **parked** (§D) |
| `contact_telephone` | `telephone_standardised` (weakest, last) |

Contact matching is **strictly anchored**: a contact pair is only eligible if
its two parent orgs already have an org match record. Org matches keep 1:N
fan-out.

## A8. Aggregate Venn

Two small Venns per match (organisation, contact), counts only, visible to
**both** parties regardless of type. Each circle shows the party's full total;
the overlap is a subset already inside both totals. No SYN IDs, no PII.

## A9. Results fetch and session validation

The `match_id` is embedded as `session_id` in the mapping file header. At
results time the party re-selects their saved file (browsers keep no file
handle across sessions — hard constraint), the app compares `session_id` to
the current match, and either proceeds with the local join or errors clearly.
Hand-edited files are not defended against beyond parsing; worst case is zero
matches shown, never exposure of another party's data.

> ⚠️ The mapping-file header does not currently contain `session_id`. See §C.2.

## A10. Privacy model

- Only hashes, SYN IDs and a clear-text `country_display` reach the server.
  Country in clear text is a **deliberate decision (D4, 30 Nov 2026)**: it
  identifies no individual and lets users see the match strategy by country.
  Describe the privacy claim as "no personal data leaves the browser; country
  is shown in clear".
- SYN ID ↔ Unique ID linkage never leaves the party's machine.
- Only the designated viewer can produce a flagged extract, because only they
  hold the right local mapping file for the match.
- Hashing is **salted SHA-256 with a salt the server also holds** (it is
  fetched by both browsers from the server). This is pseudonymisation, not
  anonymisation: an operator with database access can test guesses against
  low-entropy values such as organisation names. Marketing and contract
  language should say "no raw data leaves the browser", not "unrecoverable".

## A11. Parked items

- Site as a genuine entity (own hash table, hierarchy under organisation).
- `contact_fuzzy` consonant-skeleton matching (needs `firstname_consonants`,
  `surname_consonants` columns and an algorithm).
- SYN ID ↔ Unique ID ↔ filename lookup tool.
- M3 (dedupe/self-match) — never recovered, not needed for a two-party pipe.
- Server-side field-mapping storage — decided against.
- Multi-candidate nickname hashing — deferred (see §B6).

---

# Part B — As built

## B1. Stack and infrastructure

| Item | Detail |
|---|---|
| Front end | React 19, Vite 8, react-router-dom 7, plain unstyled UI by design |
| Libraries | `@supabase/supabase-js`, `papaparse`, `xlsx` **0.20.3 from `https://cdn.sheetjs.com/xlsx-0.20.3/xlsx-0.20.3.tgz`** (the npm `xlsx` is frozen at 0.18.5 with a high-severity prototype-pollution/ReDoS advisory; never switch back) |
| Lint | `oxlint` (`npm run lint`); **no test runner, no CI** |
| Backend | Supabase project `xwrtqxqwxanueigjggsd`, eu-west-2, Postgres 17: Auth, RLS, Storage, RPCs |
| Hosting | Vercel `synerdgy.vercel.app` (Hobby); domain `synerdgy.net` (SiteGround DNS). Deploy status of `main` unverified |
| Repo | `https://github.com/WerdnaStrebor-cyber/synerdgy`, branch `main`; local `D:\Blue Tortoise\Technical\SyNerdgy\Git` (Windows/PowerShell) |
| Env | `VITE_SUPABASE_URL`, `VITE_SUPABASE_ANON_KEY` (`.env.example`) |

## B2. Repo map

```
docs/spec.md, docs/build-plan.md        design + chronological log
supabase/migrations/                    every migration applied to the live DB, one file per version (30 Nov)
supabase/superseded/                    the two pre-30 Nov files; do not apply (README explains)
src/App.jsx                             routes: "/" licensor area, "/invite/:token" invitee
src/features/auth/
  LoginForm.jsx                         licensor email+password
  useSession.js                         Supabase session hook
  CreateMatchForm.jsx                   calls create_match RPC; shows magic link; "Start uploading"
  InviteLanding.jsx                     validates token via invitee_get_match; "Start uploading"
src/features/upload/UploadFlow.jsx      per-file UI for BOTH parties (inviteeToken prop = invitee path)
src/features/{matching,results}/        README placeholders only
src/lib/supabaseClient.js
src/lib/engine/
  synerdgy-orchestrator.js    (555)     party-level session: parse, detect, queue, worker pool, RPC relay
  synerdgy-file-worker.js     (267)     Web Worker: normalise + hash, batches of 500
  synerdgy-hash-pipeline.js   (487)     pure salt-parameterised hashing, loadSalt, self-tests
  synerdgy-lookup-loader.js   (640)     loads 8 lookup files from Storage bucket `lookup-tables`
  synerdgy-vhc-normalizer.js  (479)     org-name normalisation tiers (org_algo_1..4)
  synerdgy-country-standardiser.js, synerdgy-postcode-normaliser.js
  synerdgy-firstname-canonicaliser.js   nickname → canonical
  synerdgy-output-writer.js   (290)     mapping CSV + lookup workbook, fileSeq-ordered flush
```

Untracked stray files on Sid's machine, never to be committed:
`JS_engine_files.zip`, `src/Smoketest App.jsx`.

## B3. Data model (public schema)

Verified against the live database on 30 Nov 2026. `supabase/migrations/`
reproduces it exactly; it was never changed outside migrations.

- `clients` — `id`, `name`, `client_code char(5)` unique, `created_by`
  (default `auth.uid()`), `created_at`.
- `matches` — `id`, `client_id`, `name`, `match_code char(5)` unique,
  `match_type` 1|2, `designated_viewer_party_id` (set to the slot 2 party by
  `create_match`, 30 Nov), `status` (`created |
  invited | party1_active | party1_done | party2_active | party2_done |
  matching | complete`), `salt uuid`, timestamps.
- `parties` — `id`, `match_id`, `role` licensor|invitee, `slot` 1|2,
  `user_id` (licensor) xor `magic_link_token uuid unique` (invitee), `email`,
  `invitee_name`, `done_at`. Unique `(match_id, slot)`.
- `sources` — one row per uploaded file: `id`, `party_id`, `match_id`,
  `file_seq char(4)`, `display_name`, `source_type`, `status`
  (`queued|processing|ready|acknowledged`), `company_count`, `contact_count`,
  `loaded_at`. Unique `(party_id, file_seq)`.
- `company_hashes` — `source_id`, `party_id`, `match_id` (all FK, indexed on
  `(match_id, party_id)`), `client_record_id` (SYN ID), `country_display` (**clear
  text**), `org_exact`, `org_algo_1..4`, `domain_standardised`,
  `country_standardised`, `postcode_exact`, `zip_standardised`,
  `part_zip_standardised`; all hashes `char(64)`, partial indexes where not null.
- `contact_hashes` — `source_id`, `party_id`, `match_id`, `company_hash_id`,
  `client_record_id`, `email_name`,
  `email_domain`, `firstname_standardised`, `firstname_canonical`,
  `firstname_initial`, `surname_standardised`, `telephone_standardised`.
- `match_records` — `match_id`, `record_id_a` (slot 1 party), `record_id_b`
  (slot 2 party), `match_scope`, `site_match`, `match_key`, `match_level`,
  `computed_at`. **Empty; nothing writes to it yet.**
- Storage bucket `lookup-tables` (public): `dbo_WORD_HANDLING.txt`,
  `dbo_CHARACTER_HANDLING.txt`, `dbo_B_CHECK_REPLACE.txt`, `PS_Ctry_Stand.csv`,
  `countries_lookup.txt`, `zip_patterns.txt`, `free_domains.csv`,
  `nicknames.csv` (270 rows, `canonical,nickname`). A missing file fails the
  whole load.

RLS posture **(30 Nov)**: the browser roles (`anon`, `authenticated`) can
**only read**, and only their own rows — `clients` (owner), `matches`/`parties`
(licensor of the match), `sources` (owning party), `match_records`
(designated viewer). They hold no grants at all on `company_hashes`/
`contact_hashes`. **Every write goes through a SECURITY DEFINER RPC** (§B4).
Invitees have no session, so their row-level reads return nothing (§B5) —
they use token RPCs only.

## B4. Database functions

| Function | Notes |
|---|---|
| `create_match(p_name text, p_match_type smallint, p_invitee_name text, p_invitee_email text)` → `(match_id, match_code, client_code, magic_link_token)` | **(30 Nov)** signed-in licensors only (no `anon` grant). One transaction: reuses or creates the licensor's client row (advisory-locked per user), creates the match and both parties, generates codes server-side with retry on collision, sets the designated viewer |
| `queue_source_upload(p_match_id uuid, p_filename text, p_source_type text default null, p_invitee_token uuid default null)` → `(source_id, file_seq)` | authorises the caller, advisory-locks per party, assigns next `file_seq`, inserts `queued` source |
| `mark_source_processed(p_source_id uuid, p_company_records jsonb, p_contact_records jsonb, p_final boolean default true, p_invitee_token uuid default null)` | bulk insert via `jsonb_to_recordset`, links contacts to companies by `client_record_id`, accumulates counts, flips to `ready` only when `p_final` |
| `acknowledge_source(p_source_id uuid, p_invitee_token uuid default null)` | `ready → acknowledged`, errors if not `ready` |
| `get_match_salt(p_token uuid)` → text | invitee salt fetch |
| `invitee_get_match(token uuid)` → `(match_id, match_name, match_type, match_status, match_code, client_code, party_id, party_slot, invitee_name, invitee_email)` | token validation + codes needed for SYN IDs |
| `has_match_access`, `is_own_party`, `current_party_id` | RLS helpers, single-arg, **GUC-based** (`app.party_id`); pinned by OID from five policies — never add overloads |
| `validate_invitee_access(token)`, `update_updated_at()` | utility / trigger |

All SECURITY DEFINER with `search_path` pinned to `public`. Signatures
verified against the live database on 30 Nov 2026. Functions run with the
`public` search path only: use built-ins such as `gen_random_uuid()`, not
`extensions`-schema functions such as `gen_random_bytes()`, or qualify them.

## B5. Auth model — the rule that matters

- **Licensor**: Supabase Auth session; `auth.uid()` identifies them.
- **Invitee**: no session. Identified only by the token in the URL.
- **`current_setting('app.party_id')` is always null on a real request.** The
  session-variable approach cannot work across stateless PostgREST calls
  (found 10 Aug; the earlier "passing" test used `set_config` in the same SQL
  call, which a browser cannot do).
- **Therefore every invitee data access must be a SECURITY DEFINER RPC that
  takes the token explicitly and checks it inline.** The invitee branch of the
  RLS helper functions is dead code. Any new table/feature the invitee touches
  — status polling, Venn counts, **results (the invitee is the designated
  viewer in Type 1)** — needs its own token RPC. Direct selects will return
  nothing for an invitee.

## B6. Client engine

**Orchestrator** (`new Orchestrator({ supabase, matchId, tables, projectCode,
clientCode, defaultCountry='GB', workerPoolSize=3, inviteeToken=null,
onQueueChange, onFileProgress, onFileReady, onError })`):
`init()` loads the salt and spawns workers · `parseAndDetect(file)` returns
`{ mapping, columns, rowCount, uniqueIdWarning, uploadKey }` ·
`confirmMapping(uploadKey, mapping)` calls `queue_source_upload`, enqueues,
dispatches · `acknowledgeFile(sourceId)` · `canFinish()` (all jobs
acknowledged) · `destroy()`. `onFileReady(job)` carries `fileSeq, filename,
mapping, uniqueIds, uploadedAt, rowCount`. `rawRecords` is dropped after
dispatch; `uniqueIds` is kept for the output writer.

**Mapping keys**: `ORG_NAME` (required), `UNIQUE_ID`, `ADDRESS`,
`POSTAL_CODE`, `COUNTRY`, `WEBSITE`, `SIC`, `SIC_DESCRIPTION`, `EMAIL`,
`FIRSTNAME`, `SURNAME`, `TELEPHONE`. Detection uses exact then partial matches
with a claimed-columns guard so one column cannot map to two fields.

**Worker protocol**: in `{init, process}`; out `{progress, batch, done,
error}`; batch size 500; each batch is relayed to `mark_source_processed`
by the main thread, `p_final` true on the last.

**Hashing**: `SHA-256(salt + value.trim().toLowerCase())`, 64-char lowercase
hex via WebCrypto; blank values become `null`, not a hash. `salt` is the
match's `salt` UUID. Normalisation must be identical on both sides — do not
change any normaliser without treating it as a breaking change to
already-hashed data.

**Contact derivation**: email split into `email_name`/`email_domain` before
hashing (M2 needs both levels). `firstname_canonical` from
`FirstnameCanonicaliser`: a literal canonical name wins over being a nickname
(`sandra` stays `sandra`); the six ambiguous nicknames (`chris, nicky, nat,
katie, kathy, kate`) resolve to the alphabetically-first candidate — accepted
precision trade-off.

**Output writer** (`new OutputWriter({projectCode, clientCode})`):
`addFile(job)` → `{flushedFileSeqs}` (holds a file until all lower `fileSeq`
have flushed) · `generateMappingCsv()` · `generateLookupWorkbook()` ·
`downloadMappingCsv()` · `downloadLookupWorkbook()`. SYN IDs are recomputed
locally from `fileSeq` + row position — the formula is **duplicated** from
the worker's `_synId`; keep both in sync. Workbook has working autofilter; a
frozen header row and a true Excel Table object are **not possible** with
SheetJS community (confirmed in raw XML and library source).

**UploadFlow props**: `matchId, projectCode, clientCode, inviteeToken?,
onDone?`. "Done" currently only sets local UI state.

## B7. Verification status

| Area | Status |
|---|---|
| Match creation, invite link, invitee landing | ✅ 11 Aug (Type 1) |
| `create_match` RPC and closed direct writes | 🔶 30 Nov: RPC tested as the real roles (Type 2), negative paths, public API probed as `anon`, invite landing in headless Chromium. **Licensor form not yet clicked through in a browser** (needs Sid's login) |
| CSV parse, 12-field detection, mapping confirm (1964 rows) | ✅ |
| Worker hashing, RPC relay, `ready` state, 1964/1964 rows in both hash tables via invitee `anon` path | ✅ |
| Mapping CSV + workbook content, `fileSeq` ordering, row-number fallback | ✅ (ordering also unit-tested) |
| Dual acknowledge gate | ✅ |
| `LookupLoader` incl. `nicknames.csv` in a real browser | ✅ (load fails if the file is missing) |
| Nickname resolution against the real file's contents | 🔶 mock data only |
| Licensor path through `UploadFlow` (`auth.uid()` branch) | ❌ not exercised |
| Type 2 end to end | ❌ |
| `.xlsx` upload (SheetJS read path) | ❌ only CSV tried |
| Multiple files / concurrent pool (target: 11) | 🔶 ordering unit-tested; never run in a browser |
| Large files (15k+ rows) | ❌ largest real test 1964 rows |
| Matching, Venn, results, notifications | ❌ |

---

# Part C — Defects, drift and risks (priority order)

## C.1 Blockers before building further

1. ✅ **Resolved 30 Nov.** The 17 live migrations are in
   `supabase/migrations/`, each checked against the MD5 of the SQL stored in
   `supabase_migrations.schema_migrations`; a catalogue check found nothing
   outside them. Original text of the problem kept below for the record.

   **Repo migrations did not reproduce the live database.** Only two
   migration files are committed. `20260810160000_git_catchup_10_aug_2026.sql`
   was written before the invitee-token work and is **missing**:
   `p_invitee_token` on the three RPCs (its `queue_source_upload` is the old
   3-arg form), `get_match_salt`, `invitee_get_match`, `validate_invitee_access`,
   and the INSERT policies on `matches`/`parties` that match creation depends on.
   It is also a schema-equivalent snapshot, not the original SQL. A fresh
   database built from the repo would not work. **Task 1: dump the live schema
   (`supabase db dump` or `pg_dump --schema-only`) and commit it as the new
   baseline migration; mark the two existing files as superseded.**
2. ⚠️ **Database availability.** On 30 Nov the project was hibernated and calls
   timed out for several minutes after the first wake request. Queries through
   the Supabase MCP tools did **not** wake it; opening the project in the
   Supabase dashboard did. Check the
   Supabase plan; a paused free-tier project means every invitee link fails.
   Paid tier is required before any real pilot.
3. ⚠️ **Recovered match SQL targets the old v2 schema** (see §D Phase 5). The
   build plan called this "adapt largely as-is"; it is a real port.

## C.2 Defects and gaps in what exists

4. **State machine not implemented.** `matches.status` is set to `invited` at
   creation and never changes; `parties.done_at` is never set; "Done" has no
   RPC. Nothing enforces upload order — the licensor can upload before the
   invitee in Type 2, and party 2 can upload before party 1 is done.
5. **Magic link is a reusable, non-expiring UUID.** The spec says single-use.
   (Reuse is arguably needed while an invitee uploads across several visits —
   see decision D6.)
6. **`session_id` is not written into the mapping file header**, so §A9
   validation cannot work yet. Add it in `OutputWriter` and update the §A6 example.
7. ~~`country_display` stored in clear text~~ — **resolved: intentional (D4).**
   Keep the column; do not hash it.
8. ✅ **Resolved 30 Nov.** `sources` is now select-only for the owning party.
   The same migration closed three wider holes found in the 30 Nov review:
   any licensor who knew a match id could insert themselves as a party to
   another licensor's match; any licensor could create a match under any
   client; a party could rewrite its own `parties` row. Match creation is
   now the `create_match` RPC, so half-built matches (two exist from August)
   can no longer happen.
9. **Spec §5a "Excel Table object" is unmet** and a frozen header is impossible
   with the current library. Decision D5.
10. **No automated tests, no CI.** The only tests are `runTests()` self-tests
    in `synerdgy-hash-pipeline.js`. Smoke tests were manual.
11. **Docs and READMEs are stale:** `README.md` says "Phase 0", all four
    `src/features/*/README.md` and `src/workers/README.md` say "Nothing here
    yet", the old spec header said "not yet built". `build-plan.md` is a
    chronological log with later corrections stacked under earlier statements
    (e.g. the frozen-header claim in Phase 4) — treat this file as the current
    truth where they differ.
12. **Deployment unverified.** **(30 Nov)** Vercel *does* deploy `main`
    (production build of `d4fe109`, 11 Aug) and builds a preview per PR, but
    the project had **no environment variables**, so every deployed build
    started with "supabaseUrl is required" and a blank page — the deployed
    app had never worked. `VITE_SUPABASE_URL` and `VITE_SUPABASE_ANON_KEY`
    were added on 30 Nov as type *Config* (not secret: the browser needs
    both; the `VITE_` prefix must stay or Vite drops them) for Production,
    Preview and Development. They are baked in at build time, so a change
    needs a fresh build. `vercel.json` (added 30 Nov) rewrites every path to
    `index.html`; before that a direct hit on `/invite/:token` returned a
    Vercel 404 (confirmed on the preview). A client-side
    route such as `/invite/:token` can 404 on a direct hit on a Vercel SPA
    without a rewrite — test the deployed link before sending one to anyone.
13. **Supabase advisors not run since August**, and "Leaked Password
    Protection" was noted as to-enable before real licensors are onboarded.
    Production/development environment separation was explicitly deferred and
    is still absent — there is one database.
14. **Git identity is auto-configured** (`Andrew Roberts <andrew@blue-tortoise.com>`
    from hostname). Set `user.name`/`user.email` explicitly.

15. **(30 Nov) Misleading comment in `mark_source_processed`.** Its header
    (in migration `20260810115325`) says a SYN ID is "unique per record
    within a match". It is unique per party only (§A5). The code is correct;
    do not rely on the comment when writing matching.

---

# Part D — Remaining work

Order matters. Each phase ends with a verification step in a real browser
against the live database, not just a build.

## Phase 4b — Close out upload (small)

- Add `session_id` (= `match_id`) to the mapping CSV header (§C.2-6).
- Exercise the **licensor** path through `UploadFlow`, **Type 2**, an
  **`.xlsx` upload**, and a **multi-file session of at least 3 files**
  including one that finishes hashing before an earlier one.
- Test a large file (15k+ rows) for UI responsiveness and total time.
- Test failure paths: file with no org column, duplicate Unique IDs, a worker
  error mid-file (the job goes to `error` — define what the user can do next).

## Phase 4c — Match lifecycle and gating (new; precondition for matching)

- `done_party(p_match_id, p_invitee_token)` SECURITY DEFINER RPC: checks all of
  the caller's sources are `acknowledged`, sets `parties.done_at`, advances
  `matches.status` (`party1_done` / `party2_done`). When the **second** party
  is done, set status `matching` and **queue** matching — do not run it in the
  same request. (`designated_viewer_party_id` is already set at creation.)
- **(30 Nov) Matching runs in the background.** PostgREST stops browser-
  initiated statements after about 3 s for `anon` (an invitee pressing Done in
  Type 1) and 8 s for `authenticated`. Eleven files a side at 15k+ rows will
  exceed that. Run matching from `pg_cron` or an Edge Function, moving status
  `matching → complete`; parties poll `get_match_status`. The same limits
  apply to each `mark_source_processed` batch — measure in the Phase 4b
  large-file test.
- **(30 Nov) D6 needs schema.** Add `parties.token_expires_at` and
  `parties.token_revoked_at`, a licensor-side revoke RPC, and make every token
  RPC check both (`invitee_get_match`, `get_match_salt`, the three upload
  RPCs, and every new one).
- Enforce upload order server-side (`queue_source_upload` refuses unless it is
  that party's turn).
- A token-based `get_match_status(...)` RPC so the waiting party can see whose
  turn it is. "Done" in `UploadFlow` calls it.

## Phase 5 — Matching (port, not adaptation)

Source: `synerdgy-match-org.sql` (M1) and `synerdgy-match-contact.sql` (M2),
held in the claude.ai Project "Synerdgy Exchange". They are written for the v2
schema: `source_pairs`, `pair_results`, `project_id`, `pair_id`,
`source_a_id`/`source_b_id`, `is_advanced_mode`, per-pair `use_*` flags. None
of that exists in the Exchange schema. Porting notes:

1. **Parties, not sources.** A party has many files. A side of the match is
   "all `company_hashes` where `party_id` = slot 1 / slot 2 party", keyed by
   `match_id`. `record_id_a` is always the slot 1 record. **SYN IDs repeat
   across the two parties (§A5)** — every join and lookup filters by
   `party_id`, never by SYN ID alone.
2. **Intents.** No per-pair config exists. Decision D1 below.
3. **`contact_name` bug.** The recovered SQL's KEY 3 joins on
   `firstname_standardised` while its label and `match_key` say
   `firstname_canonical`. Join on `firstname_canonical` — otherwise the whole
   nickname feature is dead.
4. **Unique-index collision.** M1 adds a unique index `(pair_id, record_id_a,
   record_id_b)` and M2 inserts without `ON CONFLICT`. In Exchange a row's
   company and contact hashes share one SYN ID, so the same `(a,b)` pair can
   legitimately match at org and contact level. **(30 Nov, per D1)** Each pair
   is stored once per scope at its strongest tier, so the unique key is
   `(match_id, record_id_a, record_id_b, match_scope)` — not `match_level`.
   Insert strongest tier first with `ON CONFLICT DO NOTHING`.
5. **`match_key` precision.** In OR mode (broad/loose) M1 stores the whole
   combined key string for every row, not the key that actually matched.
   Spec §A7 says it records the key(s) that produced the match — fix on port.
6. **New columns.** Write `match_scope` on every row; compute `site_match` for
   org rows (compare `postcode_exact` → `full`, `part_zip_standardised` →
   `partial`, else `none`).
7. **Security.** M1 is SECURITY DEFINER, M2 is not. Both become callable only
   from the match-completion path, must verify both parties are done, and must
   pin `search_path`. Re-runs delete only that match's rows.
8. **`contact_fuzzy`.** M2's block 4b (`firstname_initial` +
   `surname_standardised`) needs no new columns. Decision D3.
9. **Baseline.** `org_algo_3 + country_standardised` is always computed.
   Where its count is stored is undefined now that `pair_results` is gone —
   decide with D1 (a small `match_results` summary table is the natural home).

Verify with a purpose-built pair of small files with known expected matches at
each intent and contact level, including a nickname pair (`Bob`/`Robert`), an
ambiguous nickname, a same-local-part-different-domain pair, and a contact
whose org did **not** match (must not appear).

## Phase 6 — Results

- **Venn** — `get_match_venn(match_id, token?)` SECURITY DEFINER returning
  counts only, for both parties. Totals per party; overlap definition is
  decision D2.
- **Detailed results** for the designated viewer — token RPC returning their
  own match rows (their side's SYN IDs, level, key, `site_match`), then the
  local join against the re-selected mapping file with `session_id`
  validation (§A9). For Type 1 the viewer is the **invitee**, so this must work
  through the token path (§B5).
- **Optional write-back:** append the counterpart's `synerdgy_id` as a new last
  column into party 2's original source files; needs per-file re-selection and
  `fileSeq` block matching in the mapping file.

## Phase 7 — Notifications

Edge Functions (none exist): invite email with magic link, "your turn",
"results ready", and resend for all three. Until then the licensor copies the
link manually.

## Phase 8 — Hardening

File-tampering behaviour as a deliberate test; abandoned sessions (expiry /
restart rules); magic-link expiry and revocation; confirm the dual-ack and
Done gates stop premature or accidental submission in practice; environment
separation (dev vs live); Supabase advisors clean; leaked-password protection;
Vercel Pro and Supabase paid tier; rewrite rule for SPA routes.

**(30 Nov) Custom domain — agreed direction, not yet done.** Serve the app on
a subdomain (`app.synerdgy.net` or `exchange.synerdgy.net`, to choose), with
the SiteGround site staying on `synerdgy.net` and linking to it. Steps: add
the domain in Vercel → Settings → Domains; add the CNAME Vercel gives in
SiteGround's DNS Zone Editor (`vercel.json` already rewrites all paths to
`index.html`, so direct `/invite/:token` hits work). Magic links
follow automatically (built from `window.location.origin`). Add the domain
to Supabase Auth's allowed URLs when Phase 7 email lands. Hobby is
non-commercial: a paid pilot needs Vercel Pro (D7).

## Decisions (Sid, 30 Nov 2026)

| # | Decision | Outcome |
|---|---|---|
| D1 | Org intents and storage in `match_records` | **Agreed.** Run all four; store each record pair **once at its strongest tier**; baseline and totals in a small per-match summary table |
| D2 | Venn overlap definition | **Agreed.** Distinct records per party, so each circle's overlap is a subset of that party's own total |
| D3 | `contact_fuzzy` | **Agreed (parked).** Not built in v1; revisit if real results show missed contact matches. Block 4b of the recovered M2 SQL is left out |
| D4 | `country_display` | **Keep in clear text.** Deliberate; no personal data, useful for users to see strategy |
| D5 | Workbook Table object | **Agreed.** Autofilter only for v1; no SheetJS Pro |
| D6 | Magic link policy | **Agreed.** Reusable until the match completes, with expiry and licensor-side revoke |
| D7 | Supabase/Vercel plan upgrades | **Open.** To be decided when needed; Claude Code should flag it before any real pilot or if the project pauses again. **Flagged 30 Nov: the project had paused again.** Leaked-password protection (C.2-13) also needs Supabase Pro |

---

# Part E — Working conventions

**About the product owner.** Sid has a VBA and Oracle/database background and
no JavaScript experience. Explain JS and React concepts in database terms
(e.g. a Web Worker as a separate session with no shared state; `await` as
waiting on a blocking call). Direct, blunt communication — no hedging or
cushioning; state disagreement and caveats plainly.

**MVP stance.** No visual polish until the functional wiring is complete; UI
stays plain and unstyled.

**Docs.** Design decisions go into `docs/spec.md` and `docs/build-plan.md`
when made, not batched at the end. `docs/spec.md` (this file) is the design
source of truth; `build-plan.md` should be restructured into a status board and
the narrative moved to a changelog.

**Database work.**
- Every schema or function change is a migration applied with the Supabase
  `apply_migration` tool (or CLI) and **committed to the repo in the same
  change** — the August drift (§C.1) happened because this was skipped.
  `execute_sql` is for queries and ad-hoc tests only.
- Write and test each RPC directly against the live database **before** writing
  client code against it.
- Run `get_advisors` (type `security`) after every migration.
- **Test invitee paths as the `anon` role with an explicit token, in a
  separate call.** Never simulate an invitee with `set_config('app.party_id',…)`;
  that is how the August auth bug passed testing.
- Test the negative path (no token, wrong token, wrong match) immediately
  after the positive one.
- `CREATE OR REPLACE` with a changed signature creates a **new overload**; the
  old one stays and makes calls ambiguous. Drop the old signature explicitly.
  Functions pinned by RLS policies cannot be dropped without cascade — add a
  differently named function instead. A changed return type needs drop-then-create.
- In `jsonb_to_recordset` column lists use `text`, never bare `char`
  (`char` is `char(1)` and silently truncates).

**Verification habits that paid off.** Check real output, not a round trip
(unzip the `.xlsx` and read the XML; read the library source). Run the real
Vite build and a real browser flow before calling UI work done; `node --check`
and a green build are not evidence the Worker or RPC wiring works.

**Git.** Small logical commits. Never commit `JS_engine_files.zip` or
`src/Smoketest App.jsx` — delete them or add to `.gitignore`. Windows
checkout: LF→CRLF warnings are harmless. The claude.ai-era file-handoff rules
(zips per target folder, bare doc files) apply only when Claude is not writing
directly to the repo and are otherwise superseded.

**First tasks for the Claude Code session, in order.**
1. ✅ Wake and verify the Supabase project; list migrations; run security advisors (30 Nov).
2. ✅ Commit the live migrations as the baseline; reconcile (§C.1-1) (30 Nov).
   Also done 30 Nov: `create_match` RPC and closed direct writes (§C.2-8).
3. Add a test runner (Vitest) with unit tests for hashing, canonicaliser,
   output-writer ordering and field detection; wire `npm test` and `npm run lint` into CI.
4. Remove strays; refresh `README.md` and the feature READMEs to reflect Part B.
5. Phase 4b close-out, then Phase 4c, then start Phase 5 (D1–D6 are decided).
