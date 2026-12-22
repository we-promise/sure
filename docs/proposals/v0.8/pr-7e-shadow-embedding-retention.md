# PR 7e: Shadow runs, embedding settings and file retention (delivery plan)

**Companion to:** [`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §4.6 (`Setting.ai_shadow_rates`),
§5.5 (the vector store and a changed `embed` route), §6 (`embed`'s manifest per store), §8.2
(shadow runs), §13 (agreement by confidence band), §18 (the shadow rate's breaking change) and
§19 item 7e; [`pr-7b-instance-ai-pages.md`](pr-7b-instance-ai-pages.md),
[`pr-7c-family-keys.md`](pr-7c-family-keys.md) and
[`pr-7d-features-consent.md`](pr-7d-features-consent.md). Register rows: "OpenAI vector stores vs
pgvector" (the threshold and dimensions per embedding model) and "Shadow runs: the operator sets
the rate and route, each family opts in" in [`rubyllm-spike-report.md`](rubyllm-spike-report.md).
**Status** (2026-12-17): built as draft #6518, `feat/ai-shadow-embedding-retention` (worktree
`~/src/sure-ai-7e`, test database `sure_test_ai_7e`), on #6517 (7d) at the top of stack #6292.
English only in #6518; translations PR #6529 (`i18n/ai-shadow-embedding-locales`, stacked on #6521
above #6518) covers the 13 AI settings locales, the 7 existing `models/ai` locales and 18 account
statement locales. 6c follows the stack on `main` as #6574.

**Reworked** (2026-12-22, call by @josh-sanders): the pages follow
[`ai-settings-pages.md`](ai-settings-pages.md), section "7e". It replaces this plan's
places the comparison, re-index and kept-file settings appear. Where the two differ, that document applies.

## Outcome

A family admin chooses whether the instance may compare a second model on the household's
categories, and sees how often the two agreed. The super admin sets how often comparisons run.
A household's documents stay where they were indexed until a family admin chooses to re-index or
delete them, whatever the embedding model, its key or its vector size. A family decides whether
Sure keeps the files behind its documents and statements.

## Done when (§19 7e)

- [x] **A changed embedding model or key deletes nothing.** Older copies are listed, and not
      searched, until a family admin re-indexes or deletes them.
- [x] **Dimensions.** A model with another vector size indexes into its own table; nothing fails
      with `InvalidOutput`.
- [x] **Store moves re-ask.** Moving `embed` between a vector store and an embedding model gives
      `:consent_outdated` until a family admin reviews Documents.
- [x] **A family's key** on the embedding endpoint is used for that family only.
- [x] **Threshold.** Each embedding model's search score threshold applies to both stores.
- [x] **Shadow comparisons.** A family turns them on without affecting others. The rate is the
      instance's, per feature. Shadow calls show under their own operation in usage.
- [x] **Retention.** Flipping either switch deletes nothing already stored. With statement files
      not kept, the vault shows "file not kept" and "Read again" is gone.
- [x] Screenshots of the pages in the PR.

## Design

```mermaid
flowchart LR
  subgraph Shadow
    SR[(Setting.ai_shadow_rates)] --> SH[Ai::Shadow.rate]
    FC[(ai_consents: shadow_categorize)] --> RT[Ai::Router]
    SH --> J[Ai::ShadowJob] --> C[(Ai::Comparison)]
    C --> FP[Categories row: the family's results]
    C --> HP[8a health: agreement totals]
  end
  subgraph Embedding
    ER[embed route: one instance model] --> ID["Ai::Embeddings.identity(family)"]
    FK[family key on its endpoint] --> ID
    ID -->|written on each copy| FD[(family_documents.metadata)]
    ID -->|filters| S[search_documents]
    FD -->|older identity| P[Documents row: re-index or delete]
    ID --> T["vector_store_chunks_&lt;dims&gt;"]
  end
```

### What exists today (top of the stack, #6517)

- **Shadow runs.**
  - `Ai::Shadow.rate` (`app/models/ai/shadow.rb`) reads `families.categorization_shadow_rate`.
  - A family admin sets it, and sees its results (`_shadow_results`), on the preview
    categorization page (7b).
  - 7d consents `shadow_categorize` for families with a rate above 0, but no page grants or
    withdraws it: `CONSENT_ROWS` leaves shadows out.
- **Score threshold.** `VectorStore::Base::MIN_SCORE = 0.3`, read by the OpenAI adapter (sent as
  `ranking_options` and filtered again) and by pgvector.
- **Dimensions.**
  - pgvector creates `vector_store_chunks` lazily as `vector(<embed model's dimensions>)`, and
    `check_dimensions!` raises `InvalidOutput` when the model changes size.
  - Qdrant is still a stub.
- **The `embed` route** holds one instance model (7b). 7c keeps `embed` and the shadow routes off
  family routes and keys (`AiFamilyRoute.customisable_features`, `ai_routes_for`'s early return).
- **Index records.** Nothing records which model, endpoint or key indexed a document. A family has
  one `vector_store_id` and `vector_store_endpoint`.
- **Files.**
  - A non-PDF family document's file is purged once its indexing settles
    (`FamilyDocument#purge_file_if_settled`).
  - Statement files are never purged, and `AccountStatement` validates `original_file_attached`.
- **`embed`'s manifest** has one `depends_on_vector_store` entry (7d call 6).

### Schema (one migration, current Rails version; schema.rb edited by hand, never run here)

| Change | Detail |
|---|---|
| `Setting.ai_shadow_rates` | hash, feature key → 0..1. With exactly one family, `{ "categorize" => <its rate> }` when above 0; otherwise empty |
| `families.categorization_shadow_rate` | dropped, with `chk_families_categorization_shadow_rate`. `down` restores it at 0 |
| `ai_models.search_threshold` | decimal, not null, default 0.3 |
| `families.ai_keep_document_files` | boolean, not null, default false (3c's behaviour) |
| `families.ai_keep_statement_files` | boolean, not null, default true (today's behaviour) |
| `account_statements.original_file_purged_at` | datetime, null |
| `vector_store_chunks` | renamed `vector_store_chunks_<dims>` from its column's `atttypmod`, if it exists |

### Shadow runs

- **The rate** (call 1) is `Setting.ai_shadow_rates`, per feature, read through the `Ai::Config`
  snapshot like the other `Setting` fields (§4.6).
  - The config file sets it as `shadow_rates:`, and `ai:export_config` writes it. Changing it
    bumps the config version stamp. Follow ai-pipeline.md "Adding a configuration field".
  - The super admin sets it on 7b's routes page, in the `shadow_categorize` row
    (`manages_instance_settings?`), read-only when the config isn't from the UI.
  - Its help text says "share of runs": the sample is per run (one batch), as #3660 built it.
- **Each family's switch** sits under the Categories row of the AI features page, shown when the
  instance has a `shadow_categorize` route and Categories is on.
  - "Let the instance compare a second model on this data", off by default.
  - It lists where the second model runs (the shadow route's endpoints, local or cloud), and its
    manifest is the Categories one.
  - It is the `shadow_categorize` consent key, turned on and off through 7d's
    `turn_on_ai_features!` and `withdraw_ai_consent!`. Members get 7d's email, since it's a
    background feature.
- **Results** (call 2). The family's agreement and recent disagreements move under the switch
  (`_shadow_results`, `categorization_shadow_summary`). The categorization page keeps only the
  confidence threshold.
- **The shadow route stays the operator's**, on the operator's key (§8.2): it's the operator's
  experiment, and families only consent.

### Embedding

- **A family's key** (call 3). `ai_routes_for(:embed)` applies 7c's `on_family_key` to the
  instance route when the family holds a key on its endpoint. The family can't choose another
  model: the route holds one (7b), and `embed` stays out of `customisable_features`.
- **The manifest per store** (§6). `Ai::Routes.sends_for(:embed, family:)` resolves to
  `whole_documents` for a vector store endpoint and `document_chunks` for an embedding model. A
  move between them is a manifest that grew, so 7d's `:consent_outdated` asks again.
- **Identity.** `Ai::Embeddings.identity(family)` is the endpoint, the model and whose key. Every
  copy records it in `family_documents.metadata["indexed_with"]`, with its store id and table.
  - Search reads only copies with the current identity (call 5). A query embedded by one model
    can't be compared with another's vectors, and a vector store under another key is another
    account.
  - An OpenAI store opens a new store for a new identity. Older copies keep their recorded store.
- **The Documents row**, when older copies exist, says how many, which model and where, and that
  they aren't searched. Two actions, each behind a confirm that names where documents go:
  - **Re-index here:** `IndexStoredStatementsJob`, extended to statements and kept family
    documents not on the current identity. Each old copy is deleted once its new one is indexed.
  - **Delete older copies:** a job that removes each copy from its recorded store.
  - Documents whose file wasn't kept can't be re-indexed; the row says how many.
  - The row also offers "Index N stored statements" when an `embed` route appears for a family
    with Documents on (the case 7d left here).
- **Threshold.** `ai_models.search_threshold`, set on 7b's Documents page beside the one
  embedding model, and in the config file. The adapters take it from the current model;
  `MIN_SCORE` goes.
- **Dimensions** (call 4). pgvector keeps one table per vector size, `vector_store_chunks_<dims>`,
  created when first needed. A model of another size never meets the old table, so the super
  admin's change is never refused, and older chunks stay until each family re-indexes or deletes
  them. The Documents page lists each table's size and rows. The probe's `:dimensions_mismatch`
  stays: it checks a model against its declared size.

### File retention

Two switches on the Documents row, set by a family admin (§19 7e). Neither deletes anything
already stored; each applies to files processed from then on.

- **Keep uploaded documents after indexing** (default off). On, `purge_file_if_settled` keeps
  the file, so re-indexing covers these documents.
- **Keep statement and PDF import files** (default on). Off, a statement's `original_file` is
  purged once it's indexed and its import, if any, is complete and can't be read again; then
  `original_file_purged_at` is set. With Documents off nothing is indexed, so nothing is purged.
  - `original_file_attached` allows a purged file.
  - The vault shows "file not kept" where the download was.
  - "Read again as…" is gone (`rereadable?` is false).
  - `get_document_text` already answers "The file is no longer attached."
  - The help text lists these before the switch is turned off.

### Code

| Area | Files |
|---|---|
| Shadow rate | `Setting`, `Ai::Config` (+ file, loader, export), `Ai::Shadow`, `settings/ai/routes` |
| Shadow switch and results | `settings/ai/features/_row`, a `_shadow` partial, `FeaturesController`, `Ai::Routes::SHADOW_ROWS`, `settings/ai/categorizations` (trimmed) |
| Embedding | `Family::AiSettings#ai_routes_for`, `Ai::Routes.sends_for`, `Ai::Embeddings.identity`, `Family::VectorSearchable`, `VectorStore::{Base,Openai,Pgvector}`, `IndexStoredStatementsJob`, a delete-copies job, `settings/ai/documents` |
| Retention | `FamilyDocument`, `AccountStatement`, `PdfImport#rereadable?`, `IndexAccountStatementJob`, vault views |

## User calls (@josh-sanders, 2026-12-16)

1. **The shadow rate is the instance's, per feature (option B).** A shadow run is a deliberate
   experiment by the operator, who pays for the second model. With one family its rate is
   copied; with several the rate starts at 0 and the upgrade note says so (§18). Every family
   with a rate today stays opted in.
2. **Shadow results have two audiences.** A family admin sees the household's agreement and
   disagreements under Categories. The operator sees only totals by confidence band, on 8a's
   health page (§13), never a family's transactions.
3. **A family's key runs the one embedding model.** No family embedding models: the dimensions
   and the threshold stay on `ai_models`.
4. **One pgvector table per vector size.** The alternative, refusing a model of another size
   while chunks exist, deadlocks: families can't re-index while the old model is still the route.
5. **Search reads only the current identity's copies** (closes §5.5's "not decided yet"). Keeping
   the old copies searched would need the old route recorded per family and a second query path.

## Technical calls

- `indexed_with` lives in `family_documents.metadata`, which already holds `vector_store` and
  `account_statement_id`. No new column.
- Re-indexing deletes an old copy only after its new copy is indexed, so a failed re-index loses
  nothing.
- The retention flags are columns on `families`, like its other settings, not keys in
  `ai_consents`: they aren't consent to send anything.

## Tests

- **Migration:** one family's rate is copied; several give an empty hash and keep their
  `shadow_categorize` consents; the column goes; a legacy chunks table is renamed by its size.
- **Shadow:** `Ai::Shadow.rate` reads the setting; no switch, no shadow job; one family's switch
  leaves another alone; the controller turns `shadow_categorize` on and off and emails members;
  `shadow_rates:` round-trips through the config file and export; `ai_config_fields_test`.
- **Embedding:** a family key is used for that family only; `indexed_with` is recorded; search
  skips older copies; re-indexing deletes an old copy only after its new one succeeds; deleting
  removes each copy from its recorded store; a vector-store move gives `:consent_outdated`; each
  model's threshold applies in both adapters; 384- and 1024-dimension models index into separate
  tables.
- **Retention:** keeping documents keeps the file; statement files are purged only after
  indexing and a final import; a purged statement stays valid and shows "file not kept";
  `reread` is refused; flipping a switch purges nothing.
- **System:** the AI features page (the shadow switch and results, the Documents row with older
  copies, the retention switches) and the Documents page threshold.
- **Updated:** tests that set `categorization_shadow_rate` (shadow job, categorizations
  controller, `Family::AiSettings`, the e2e categorize test, 7d's migration test) and
  `ai_documents_test`.

## Size (guide: ~1,000–3,000 new production lines)

| Part | Estimate |
|---|---|
| Shadow rate, config, migration and switch | ~350 |
| Family key, identity, manifest per store | ~250 |
| Re-index and delete, jobs and page | ~350 |
| Threshold and per-size tables | ~150 |
| Retention | ~300 |
| **New production lines** | **~1,400** |

## Compliance with the spike register and RubyLLM

| Register entry or RubyLLM note | 7e |
|---|---|
| OpenAI vector stores vs pgvector: the threshold (0.3 default) and resolving a dimensions mismatch become settings per embedding model in PR 7 | `ai_models.search_threshold`; one pgvector table per size |
| Shadow runs: the operator sets the rate and route, each family opts in; from PR 7 the rate moves to the instance and families with a rate are opted in | `Setting.ai_shadow_rates`; the Categories switch; 7d's migration kept the opt-ins |
| Shadow runs for any feature, as their own job | Unchanged; `shadow_rates` is keyed by feature |
| A changed `embed` route never moves or deletes documents silently (§5.5) | The Documents row's re-index and delete, each confirmed |
| `embed`'s `sends:` per adapter (§6) | `sends_for(:embed, family:)` |
| RubyLLM | 7e calls no new RubyLLM API; embeddings already go through the transports. No upstream change since 2.2.3 affects it |

## Known limits and follow-ups

- **Qdrant** is still a stub; the per-size tables are pgvector's.
- **The operator's agreement totals** are 8a's.
- **Shadow spend** shows as its own operation in usage; 8b's usage page groups it.
- **Copies on a deleted family key's account** can't be deleted from Sure once the key is gone;
  the row says so.
- **Translations:** English only here.
