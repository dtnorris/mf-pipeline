# Monster Finder pipeline v0.1

Build a reviewable NPC Master Catalog (NMC) from one publication at a time.
Stage 1 writes four text cells per new entry on Sheet1. They hold the
persistent NPC-ID, published name, starting printed page and exact Book
Library name. All other fields remain blank on new rows. Stage 2 enriches
accepted rows deterministically. No inference, assessment, Git operations
or network services run here.

The [design repository][design] defines the schema and acceptance rules.
Stage 1 targets the v0.2.1 blank template, NMCMCD v1.0.1 and the v1.0
operator interface. Stage 2 targets NMCMCD v1.1.0 and the v1.1 workflow.

## Install and test

Use Ruby 3.2 or newer and Bundler. Install the gems once with
`bundle install`. Prefix commands with `bundle exec` for bundle-local gems.

| Task | Ruby equivalent | Scope |
| --- | --- | --- |
| `rake` or `rake unit` | `ruby test/unit.rb` | In-memory logic |
| `rake integration` | `ruby test/integration.rb` | CLI, workbook and storage |
| `rake test` | `ruby test/all.rb` | Both suites and full coverage |

Use `rake` during development. Put new tests of extraction, reconciliation,
ID assignment and editorial decisions in `test/unit/` using synthetic
strings and Ruby objects. No reader, config or workbook is needed.
Unit coverage describes only the library files loaded by these tests.
It is computed in memory and leaves the full report untouched.

Use `test/integration/` for behavior that depends on external interfaces.
Name files in either directory `*_test.rb` for automatic discovery. Run
`rake test:contract` before submitting a change. All tests use synthetic
inputs. For integration tests and actual ingestion, set
`AF_SOURCE_MD_ROOT` to the absolute path of the public [reader][reader]
checkout. The tested revision is
`073e9e62252961eafadb78e19022b14182a6965a` (API v0.1).

```sh
export AF_SOURCE_MD_ROOT="$(cd ../af-source-md && pwd -P)"
bundle exec rake test:contract
```

The integration suite uses a fixed UTC offset for ZIP timestamps. It
checks workbook preservation and catalog recovery in temporary directories.
Three calls use separate Ruby processes. One verifies that `bin/nmc`
returns exit code 2 when a candidate needs review. Two interrupt catalog
adoption just before the atomic rename. Other calls use `NMC::CLI.run`
in process. Two scoped Minitest stubs simulate disk-full errors. Keep
these tests serial because they temporarily change process settings.

### Test health

Each suite reports elapsed time from setup through reporting using a
monotonic clock. A warning suggests investigation. Exceeding a limit
fails the command even if the assertions pass. Skips and empty runs fail
as well.

| Suite | Warn at | Fail above |
| --- | ---: | ---: |
| Unit | 200 ms | 250 ms |
| Integration or full | 1,250 ms | 1,500 ms |

`rake test:contract` runs these checks in order, stopping on failure.

1. `rake test:runtime` runs the unit and full commands separately. It
   also checks their wall times including Ruby startup and shutdown.
   This catches slow startup without spawning a child on plain `rake`.
2. `rake test:lint` checks Minitest structure with RuboCop. For example,
   a nonpublic test or an assertion after an expected exception can
   leave behavior untested.
3. `rake test:deps` executes each test file alone in a fresh process to
   catch hidden load-order dependencies. Lint and file isolation are
   outside the runtime budgets.

Use `rake test:slow` for the five slowest tests, or
`ruby test/unit.rb --verbose` for individual unit timings. Investigate
regressions before changing limits. The budgets target local development
on Apple Silicon with Ruby 4.0.6.

### Coverage

`rake test` and its alias `rake test:coverage` run the full suite once.
SimpleCov measures `lib/**/*.rb`, including unloaded files, and writes
`coverage/index.html` locally. Test code, the external reader and the
executable wrapper are outside this scope. Only hits in the current
test process count. No results are merged across runs or subprocesses.

The full suite fails if either ratio drops below the committed floor in
`test/suite.rb`. The starting floors are 808/856 executable lines and
294/409 branches, measured on Ruby 4.0.6. Review increases with the
code change. Normal runs never rewrite these values. Ruby versions can
differ in how they count executable code.

Use a name filter for a focused check, such as
`ruby test/all.rb --name /test_operator_journey/`. Focused runs leave
the report alone and do not certify coverage. Run the complete contract
before review.

## Configure the private inputs

Keep the config, library export, sources, indexes, logs, reports and
populated workbooks outside this public checkout. Use a private directory
on a local filesystem supporting locks, hard links and atomic rename.
Use a single work directory paired with one catalog. Create both empty
directories first. The catalog can be the private catalog data checkout.
No separate repository is needed for runs.

Set `NMC_CONFIG` to a private YAML file like this one. Paths are relative
to that file unless absolute.

```yaml
template: design/NMC_NPC-Master-Catalog_v0.2.1.xlsx
library: library.yml
source_root: markdown
registry: markdown/source_registry.yml
pdf_root: originals
work: work
catalog: catalog
```

The template must be blank. Use the private `library.yml` as a reviewed
export of selected Book Library rows. Copy names exactly. Preserve
publisher, year and ruleset fields when available. Add a confirmed edition
description, the exact relative Markdown file and its SHA-256. Use
`shasum -a 256` to get a digest after checking the actual edition. Include
both PDF fields when binding an original. This example uses placeholders.

```yaml
- Name: Volume A
  Publisher: Fixture
  Pub: 2026
  5e Kind: "5.0"
  edition: "First printing"
  file: Volume_A.md
  sha256: "<verified Markdown SHA-256>"
  pdf: Volume_A.pdf
  pdf_sha256: "<verified PDF SHA-256>"
  indexes: {main: 1, supplement: 1}
  index: inventory.json
```

The AF registry stays read-only. The official resolver must select the
same file. A unique filename match raises a warning and still requires
the confirmed export and digest. Register or correct sources separately.
Multiple matching titles, conflicting files and unconfirmed revisions stop
the run. Give distinct publications distinct canonical names.

The reader supplies the original UTF-8 bytes. Each physical leaf starts
with a marker like `<!-- PDF Page 7 -->`. Use a separate marker like
`<!-- Printed Page 003 -->` before its first profile. Numeric printed
markers use the registry's signed page adjustment when configured.
Unadjusted labels remain text. A PDF position or viewer label never fills
a missing printed page. Unresolved labels such as `TBD` or `unpaginated`
and recognizable stat blocks before the first PDF marker stop identification.
Repair the source and update its verified digest before retrying.

### Independent index inventory

Transcribe or extract each available index privately and check its scope
against the book. Keep one inventory row per occurrence. Declare each
list's total separately. The JSON path is relative to the library export.
The list name describes its scope. Use `index_page` for the index itself
and optional `page` for an explicitly indexed starting page. Omit the
latter if the index gives no printed page for the entry.

```json
[
  {"indexed":"main","index_page":"ii","name":"Profile A","page":"003"},
  {"indexed":"supplement","index_page":"iii","name":"Profile B"}
]
```

If the publication has no indexes, use `indexes: {}`, omit `index`, and
supply a `no_index_reason`. Each body-only entry then requires review.
The pipeline reserves page-specific matches before matching entries without
a page. It checks list totals and individual matches. An incomplete
transcription and a matching omission in the body can escape detection.
Always verify coverage against the original.

For a unique normalized body title, a straight apostrophe (U+0027) and
a right curly apostrophe (U+2019) are equivalent for index reconciliation.
The original body spelling supplies the catalog name, and both observed
spellings remain in the evidence. Whitespace or other spelling differences
and typographic mismatches involving ambiguous normalized titles still
require review. Body, boundary and identity checks remain in force.

## Run, review and accept

```sh
bin/nmc status
bin/nmc identify "Volume A" --dry-run
bin/nmc identify "Volume A"
bin/nmc review R-0001
```

Use the actual IDs returned by the tool. Review the private report,
evidence and candidate workbook. Paths are relative to `work`. Inspect
the workbook read-only. Saving it in a spreadsheet application may change
its bytes. If the candidate is ready, accept it by its own ID. If it
requires a correction, edit only the indicated `decisions.yml`.

Keep the generated run and candidate references. Every decision needs a
reason. Use the exception number and one allowed action from the current
report. This example records a verified boundary correction. The offsets
are illustrative.

```yaml
run: R-0001
candidate: C-0001
decisions:
  - exception: E-001
    decision: correct_boundary
    reason: "The final paragraph is a separate sidebar."
    ranges: [[230, 640], [790, 995]]
```

- `correct_boundary` takes ordered `[start, end)` byte ranges in the
  original UTF-8 file, starting at zero. Supply optional `name` to fix
  the published title or `shared` to replace linked rule spans. Keep the
  same starting page, title evidence, statistics and action sections.
  Keep at least one Actions or Features heading with content. Check flagged
  continuations against the next PDF page and add their spans when relevant.
  For an unflagged block, replace `exception` with the body reference
  (for example, `entry: B-0001`).
- `include` confirms a body-only entry or its verified original spelling.
  `exclude` records a non-entry. Account separately for an unmatched index
  reference. Never exclude a profile to hide a conversion gap.
- `retain_both` confirms separate same-name profiles on one printed page.
  Verify each boundary. To reject a duplicate instead, use `exclude` with
  both the collision's `exception` and one `entry` such as `B-0002`. Review
  any unmatched index occurrence separately.
- After inclusion review, colliding profiles reuse IDs when their exact
  source spans match uniquely in both versions, even if their order changed.
  When that fails, check the accepted and current sources. Use `confirm_id`
  with the ID's `exception` and one listed `entry`. The exception binds the
  existing ID. Never choose by position alone.
- A missing printed marker or displaced accepted identity requires source
  reconciliation and a new run. Decisions cannot invent printed pages.

```sh
bin/nmc review R-0001 --apply-decisions
bin/nmc review R-0001
bin/nmc accept C-0002
bin/nmc status
bin/nmc identify "Volume A"
```

After upgrading from a version without per-profile hashes, rerun `identify`
for pending proposals if replay detects changed evidence. Accepted catalogs
remain readable. On re-extraction, older collisions need explicit ID review.

If a reconciliation rule changes a pending report, rerun `identify` and
review the new exception references before applying editorial decisions.

The whole file is checked before a revision is published. Old proposals
stay available for comparison. Each revision has a fresh decisions path.
Use the latest review to locate it. Blocking issues keep new identities
in staging until the entire book is resolved. Only `accept` advances the
catalog. Repeating the same accepted input returns `NO CHANGES`.

### Results and recovery

| Exit | Meaning |
| --- | --- |
| 0 | Success, dry run, or no changes |
| 1 | Execution failure |
| 2 | Review required |
| 3 | Incomplete run |
| 4 | Blocked, stale or invalid input |

Use `--json` for one result object or `--verbose` to include the private
working directory. Status and unflagged review are read-only. Dry run
checks the selected inputs without reserving identifiers. After a stop,
check status and use `bin/nmc identify "Volume A" --resume` for a single
compatible interrupted run. A failed correction can be retried against
its original editor. If a base or input changes, rerun identification
and review the new candidate. Never renumber old work.

The catalog holds immutable version directories. Each contains the
workbook, identity mapping with boundaries and decisions, and acceptance
receipt. `CURRENT` selects one set. Acceptance verifies reviewed hashes,
replays the proposal, reopens the workbook and compares every package
part against the authorized append. The final same-filesystem pointer
rename switches all three artifacts together. After an interrupted
acceptance, check status before retrying the same candidate. Retain
`sequence.json` with the catalog even when clearing temporary runs.

Back up the entire private catalog, source revisions and configuration.
Do not edit accepted files in place. Integrity checks detect drift within
trusted local storage. They do not authenticate a hostile storage owner
or promise durability after hardware failure.

## Recognition limits

The body reader handles line-based size/type, Armor Class and Hit Points
structures. It checks incomplete anchors, wrapped headings, multiple
profiles per page, linked rules and some interrupted blocks. Automatic
ranges start and end on one physical leaf. Review possible continuations
against the PDF and supply additional spans when needed. Index titles
help disambiguate local headings. Only body evidence can create an entry.

Stage 1 accepts additions and updated evidence. An existing identity with
a changed name, page or ambiguous locator needs manual reconciliation.
This version supports one Markdown file per edition. It has no general
PDF table parser, segmented-book workflow, workbook migration or support
for Stage 3 writes. Owner review remains essential even for a clean
proposal.

## Stage 2 input preflight

The first Stage 2 increment targets NMCMCD v1.1.0 and the v1.1 pipeline and
operator contracts. Run `bin/nmc enrich "Volume A" --dry-run` only after
Stage 1 is accepted. This checks the current source binding, accepted identity
mapping, and every separately framed, half-open UTF-8 profile byte range and
hash. It does not discover profiles again, resolve shared rules, allocate IDs,
write candidate files, or calculate field values. A successful result is
`DRY RUN` with a verified profile count, not an accepted enrichment. An
unverified source, missing profile hash, invalid range or mismatched mapping
blocks the command. Changes to the confirmed edition or bound source inputs
block the preflight; unrelated registry changes and resolver diagnostics follow
the existing Stage 1 binding rule.

### Read-only field preview

After accepted input preflight succeeds, use
`bin/nmc enrich "Volume A" --dry-run --field-preview --json`
to inspect proposed core, metadata, defense, ability and movement outcomes
under NMCMCD v1.1.0. This preview supports the Flee-style layout and reports
all 35 Stage 2 positions with per-field status, evidence, and grouped unknown
reasons, including spellcasting and action-economy counts. AG is deferred.
Some source variants remain unknown. No workbook, generation, run, or accepted evidence is written;
the preview is not a candidate for acceptance. Redirect the JSON only to a
private qualification workspace.

[design]: https://github.com/dtnorris/monster-finder-design
[reader]: https://github.com/dtnorris/af-source-md

### Reviewed source revisions

Use `bin/nmc revise-source "Volume A" /private/source-review.json` for a
reviewed length-preserving byte permutation of an accepted edition. The
review binds the accepted catalog and identity mapping digest, old and new
Markdown digests, PDF digest, per-page permutations and affected profiles'
old/new ranges and hashes (schema `mf-source-revision-review/v1`). The
current library and source must agree with the new digest. Review the
resulting candidate and explicitly accept its ID using the existing commands.
No editorial decisions can be applied to this candidate. The workbook is
copied byte-for-byte; the immutable successor binds the reviewed proof and
revised profile evidence in its identity mapping. Do not edit accepted
generations. A source revision is not Stage 2 enrichment acceptance.

### Reviewed action timing

An optional private `nmc-action-timing-review/v1` JSON review can be supplied
with `bin/nmc enrich "Volume A" --dry-run --field-preview --action-review /private/timing.json`.
Bind it to the book, edition, Markdown and PDF hashes, reviewer, and a
nonempty list of records with accepted NPC ID, profile hash, exact feature
label, action column (AB, AC, AD or AH), basis (publisher_rule or
owner_interpretation), locator and reason. Only otherwise-unclassified
feature timing may be reviewed. Duplicate, stale, conflicting or unused
records block the preview. Exact review bytes and digest are retained in
preview evidence alongside the reviewed option. Without this input the
existing deterministic preview is unchanged.


### Stage 2 generation and acceptance

Run the following against a private qualification catalog first:

```sh
bin/nmc enrich "Volume A" # optionally --action-review /private/timing.json
bin/nmc review R-0002
bin/nmc accept C-0002
bin/nmc status
bin/nmc enrich "Volume A"
```

Use the actual run and candidate IDs, never the illustrative numbers.
Enrichment uses only the accepted source ranges and may not allocate NPC IDs.
Unknown active outcomes block staging and report grouped reasons and IDs.
The candidate workbook writes the 34 active fields with native XLSX types;
AG stays blank. Formula-dependent numeric fields stay truly blank; N/A is
a text sentinel. Stage 1 identity, other books, and all out-of-scope cells
are preserved. Review the candidate workbook, values in review.md, and
complete private evidence.json before accepting.

Acceptance replays the evidence, verifies candidate hashes and exact permitted
workbook changes, and adopts the identity mapping unchanged. The immutable
generation includes field-evidence.json (book-keyed, versioned evidence),
digest-bound by acceptance.json. Later catalog advances preserve and verify
that evidence; legacy Stage 1 generations remain readable. The reviewed
timing input is preserved verbatim and reused for unchanged enrichment,
which returns NO CHANGES without allocating a run. Source changes to an
already enriched book block Stage 1 changes rather than silently attaching
old enrichment to new boundaries. A separately reviewed correction workflow
is required before such a book can be revised. Stage 3 is not implemented.
