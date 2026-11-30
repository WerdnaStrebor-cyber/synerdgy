# SyNerdgy Exchange (SX) — Technical Build Plan

Companion to `synerdgy-exchange-spec.md`. This is the "how we get from
here to a working system" plan — top level, phased, dependency-ordered.

**Starting point, explicitly:** nothing is live. No Supabase project, no
hosting, no domain, no repo. What exists is: the reusable engine scripts
(`README-engine-pack.md`), a draft v2 schema (`.sql` file, never applied
to a live database), and the design spec from this conversation. Every
phase below assumes zero existing infrastructure.

---

## Phase 0 — Infrastructure foundations

Nothing else can start until this exists.

- Create the Supabase project (this becomes the live database + auth +
  storage backend — none of that exists yet, only the schema file).
- Set up a code repository and decide hosting for the front end (where
  the licensor/invitee-facing app will actually live).
- Domain + basic hosting/deploy pipeline (even a bare-bones one) — needed
  before magic links can be tested, since a magic link has to point
  somewhere real.
- Environment separation (dev vs. live) — worth having from day one given
  this handles hashed contact/company data; retrofitting environments
  later is painful.

**Output of this phase:** an empty but real Supabase project and a
deployable (if blank) front end.

## Phase 1 — Schema build-out

- Apply `synerdgy-schema-v2.sql` as a starting migration.
- Add the tables/columns identified as missing during design:
  - `sessions`/`parties` table for the session-per-match model (README
    item 1) — this is the foundation the rest of the app hangs off, so
    it needs to exist before any upload logic is wired up.
  - `match_scope` (`organisation | contact`) and `site_match`
    (`none | partial | full`) columns on `match_records`.
  - Any column needed to carry the embedded `session_id` check described
    in the spec (§8) — likely just referencing the existing session/party
    row rather than a new column.
- Set up RLS policies for the new tables, consistent with the existing
  ones in the v2 schema.

**Output:** a live database matching the design spec, not just the
original engine pack.

## Phase 2 — Auth: two login paths

- Standard login (licensor) — username + hashed password check. This is
  ordinary auth work, lowest risk in the whole plan.
- Magic link (invitee) — passwordless, single-use, tied to a specific
  match/session rather than a persistent account. Needs to be scoped so
  a magic link only grants access to *that* match, nothing else.
- Match-type selection (Type 1 / Type 2, per spec §2) needs to exist
  before either login path is meaningful, since it determines who gets
  which.

**Output:** a licensor can log in; an invited party can access their
match via a magic link; the system knows which type of match this is.

## Phase 3 — Adapt the reusable engine scripts

The README already flags this: the engine pack is a "strong starting
point, not a drop-in." Concretely:

- Wire `lookup-loader`, `vhc-normalizer`, `country-standardiser`,
  `postcode-normaliser`, `hash-pipeline` into the new front end largely
  as-is — these are product-agnostic per the README and shouldn't need
  redesigning.
- Rebuild `orchestrator.js`'s coordination logic around the session/party
  model rather than the old one-token-one-source model, fixing the known
  SYN ID sequence bug in the process (§4 of the spec — bake `fileSeq`
  into the ID rather than resetting the counter per upload).
- Build the "load another file" vs. explicit "Done" action distinction
  (per this session's earlier discussion) — this doesn't exist in the
  current orchestrator at all.

**Progress (9 Aug 2026):** all six engine files (`lookup-loader`,
`vhc-normalizer`, `country-standardiser`, `postcode-normaliser`,
`hash-pipeline`, `orchestrator.js`) converted from the old `<script>`-tag
loading model to real ES modules, verified loading cleanly with no
broken imports, full project build passing. `lookup-loader` moved to
read from Supabase Storage. Deliberately **not** touched in this pass:
the fileSeq bug and the multi-file queue/concurrency model — flagged as
next session's starting point.

**Orchestrator design — fileSeq/queue/RPC model (decided 10 Aug 2026):**

- **Per-file status, four values:** `queued | processing | ready |
  acknowledged` (spec §3a) — `ready` added to distinguish "processing
  finished, waiting on user ack" from "user has acknowledged," since a
  file can sit in `ready` while the user maps a later one.
- **`fileSeq`** assigned atomically at the `queued` transition (mapping
  confirmed, before processing starts) — a Postgres sequence or
  row-locked increment per party per match, so two files confirmed in
  quick succession can't race for the same number.
- **Worker pool: fixed at 3**, not one-per-file. Driven by the alpha
  client's real volume (11 files per party, not the 2-3 originally
  assumed) — spawning 11 simultaneous workers has no speed benefit past
  available CPU cores. Configurable constant, tunable after alpha
  testing shows real hashing times.
- **Dispatcher:** on a worker slot freeing, pulls the oldest `queued`
  file (lowest `fileSeq`) next, not the most recently mapped one. No
  preemption. This is what keeps the ordered mapping-file-write
  guarantee (§5) holding without extra bookkeeping.
- **`ready`-state UI prompt** surfaces only at the "load another file" /
  "Done" choice point — never interrupts active mapping of a later file.

**Invitee-upload RPCs — three, not one, each mapped to a distinct
lifecycle event:**

1. **`queue_source_upload`** — called client-side the instant mapping is
   confirmed (3c), before hashing starts. Params: `match_id`,
   `party_auth` (Supabase session for licensor, magic-link token for
   invitee), `filename`, `field_mapping` (jsonb). Validates party access
   to `match_id`, atomically assigns `fileSeq`, inserts `sources` row
   with `status = 'queued'`. Returns `source_id`, `fileSeq`.
2. **`mark_source_processed`** — called after the worker finishes
   hashing. Params: `source_id`, `party_auth`, batched hash payload.
   Validates ownership, bulk-inserts `company_hashes`/`contact_hashes`
   rows tied to `source_id`, flips status to `ready`.
3. **`acknowledge_source`** — called when the user confirms both output
   files saved (3f). Trivial status flip (`ready → acknowledged`), but
   a separate RPC since it's triggered by a UI action rather than a
   processing event and needs its own ownership check.

A combined single-RPC design was considered and rejected — the
two-phase timing (fileSeq assigned before processing, status updated
after) doesn't fit one call without either blocking the connection open
for the duration of hashing or calling it twice under one name anyway.

**RPCs implemented and tested (10 Aug 2026):** all three are live in
Supabase (migration `phase3_orchestrator_rpcs`), tested end to end
directly against the database before any client code was written
against them.

- **Correction against spec §9 caught during implementation:** the
  original `queue_source_upload` sketch included a `field_mapping`
  param for server-side storage. This contradicted the already-committed
  spec §9 decision (no server-side field-mapping storage) and the actual
  `sources` table has no column for it. Dropped — field mapping stays
  entirely local, written only into the client-side mapping CSV header
  block (§5).
- **`current_party_id(match_id)`** added as a new helper alongside the
  existing `has_match_access`/`is_own_party` — resolves the calling
  party (licensor via `auth.uid()`, invitee via the session-local
  `app.party_id` setting) so the three RPCs below don't have to assume
  which role is calling.
- **`sources.status` check constraint updated** to add `ready` as a
  fourth value (`queued | processing | ready | acknowledged`), per the
  earlier §3a addendum.
- **`queue_source_upload(match_id, filename, source_type)`** — assigns
  `file_seq` atomically via `pg_advisory_xact_lock` scoped to the party
  id (serialises concurrent calls, prevents two files racing for the
  same sequence number), inserts the `sources` row as `queued`. Tested:
  correctly returned `file_seq = '0001'` on first call.
- **`mark_source_processed(source_id, company_records, contact_records)`**
  — bulk-inserts via `jsonb_to_recordset`, correlates contact rows to
  their parent company row by `client_record_id` (unique per record
  within a match) rather than requiring the client to know
  `company_hashes.id` in advance, flips status to `ready`. **Real bug
  caught in testing:** the `jsonb_to_recordset` column-type list used
  bare `char` instead of `text` for the hash/standardised fields —
  `char` defaults to `char(1)`, which was silently truncating every
  multi-character value to its first character. Fixed before this ever
  reached client code.
- **`acknowledge_source(source_id)`** — flips `ready → acknowledged`,
  own ownership check via `is_own_party`. Tested: correctly rejects a
  call from a party belonging to a different match (`not authorized for
  this source`).

**Orchestrator client-side rewrite (10 Aug 2026) — engine pack adapted
to the multi-file queue model, not just Phase 3's earlier mechanical
ES-module conversion.** Real structural gaps found and fixed, not just
the planned queue/dispatcher work:

- **No contact processing existed at all.** The inherited orchestrator
  only ever detected and hashed organisation fields — `contact_hashes`
  insert was an unimplemented stub. Field detection extended with
  `EMAIL`/`FIRSTNAME`/`SURNAME`/`TELEPHONE` aliases; a real bug caught
  in testing here too — the loose partial-match detection pass let
  `ADDRESS` and `EMAIL` both silently claim the same "Email Address"
  column (or worse, `ADDRESS` alone claiming it with `EMAIL` going
  undetected). Fixed with an explicit exact-match entry plus a
  claimed-columns guard so one physical column can never be
  double-mapped.
- **SYN ID format rebuilt** to the fileSeq-inclusive form (spec §4):
  `SYN-[project]-[client]-[fileSeq]-[recordSeq]`.
- **`synerdgy-hash-pipeline.js` rewritten as pure, salt-parameterised
  functions.** The inherited version read a module-scoped session salt
  set via `window.addEventListener('pagehide', ...)` — breaks entirely
  inside a Web Worker (no `window`, no shared module state with the
  main thread). Caught before it became a runtime bug, not after.
  Direct-insert logic (`processAndInsert` et al.) removed — insertion
  now goes through `mark_source_processed`, called by the orchestrator
  on the main thread after a worker posts back a hashed batch.
- **`synerdgy-file-worker.js` — new file.** Real Web Worker, spawned
  once per pool slot and reused across files (not per-file). Receives
  an `init` message once (lookup tables, salt, project/client codes)
  then a `process` message per file; posts back `progress`/`batch`/
  `done`/`error`. Batches at 500 records, each batch triggering one
  `mark_source_processed` call (`p_final` only true on the last one —
  RPC amended to support this, tested with a real multi-batch call
  sequence confirming counts accumulate and status only flips once).
- **`synerdgy-orchestrator.js` rewritten** as a party-level session
  class: queue of file jobs, fixed 3-worker pool, dispatcher always
  pulling the oldest queued file (lowest fileSeq) into a freed slot, no
  preemption. `canFinish()` correctly gates on every job being
  `acknowledged`, not just an empty queue, per spec §3a.
- **Verified with a real browser, not just Node.** Vite's static build
  alone wasn't sufficient proof the `new Worker(new URL(...), { type:
  'module' })` pattern resolved — a throwaway smoke-test component was
  built, confirmed a separate worker chunk in `dist/`, then actually
  run in a browser via `npm run dev`. Full round trip confirmed working
  (correct SYN ID, correct 64-char hashes, correct batch/progress/done
  sequence) before this was treated as done.

**Email splitting (10 Aug 2026) — real gap caught against the recovered
M2 SQL, not part of the original plan.** The initial contact schema
had one `email` hash column. Checking `synerdgy-match-contact.sql`
directly showed `contact_exact` joins on `email_name` AND
`email_domain` both matching, while `contact_email_name` joins on
`email_name` alone — a single whole-email hash can't support the
second level at all, since the local part is never separable from an
opaque hash after the fact. Fixed: `contact_hashes.email` dropped,
replaced with `email_name`/`email_domain`, split client-side before
hashing (`synerdgy-file-worker.js`), RPC updated to match. Tested: same
local part across different domains hashes identically (enables
`contact_email_name`) while the domains themselves correctly hash
differently (so `contact_exact` doesn't false-positive).

**Nickname canonicalisation (10 Aug 2026) — `contact_name` match
level.** User-supplied `nicknames.csv` (270 rows, `canonical,nickname`)
loaded via a new `LookupLoader._parseNicknames` parser, resolved
through a new module `synerdgy-firstname-canonicaliser.js`. Two real
data ambiguities found and handled deliberately, not silently:
- `sandra` is both its own canonical name and a listed nickname of
  `alexandra`. Resolver checks "is this literally a canonical name"
  before "is this someone's nickname" — so `Sandra` always resolves to
  `sandra`, never `alexandra`.
- Six nicknames (`chris`, `nicky`, `nat`, `katie`, `kathy`, `kate`) map
  to 2–4 different canonicals each in the source data — genuinely
  ambiguous, no way to disambiguate from the nickname alone (`chris`
  spans christian/christina/christine/christopher). **Decision (10 Aug
  2026): resolve deterministically to the alphabetically-first
  candidate, accept some missed matches on these specific ambiguous
  cases.** Consistent with how org_algo's loose/broad tiers already
  trade precision for recall — `contact_name` sits below
  `contact_exact`/`contact_email_name` in the match hierarchy.
  Multi-candidate hashing (schema + RPC changes to try all candidates
  at match time) was considered and explicitly deferred as unwarranted
  complexity for a fallback-tier signal.
- `contact_hashes.firstname_canonical` added; `mark_source_processed`
  updated. Tested end to end: `Bob`/`Robert`/`Bobby` all canonicalise
  to the same hash while their raw `firstname_standardised` values stay
  distinct — confirmed both via a stubbed-worker round trip and a live
  RPC call.
- **`nicknames.csv` must be uploaded to the Supabase `lookup-tables`
  Storage bucket** alongside the other seven lookup files — an eighth
  file `LookupLoader.load()` now fetches in parallel with the rest; its
  absence fails the whole load, not just nickname resolution.

**Correction (10 Aug 2026, later session):** the paragraph above was
written before the actual client-side code existed — a documentation/
implementation gap caught on review. `nicknames.csv` was uploaded to
the bucket and `contact_hashes.firstname_canonical` was added live in
Supabase, but no local code referenced either one, and 11 of the 12
live migrations applied that day (everything after the Phase 1 schema)
had never been committed to git. A live bug was also found in the
process: two overloads of `mark_source_processed` coexisted — a stale
3-arg version from before the email-split migration, referencing a
`contact_hashes.email` column that no longer existed, ambiguous
against the correct 4-arg version on any 3-arg call. Fixed same
session (`drop_stale_mark_source_processed_overload`). Now actually
built and committed:
- `synerdgy-firstname-canonicaliser.js` — new module, both ambiguity
  rules from the paragraph above implemented and unit-verified
  (`sandra`-is-canonical-first; alphabetical tiebreak for
  chris/nicky/nat/katie/kathy/kate).
- `synerdgy-lookup-loader.js` — `nicknames.csv` added to `FILES`,
  `_parseNicknames` added, `tables.canonicalNames` /
  `tables.nicknameToCanonicals` populated.
- `synerdgy-file-worker.js` — derives `firstNameCanonical` per contact
  row via the new module.
- `synerdgy-hash-pipeline.js` — `firstname_canonical` hashed alongside
  the other contact fields; self-test suite extended to confirm
  Bob/Robert/Bobby hash identically on `firstname_canonical` while
  staying distinct on `firstname_standardised`.
- `supabase/migrations/20260810160000_git_catchup_10_aug_2026.sql` — a
  single idempotent migration bringing git in sync with everything live
  (Supabase doesn't retain original SQL text for already-applied
  migrations, so this is a schema-equivalent snapshot, not a
  replay of the original 11 files). Verified idempotent by re-running
  the non-function statements against the already-live schema — clean.
- Not independently verified against the live `nicknames.csv`'s actual
  byte content — the loader's header-detection parser follows the same
  defensive pattern already proven for the other CSV lookups, and the
  resolution logic was tested against representative mock data matching
  the documented ambiguous cases, but the real file wasn't fetchable
  from this session's sandbox. Worth a live `LookupLoader.load()` smoke
  test once this is merged.

**contact_fuzzy (consonant-skeleton matching) — explicitly parked**, on
product owner instruction (10 Aug 2026). Needs `firstname_consonants`/
`surname_consonants` columns and a consonant-skeleton algorithm,
neither of which exist. Revisit when prioritised — not blocking
anything else in Phase 3.

**M2 contact-level match support, current state:**

| Level | Status |
|---|---|
| `contact_exact` | done |
| `contact_email_name` | done |
| `contact_name` | done |
| `contact_telephone` | done |
| `contact_fuzzy` | parked |

**Output:** a party can load one or more files, get correct
non-colliding SYN IDs, and see field-mapping confirmation UI — this is
the biggest chunk of genuinely new engineering, even though it's built
on old code.

## Phase 4 — Output files

- Consolidated mapping CSV (spec §5) — header-per-file, appended across
  the session.
- Lookup workbook (spec §5a) — two-sheet `.xlsx`, clean table + audit
  metadata, generated alongside the CSV at every download point.
- Dual acknowledgement gate — both files must be confirmed saved before
  the party can proceed.

**Output:** the local file outputs described in the spec, generated
correctly at every per-file step.

**Started 10 Aug 2026.** Two real gaps found and fixed on the way in,
before any Phase 4 code was written:

- **`Papa`/`XLSX` were referenced as bare globals in
  `synerdgy-orchestrator.js`** (`_parseCsv`, `_parseXlsx`) with no
  import statement and no `package.json` entry for either — would have
  thrown `ReferenceError` the first time a file was loaded in a real
  browser. Both added as proper dependencies (`papaparse@^5.5.4`,
  `xlsx@^0.18.5`) and imported.
- **`confirmMapping` nulled `job.rawRecords` at dispatch time** (a
  deliberate Phase 3 memory optimisation — full rows live in the
  worker's structured clone, no need to hold them twice on the main
  thread) — but Phase 4's output writer needs each row's `unique_id`
  value, which only exists in `rawRecords`, and by the time
  `onFileReady` fires that reference was already gone. Fixed by
  extracting a lightweight `job.uniqueIds` array (just the ID strings,
  positionally matched to SYN ID generation) before the full rows are
  dropped — a fraction of the memory cost of keeping full rows around,
  and it's the only piece of raw-row data the output writer actually
  needs. `job.uploadedAt` (ISO timestamp, captured at confirm/queue
  time) added alongside it.

**`synerdgy-output-writer.js` — new module.** Implements spec §5 (CSV)
and §5a (workbook) as a standalone class, called from the
orchestrator's `onFileReady` handler rather than folded into the
orchestrator itself — keeps the queue/RPC/worker-pool class focused,
matches the separation the Phase 3 header comment already described.

- **fileSeq-ordered flush queue**, per spec §3a: a file's block isn't
  written until every lower fileSeq has already flushed, even if it
  finished processing first. `addFile()` returns which fileSeqs were
  newly flushed — the caller uses that to know when a file's own
  re-download/acknowledge prompt (§3f) can actually surface, since the
  file's rows genuinely aren't in the downloadable CSV until its block
  flushes. Verified with a real out-of-order test: file 2 added before
  file 1 flushes nothing until file 1 arrives, then both flush together
  in the correct order.
- **SYN IDs are recomputed locally**, not read from the hashed
  batches — those never carry the plaintext `unique_id` by design (spec
  §9). Only needs `fileSeq` + row position (same formula as the file
  worker's `_synId`, duplicated with a comment since the worker module
  can't cleanly be imported on the main thread) and the lightweight
  `uniqueIds` array above — doesn't need to wait on hashing to
  complete at all.
- **Incremental output** (§5a performance note): rows/blocks accumulate
  in memory across calls; only the final CSV join / `XLSX.write` step
  re-runs on each download, not any of the row derivation.
- **Known gap, not silently downgraded:** spec §5a asks for Sheet 1 to
  be "formatted as an Excel Table object." The community (free)
  `xlsx` package can't write real OOXML Table parts — that's a SheetJS
  Pro feature. Shipped instead with `!autofilter` on the full range
  plus a frozen header row — sort/filter dropdowns work, range mostly
  stays stable, but it isn't a true Table object. **Open decision:**
  accept this as the v1 answer, or take on SheetJS Pro if true Table
  behaviour turns out to matter once real users are in Excel with it.
- Verified end to end against real `papaparse`/`xlsx` (not mocked) —
  CSV block format, block ordering, and the workbook's two sheets all
  round-tripped correctly through actual `XLSX.read`/`XLSX.write`.

**Still to do:** wire `OutputWriter` into an actual upload UI component
(`src/features/upload/` is still just a README placeholder — no `.jsx`
exists yet) and the dual-acknowledgement gate UI itself (`acknowledgeFile`
already exists in the orchestrator from Phase 3; nothing yet calls it
from a real "I've saved both files" confirmation control).

**Upload UI built (10 Aug 2026, later same day).** `UploadFlow.jsx` —
one component, works for both parties via an `inviteeToken` prop
(licensor omits it, invitee passes theirs). Wired into both entry
points: `InviteLanding.jsx` (invitee, behind a "start uploading" button
after the invite-confirmation screen) and `CreateMatchForm.jsx`
(licensor, behind the same button after match creation — needed
`createdMatch`/`createdClient` kept in state, previously discarded once
the magic link was shown). Verified through the real Vite/React build,
not just `node --check` — 80 modules transform cleanly, oxlint clean
on every touched file, and the worker chunk splits out correctly,
confirming the `new Worker(new URL(...), { type: 'module' })` pattern
still resolves with the new wiring in place.

**A production-breaking gap was found and fixed before any of this
could actually work, not part of the plan going in.** `current_party_id`
and `is_own_party`'s invitee branch relied on
`current_setting('app.party_id', true)` — a session GUC nothing
client-side has ever set, and which magic-link (non-Auth-session)
invitees have no mechanism to set at all across separate stateless
PostgREST requests. Verified live: the GUC reads `null` on a genuinely
separate call. Every invitee-facing RPC (`queue_source_upload`,
`mark_source_processed`, `acknowledge_source`) and the direct salt
fetch would have failed "not authorized" for every real invitee, every
time — despite passing the Phase 3 "end to end" test, which had bundled
`set_config` into the *same* `execute_sql` call as the RPC, a trick a
real browser request can't replicate.

Fixed by threading an explicit invitee token through instead of relying
on ambient session state — same pattern `invitee_get_match` already
used correctly:
- The three orchestrator RPCs gained a `p_invitee_token` parameter,
  checked directly against `parties.magic_link_token` inline (not via a
  shared helper — see below for why).
- New `get_match_salt(p_token)` RPC — invitees no longer go through the
  RLS-gated direct `matches` select `loadSalt()` used for licensors.
- `invitee_get_match` extended to also return `match_code`/`client_code`
  — the invitee had no other RLS-safe way to get the values
  `projectCode`/`clientCode` (spec §4's SYN ID format) need. Return-type
  changes aren't possible via `CREATE OR REPLACE` — this one was
  drop-then-create, not an additive change.
- `synerdgy-hash-pipeline.js`'s `loadSalt()` and `synerdgy-orchestrator.js`
  gained an `inviteeToken` parameter, threaded from the constructor
  down through every RPC call and the salt fetch.

**Caught and fixed the same overload trap twice more while doing this**
(same class of bug as `drop_stale_mark_source_processed_overload`
earlier in the day): the first attempt gave `current_party_id`/
`is_own_party` a second, token-accepting overload — `CREATE OR REPLACE`
with an added parameter creates a *new* overload rather than replacing
the old one, and RLS policies are pinned to the original 1-arg
`is_own_party` by OID, so it couldn't even be dropped without cascading
through five policies. Worse, leaving both in place would have made
every ordinary 1-arg call — which is all RLS policies ever do — newly
ambiguous, breaking RLS everywhere, not just the new RPC path. Caught
immediately by testing the no-token call path right after applying the
migration, rather than assuming it worked from the positive test alone.
Corrected by leaving `is_own_party`/`current_party_id` completely
untouched and inlining the token-check logic directly into the three
orchestrator RPCs instead — no shared helper, no overload surface at
all. Re-verified: exactly one signature per function afterward, all
five RLS policies confirmed still referencing the original untouched
`is_own_party(uuid)`, and both the positive (real token, separate
stateless call) and two negative cases (no token; garbage token) tested
directly against live Supabase, not simulated.

**Still open:** the "Done" button has no RPC to call yet — it just sets
local UI state. Wiring it to actually trigger the Phase 5 matching run
is explicitly Phase 5's job, not this one. No results/Venn UI exists
yet either (Phase 6) — `UploadFlow`'s "done" state is a dead end by
design until those phases land.

**Real smoke test run, 11 Aug 2026 — first genuine end-to-end pass.**
Everything up to this point had been verified through builds, unit
tests, and direct SQL against live Supabase — real, but none of it was
an actual person clicking through the actual app. This was: create a
match as licensor, open the real invite link, upload a real 1964-row
CSV as the invitee, confirm mapping, watch it process, download both
outputs, acknowledge. Genuinely passed — 1964/1964 rows landed
correctly in both `company_hashes` and `contact_hashes` through the
real invitee `anon`-key path (not the sandbox's elevated `execute_sql`
access this session had been using for everything else), SYN IDs
formatted and incremented correctly, `status` reached `ready` exactly
as expected. This is the first real confirmation the invitee
token-auth fix actually works outside a controlled test.

Two things only a real run surfaced, both fixed same session:

- **Blank `unique_id` when no ID column is mapped** — product feedback
  from watching the real output, not a bug exactly, but a real gap: a
  blank cell gives the party nothing to trace a row back to. Now falls
  back to the row's 1-indexed position within its file, both when no
  `UNIQUE_ID` column is mapped at all and when an individual row's
  value in a mapped column is blank. Re-verified against a real
  generated CSV — fallback values `1`, `2`, `3`... appear exactly where
  blanks would have been.
- **Frozen header row in the lookup workbook never worked, at all** —
  attempted fix used the documented `!freeze` property shape from the
  installed `xlsx` package's own README, which turned out to be wrong
  or describing an unshipped feature. First attempt looked plausible
  (matched the documented shape) but produced no `<pane>` element in
  the actual file. Confirmed two ways, not just inferred: unzipped the
  generated `.xlsx` and read the raw sheet XML directly (since SheetJS
  documents some properties as write-only-not-read-back, a round-trip
  read check alone wasn't reliable here), then found in the installed
  package's own source that `write_ws_xml_sheetviews` never reads
  `!freeze` under any circumstance — only right-to-left is handled.
  Not a config mistake, genuinely unsupported for writing in this
  library. Dropped rather than left in as dead code that looks like it
  should work. `!autofilter` (the other half of the original workaround)
  **is** confirmed genuinely working, same raw-XML method. Net effect:
  Sheet 1 has working sort/filter dropdowns, no frozen header row, no
  true Table object — spec §5a's "Excel Table object" ask remains
  unmet in this library regardless.

## Phase 5 — Matching logic

**Update:** the match RPCs have since been recovered in full — M1 (org,
`synerdgy-match-org.sql`) and M2 (contact, `synerdgy-match-contact.sql`),
plus their JS wrappers. This phase is substantially de-risked from a
"rebuild from a description" job to an "adapt working, previously-applied
code" job — the same category as Phase 3.

One correction the recovery surfaced: the org intent-to-key mapping in
the original design draft was wrong (had `org_algo_2`/`org_algo_4` for
standard/broad). The recovered SQL is ground truth — see spec §6 for the
corrected table. Worth a final sanity check against the SQL before this
becomes load-bearing for the new build, but the two independent recovery
passes now agree with each other, which is a reasonable confidence
signal.

- Adapt `synerdgy-match-org.sql` (`run_org_match`, `run_org_match_all`)
  and its runner largely as-is.
- Adapt `synerdgy-match-contact.sql` (`run_contact_match`,
  `run_contact_match_all`) and its runner largely as-is — this is where
  the five-level fuzzy contact logic lives, strictly anchored to a prior
  org match.
- Add the new `match_scope` and `site_match` flagging (spec §6) — this
  **is** genuinely new, not in the recovered SQL, since site matching
  wasn't a concept in the original engine.
- Wire the explicit "Done" action (Phase 3) as the actual trigger for
  running these RPCs — not file-count-based (per this session's earlier
  correction).

**Output:** matching actually runs and produces flagged `match_records`
rows.

**Still genuinely missing, not just deferred:** M3 (dedupe/self-match)
was not recovered — reconstructed once already from the M1 pattern in a
past session, but that reconstruction wasn't captured. Not needed for
Exchange's core two-party flow (a two-party pipe doesn't need internal
dedupe), so leave it out of this build unless a future requirement
surfaces.

## Phase 6 — Results delivery

- Aggregate Venn (spec §7) — counts-only query, shown to both parties
  regardless of match type. Lowest-risk part of this phase; no PII
  exposure to worry about.
- Detailed results fetch for the designated viewing party — file-picker
  re-selection of their saved mapping file/workbook, session_id
  validation (spec §8), local join, flagged extract generation.

**Output:** both parties see the overview; the designated party can pull
detailed, locally-joined results.

## Phase 7 — Notifications

None of this exists yet — the README explicitly notes the original
Edge Function stubs (`send-loader-invite`, `notify-admin-load-complete`)
were never built, only planned.

- Invite email (licensor → invitee, with magic link).
- "Your turn" email (party 1 done → party 2).
- "Results ready" notification to whichever party is designated to view.
- Resend capability for all of the above — flagged in the README as a
  requirement, not optional.

**Output:** the flow runs without a human manually pinging people at
each step.

## Phase 8 — Hardening and edge cases

- File-tampering behaviour (accepted risk per spec §8 — worth a
  deliberate test, not just an assumption).
- What happens if a party abandons a session mid-upload — does a stale
  session block a new one, expire, or allow restart?
- Confirm the dual-file acknowledgement (Phase 4) and the "Done"
  confirmation step (this session's discussion) actually stop premature
  or accidental submissions in practice, not just in design.

---

## Suggested build order and dependency notes

Phases 0–2 are strictly sequential — nothing else can be tested without
them. From Phase 3 onward, the **engine adaptation (3–4)** and **matching
logic (5)** could run in parallel workstreams once Phase 1's schema is
settled, since they touch different parts of the system. Phase 7
(notifications) is the easiest to defer or stub with manual sends early
on, if the goal is to get a working end-to-end test of the core flow
before investing in the polish layer.

**Single biggest source of schedule risk, updated:** with M1/M2 now
recovered, no phase is a from-scratch rebuild anymore — everything is
either adapting working, previously-applied code or building
well-specified new logic (session model, `match_scope`/`site_match`,
notifications, the two output files). The residual risk shifts to the
mundane kind: reconciling the recovered SQL against the live schema once
Phase 1 is built, and general integration risk of wiring several
previously-separate scripts into one coherent flow for the first time.

---

## 30 Nov 2026 — Handoff to Claude Code: baseline and security

`docs/spec.md` is now the refreshed handoff spec and is the current truth
where this log disagrees with it.

- **Baseline.** The live database's 17 migrations are committed under their
  original versions, each checked against the stored SQL's MD5. The two
  pre-existing files moved to `supabase/superseded/`. Nothing in the live
  database sat outside the migrations.
- **`create_match` RPC** replaces the four direct inserts in
  `CreateMatchForm.jsx`, in one transaction. Codes are generated in the
  database; the designated viewer (slot 2) is set at creation.
- **Direct writes closed.** Browser roles are read-only on every table and
  have no access to the hash tables; all writes go through SECURITY DEFINER
  RPCs. This fixed a hole where any licensor knowing a match id could add
  themselves as a party to another licensor's match.
- **Decisions recorded in the spec:** SYN IDs are unique per party only, so
  matching and results always filter by `party_id`; matching runs in the
  background, not inside the Done request (PostgREST timeouts); the
  `match_records` unique key is `(match_id, record_id_a, record_id_b,
  match_scope)` per D1; D6 needs token expiry and revoke columns.
- **Environment.** A personal cloud environment `synerdgy` allows
  `cdn.sheetjs.com` (the xlsx tarball) and the Supabase project host.
