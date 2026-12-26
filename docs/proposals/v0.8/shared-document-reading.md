# One document reading for statements and receipts

Status: planned 2026-12-03, not built. Two layers on top of the AI stack (#5748, after 4c), in
[`stack-sequencer-off-the-web-thread.md`](stack-sequencer-off-the-web-thread.md). Companion to
[`ai-plumbing-redesign.md`](ai-plumbing-redesign.md) §8 and [`pr-2e-documents.md`](pr-2e-documents.md),
which built the PDF reading this plan shares.

Code references are to `refactor/ai-plumbing` at `1cca65485`. Versions are Rails 8.1.4.1 and
ruby_llm 2.2.3.

Each decision is tagged **[product]**, meaning it changes what a user or self-hoster sees and is
@josh-sanders' call, or **[technical]**, meaning the code or a dependency forces it.

## 1. Why

PDF import reads a statement through `Ai::PdfReading`, which falls back automatically in this
order: the PDF itself, then the text layer, then page images, then OCR. Two open receipt PRs
need the same reading, and each builds its own:

| PR | Author | How it reads a receipt | What fails |
|---|---|---|---|
| #4425 Split a transaction from its receipt | bhargavmehta01 | The text layer, otherwise the whole PDF; an image as it is | A scan on a model without `documents`; a photo's EXIF, GPS included, goes to the provider |
| #5703 Scan receipts into transactions | marcinjagielnicki | Always images: a photo cleaned on upload, a PDF as its first 5 pages | No text layer and no OCR: a text-only model with an OCR route can't read anything |

`Ai::PdfReading` can't serve them as it stands:

- **It's tied to `extract_pdf`** in five places: `plan` and `route_reasons` resolve
  `:extract_pdf`, the OCR request names it (`pdf_reading.rb`, `transcribe_page`), the OCR prompt
  is looked up under it (`Ai::Transport::Compatible#ocr_through_chat`), and
  `Ai::PdfReading::Pages` declares `feature :extract_pdf` for every generation that includes it.
- **It reads only PDFs.** A photo can't be read with vision or OCR through it.
- **File handling lives inside `Ai::`.** `text_pages`, `text_layer?` and `page_count` answer
  questions about the file, not about AI.

## 2. Decisions

| | Decision | Tag |
|---|---|---|
| A | Receipts read with the same models as PDF import: `route_of: :extract_pdf`. No new route list, and receipts get OCR wherever PDF import does | [product] |
| B | Receipts run on the prompt lane, like PDF import. Since 4a the interactive lane is chat's worker pool (`ai_chat`), and OCR on a local CPU model takes about 45 s a page | [product] |
| C | Receipts keep their own consent row and need the person's own AI switch (not in `ASKED_BY_UPLOAD`) | [product] |
| D | A receipt PDF is capped at 5 pages, or whatever the feature's author prefers. The feature sets the number; statements keep "no page limit" | [product] |
| E | Receipts remember the way that last worked, as PDF import does, with the same code | [product] |
| F | Every image the reading sends is cleaned first: metadata removed (GPS included), rotated upright, resized, HEIC converted to JPEG | [product] |
| G | The `extract_receipt` key clash between #4425 and #5703 is for their authors. The plumbing adds no receipt feature | [product] |
| H | File handling that isn't AI goes in its own tool, `DocumentFile`, outside `Ai::`, moving the code there today | [product] |
| I | Both layers go on top of the AI stack, after 4c, so reviews stay in one place | [product] |
| J | Statements stay PDF only here. Photographed statements are a later feature PR of their own | [product] |
| K | Receipts run in `Ai::GenerationJob` through an adapter, so they keep the outbox, redelivery, the sweep and `ai_failed`; `ProcessPdfJob` is untouched | [technical] |

All are calls by @josh-sanders during development of PR #4440, 2026-12-03, except K.

## 3. Two layers

```mermaid
flowchart LR
  subgraph S["gh stack #5748"]
    O["outbox"] --> A4["4a"] --> B4["4b"] --> H["4c (#5784)"] --> F["DocumentFile<br/>(no AI)"] --> R["shared reading"]
  end
  H --> X["the four feature PRs"]
  R --> A["#4425 receipt splits"]
  R --> B["#5703 receipt scans"]
  R -.-> L["later: statements<br/>from photos (J)"]
```

| Layer | Branch | Worktree | Estimate | Replaces |
|---|---|---|---|---|
| DocumentFile | `feat/document-file` | `~/src/sure-document-file` | 400–600 changed lines, mostly moves | the `Pdf` namespace, and #5703's `ReceiptScan::ImageNormalizer` |
| Shared reading | `feat/ai-document-reading` | `~/src/sure-ai-reading` | 500–800 | `Ai::PdfReading`'s fixed `extract_pdf`, and each receipt PR's own reading |

**Built and open:** #6086 (DocumentFile) and #6087 (shared reading), on top of GitHub stack
#5504 above the four feature PRs (#5892 → #5896), so #6086 is based on
`fix/ai-suggestion-status-catchup`. Linking needs every PR in the stack, bottom to top:
`gh stack link --base refactor/ai-plumbing 5501 … 5896 6086 6087`.
The receipt PRs are based on the shared reading: #5703 moves to it from 4c, and #4425 merges it
in.

## 4. Layer 1: `DocumentFile`

No AI in it, so anyone who knows Rails and file handling can review it.

```mermaid
flowchart LR
  F["DocumentFile.new(data, content_type:, filename:)"] --> P["pdf? / image?<br/>page_count<br/>text_pages, text_layer?"]
  F --> PI["DocumentFile::PageImages<br/>(was Pdf::PageImages)"]
  F --> TL["DocumentFile::TextLayer<br/>(was Pdf::TextExtractor)"]
  F --> IN["DocumentFile::ImageCleaner<br/>(from #5703's ImageNormalizer)"]
```

1. **Move** `Pdf::PageImages` (the hardened `pdftoppm`, 161 lines) to `DocumentFile::PageImages`,
   and `Pdf::TextExtractor` to `DocumentFile::TextLayer`, in `app/models/document_file/`. The
   code doesn't change. About 25 references move with them: `ProcessPdfJob`,
   `AccountStatement::TextExtractor` and `MetadataDetector`, `VectorStore::Embeddable`,
   `AiHealth::Probe`, `Ai::PdfReading`, `Ai::PdfReading::Pages`, `Ai::Generation`,
   `Assistant::Function::ImportBankStatement`, and their tests.
2. **`DocumentFile`**, a small object around one file's bytes:
   - `pdf?`, `image?`, and `page_count`, which is 1 for an image;
   - `text_pages` and `text_layer?`, empty for an image (moved from `Ai::PdfReading`);
   - `page_images(pages:)`: a PDF's rendered pages, or the cleaned image;
   - `clean_image`;
   - one error class, `DocumentFile::Error`, carrying `PageImages::Error`'s codes
     (`:missing_binary`, `:too_large`, `:unreadable`, …) and `:unsupported`, for a file that's
     neither a PDF nor a photo Sure takes, or whose bytes aren't what it claims;
   - `page_images` returns `DocumentFile::Page`s (number, bytes, content type, filename), so the
     reading builds attachments without asking what kind of file it is.
3. **`DocumentFile::ImageCleaner` (F)**, ported from #5703's `ReceiptScan::ImageNormalizer` with
   credit to @marcinjagielnicki in the commit:
   - the libvips loader is checked against an allowlist before anything opens the file;
   - a 50-megapixel cap stops decompression bombs;
   - rotated upright, resized to 2,000 px at most, saved as JPEG at quality 85 with metadata
     stripped;
   - HEIC and HEIF are accepted as input.
4. **Tests.** The `Pdf::*` tests move with their classes, unchanged but for the names. New ones:
   - the cleaner strips GPS EXIF and rotates a fixture JPEG;
   - it refuses an SVG renamed `.png`, and an image over the pixel cap;
   - `DocumentFile` gives the right page count and text layer for a PDF, a scan and an image.

**Built** on `feat/document-file`: the move (`26a1ac7eb`) and `DocumentFile` with the cleaner.

**Open:** 2,000 px is #5703's choice for cloud vision models. It needs checking on a local vision
model and on the OCR models, which may read small print better at a larger size.

## 5. Layer 2: the shared reading

Statements behave exactly as today: the existing reading and import tests pass unedited, apart
from building a `DocumentFile`. `Ai::PdfReading` keeps only AI decisions: which way, which
routes, units and batches, and OCR calls.

```mermaid
flowchart LR
  subgraph Features
    PI["PdfImport / ProcessPdfJob<br/>(statements)"]
    R1["#4425 receipt splits"]
    R2["#5703 receipt scans"]
  end
  PI -->|extract / read| PR
  R1 -->|as_generation, in Ai::GenerationJob| PR
  R2 -->|as_generation, in Ai::GenerationJob| PR
  PR["Ai::PdfReading(file:, feature:)<br/>pdf → text → images → ocr"] --> N["DocumentFile<br/>pages, text layer, clean images"]
  PR --> RT["extract_pdf's routes<br/>(route_of)"]
  PR --> T["the way that last worked<br/>(Remembered)"]
```

1. **The reading takes a file and a feature.**
   `Ai::PdfReading.new(file:, family:, user:, feature: :extract_pdf, max_pages: nil)`, where
   `file` is a `DocumentFile`. Callers that pass `content:` today wrap it in a `DocumentFile`.
   - `plan` resolves the given feature. `route_reasons`, for PDF import's "Read as" menu, stays
     on `extract_pdf`: no other feature has that menu.
   - The OCR request carries the feature, so usage rows and traces name it.
   - `Ai::Transport::Compatible#ocr_through_chat` looks its prompt up under
     `Ai::Routes.source_of(request.feature)`, so a receipt uses the OCR prompt set on
     `extract_pdf`'s routes.
   - `Ai::PdfReading::Pages` stops declaring a feature. `ReadPdf` and `ExtractBankStatement`
     declare `extract_pdf` themselves.
2. **Images.** An image is a one-page document:
   - `pdf` isn't usable (`:not_a_pdf`), and neither is `text` (`:no_text_layer`);
   - `images` sends the cleaned image, which needs `vision`;
   - `ocr` transcribes it.

   `Pages#attachments` and `transcribe_page` take every page from `file.page_images(pages:)`, so
   they never ask what kind of file it is. `fits?` applies only to PDFs. A `DocumentFile` error is
   handled where `Pdf::PageImages::Error` is today: that way ends, and Auto tries the next.
3. **Page cap (D).** With `max_pages:`, `each_way` raises `Unavailable(:too_many_pages)` when
   the page count is over it, before any way is tried, so nothing is rendered or sent. A file
   that can't be opened has no count and fails as unreadable instead. The feature owns the
   number, for example a receipt generation's `MAX_PAGES = 5`. Statements pass `nil`.
4. **One shared entry point.** `#answer(generation_class, start:, cancelled:, accept: ->(_) { true }, **args)`
   runs `each_way`, builds `generation_class.new(units:, file:, family:, user:, **args)`
   on `plan_for(way)`, and returns the first `Outcome` that `accept` passes, otherwise the best one
   kept, otherwise it raises as `raise_unavailable` does. `extract` (the statement checks and
   balances) and `read` (what the document is) stay as they are, on `each_way`.
5. **Inside `Ai::GenerationJob` (K).** `#as_generation(generation_class, **options)`, its options
   going to `answer`, returns an `Ai::PdfReading::Generation`:
   - its `call(batches:, cancelled:, answered_before:, shadow:)` runs `answer` over every unit (a
     receipt is a few pages at most) and returns an `Ai::Result` with the route that answered and
     nothing remaining, so the run ends in one step;
   - it has a `feature_key` and no shadow, so `Ai::Shadow.enqueue` does nothing with it;
   - it keeps the `Outcome`, and the model Auto started from (`tuned_model`), so the requester's
     `apply_ai` can store the way and model.
6. **Remember the way that worked (E).** `PdfImport.last_passing_way` (`pdf_import.rb:104`) moves
   into a concern, `Ai::PdfReading::Remembered`:
   - `last_passing_way(model:, **scope)`, the same query on the same columns: `read_with`,
     `read_model`, and `extraction_checks` with `passed`, `settled` and `tuned_model`;
   - `remember_reading!(outcome, tuned_model:)`, which writes them, and `reading_attributes` for a
     caller that writes them with other columns (`PdfImport`).

   `PdfImport` includes it and still asks by account and model. A receipt record includes it,
   adds the three columns, and asks by its transaction's account. For a receipt, "passed" means
   `accept` returned true.
7. **Routing.** A test with a stubbed matrix row proves that a generation feature with
   `route_of: :extract_pdf` takes `extract_pdf`'s routes (`Ai::Router`, `router.rb:16`) and needs
   (`Ai::Routes.needs_for`: `{ generation:, ocr: }`), and keeps its own lane and consent row.
8. **A route entry's prompt.** An entry's `prompt` applies to every generation on its routes, so
   a feature borrowing `extract_pdf`'s routes would be read with it. `extract_pdf`'s entries name
   none today, and ReadPdf and ExtractBankStatement already share them, so receipts add no new
   case. PR 7's route tables need to keep it that way, or key a prompt by feature.
9. **Docs.** A section in `docs/llm-guides/ai-pipeline.md` on reading a document from a feature:
   the reading, `answer`, `as_generation`, `max_pages` and `Remembered`, with the diagram above.

### What a receipt PR then does

- **Matrix row:** `{ lane: :prompt, route_of: :extract_pdf, consent: :user, sends: %i[uploaded_document] }`.
  No `LegacyEnvConfig` route list. #4425 moves from `:interactive` to `:prompt`.
- **Generation:** includes `Ai::PdfReading::Pages`, declares its own feature and sets `MAX_PAGES`.
- **Requester:** `ai_generation` takes its record from the run's window
  (`window.take_matching`), or the job queues an empty step after it, and returns
  `Ai::PdfReading.new(file:, family:, user:, feature:, max_pages:).as_generation(Gen, start: Record.last_passing_way(account:, model:))`.
  `apply_ai` calls `remember_reading!(generation.outcome, tuned_model: generation.tuned_model)`.
- **#5703** reads through the shared reading and `DocumentFile`, not its own page rendering and
  normalizer. Whether it still cleans photos on upload, for storage, is its own choice.
- **The key (G):** #4425 and #5703 settle between them whether they share `extract_receipt` or
  take two keys. Feature keys are permanent once released.

## 6. Later: statements from photos (J)

After layer 2 the reading can read a photographed statement, but nothing sends it one: PDF import
accepts only `Import::ALLOWED_PDF_MIME_TYPES`, and `AccountStatement` maps only `.pdf`. Opening
the upload form, `PdfImport` and the stored statement to images is a feature PR of its own, with
its own review: what the import is called, what "Read as" offers for a photo, and whether the
balance checks hold on OCR text.

## 7. Conflicts

- **Stop a PDF import** (`ProcessPdfJob`, cancellation in `Ai::PdfReading`) and **Documents in a
  job** (`VectorStore::Embeddable` uses `Pdf::TextExtractor`) touch the same files. Whichever
  lands second resolves it; rerere is on.
- A fix lower in the stack, or on #5504, is merged up through both layers, as for the others.

## 8. The spike register

| Register row | This plan |
|---|---|
| 102 Auto: PDF, text, images, unavailable for a scan | Unchanged; an image joins as a one-page document |
| 103 Page rendering in hardened `pdftoppm`, not `ruby-vips` in process | PDFs still render in `pdftoppm`, moved unchanged. **To confirm:** `DocumentFile::ImageCleaner` decodes photos in process with libvips, behind a loader allowlist and a pixel cap, as Active Storage variants already do |
| 111 No Files API; PDFs inline | Unchanged (`fits?`, the transport's `check_attachments!`) |
| 121, 158 Local OCR in two steps; OCR route entries configurable from PR 7 | Receipts use `extract_pdf`'s OCR entries, so they get OCR wherever PDF import does |
| 144 The user switch | Receipts need `ai_enabled` (C); PDF import unchanged |
| 147 "Read as" | Statements only; receipts always use Auto |
| 148 No page limit | Statements unchanged; a receipt's cap is the feature's (D) |
| 269 `RubyLLM.ocr` is Mistral's or Cohere's | Nothing in RubyLLM cleans images or chooses a way to read a file, so both stay Sure's |

**RubyLLM since 2.2.3:** one change touches attachments, `df133a4d` "Normalize source MIME types
on attachments" (#1867, unreleased). It doesn't affect this plan: the cleaner sends an explicit
`image/jpeg`, and PDFs go as `application/pdf`.

## 9. Verification

**DocumentFile:**
- `TZ=Etc/UTC bin/rails test` stays green; the moved tests pass with only their names changed.
- `grep -rn "Pdf::PageImages\|Pdf::TextExtractor" app lib test` finds nothing.
- `app/models/ai` uses `DocumentFile` but defines no file handling.

**Shared reading:**
- `TZ=Etc/UTC bin/rails test` stays green, and the `Ai::PdfReading`, `PdfImport`,
  `ProcessPdfJob` and `ImportBankStatement` tests pass unedited, apart from building a
  `DocumentFile`.
- New tests:
  - an image read every way: vision answers; with no vision model, OCR transcribes; with
    neither, `Unavailable`;
  - every image sent has been through `DocumentFile#clean_image`;
  - `max_pages` refuses before rendering;
  - `as_generation` in `Ai::GenerationJob`, through `Ai::GenerationRun.enqueue`, ends in one step;
  - `Remembered` on `PdfImport` gives the same answers as today;
  - a stubbed `route_of: :extract_pdf` row resolves `extract_pdf`'s routes and keeps its own
    lane and consent.
- Rubocop, erb_lint, Brakeman and Biome pass.
- On the dev pod: a scanned receipt PDF and a phone photo, first on a vision model, then on a
  text model with an OCR route.
