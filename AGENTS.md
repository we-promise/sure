# Repository guidance

## Working in the repository

- Read [architecture and conventions](docs/llm-guides/architecture.md) before changing code, and the relevant [task guides](docs/llm-guides/README.md).
- Rails code lives in `app/`; keep business logic in models, concerns and POROs, with thin controllers. JavaScript is in `app/javascript/`, components in `app/components/`, assets in `app/assets/`, and configuration in `config/`.
- Minitest tests mirror `app/` under `test/`; fixtures are in `test/fixtures/`. Migrations and schema are in `db/`, scripts in `bin/`, shared libraries in `lib/`.
- Use `Current.user` and `Current.family`, never `current_user` or `current_family`. Preserve family tenancy and existing authorization boundaries.
- Prefer built-in Rails patterns and established dependencies. New dependencies need a strong technical or business reason. Keep changes focused, readable and consistent with nearby code.
- Keep comments focused on non-obvious intent, constraints, and current behavior—not implementation diaries or issue/PR history. Put that history in commits and PR descriptions. Update or remove stale comments when changing code.
- Ruby uses two-space indentation, `snake_case` methods/variables and `CamelCase` classes. JavaScript uses `lowerCamelCase` variables/functions and `PascalCase` classes; follow Biome. Keep domain logic out of ERB.
- Never commit secrets; use environment variables and `.env.local` for local configuration.
- Do not start `rails server`, touch `tmp/restart.txt`, run `rails credentials`, or automatically run migrations. Setup and database commands in the [development guide](docs/llm-guides/development.md) are for explicitly requested environment work.
- New migrations use the current Rails migration version; leave historical migration versions intact.

## Tests and pull requests

- Use Minitest and fixtures for behavioral tests, with Mocha and VCR where needed. RSpec/rswag is for OpenAPI documentation only. Follow the [testing guide](docs/llm-guides/testing.md).
- Run `bin/rails test` and ensure it is green before pushing. Before opening a PR, run **all** checks in the [pre-PR checklist](docs/llm-guides/development.md#before-opening-a-pull-request): full Rails tests, applicable system tests, Ruby and ERB lint, Biome and Brakeman. Only create the PR when all required checks pass.
- Commits use imperative subjects of at most 72 characters, with rationale and issue references where relevant. Target `main` with small, cohesive changes.
- PRs explain the problem, resulting behavior and validation; link issues and include screenshots for UI changes and migration notes when applicable. Ensure CI passes and the branch is up to date before requesting review; see [CONTRIBUTING.md](CONTRIBUTING.md).

## UI changes

When touching ERB, view components or CSS, follow the [design system guide](docs/llm-guides/design-system.md):

- Use functional tokens from `app/assets/tailwind/sure-design-system.css`, such as `bg-container`, `text-primary`, `border-primary`, `bg-warning/10` and `text-destructive`. No raw Tailwind palette classes or hex literals.
- Check `app/components/DS/` first for alerts, badges, buttons, disclosures, dialogs and inputs. Use existing `DS::*` primitives.
- If the same hand-built shape appears at least twice in a diff with no DS equivalent, propose a new `DS::*` primitive before the second copy lands.
- Use the `icon` helper, never `lucide_icon` directly; no raw SVG outside DS primitives. Use `t()` for user-facing strings and scale tokens instead of arbitrary pixel values when a scale token fits.
- Adding styles to `app/assets/tailwind/sure-design-system.css` or `app/assets/tailwind/application.css` requires explicit permission.
- Reviewers escalate DS reuse and repeated-shape violations to close/rewrite; token and icon/SVG/localization/scale violations are request-changes.

## API changes

Adding or modifying `app/controllers/api/v1/` endpoints requires Minitest behavioral coverage and corresponding **documentation-only** rswag specs in `spec/requests/api/v1/`. Reusable schemas belong in `spec/swagger_helper.rb`; regenerate `docs/api/openapi.yaml` with `RAILS_ENV=test bundle exec rake rswag:specs:swaggerize` after changes.

**Post-commit API consistency:** after every API endpoint commit, follow the [API checklist](docs/llm-guides/api-endpoint-consistency.md): Minitest coverage, no behavioral assertions in rswag, and the shared `X-Api-Key` authentication pattern in those tests/specs.

## Provider and feature work

- Read [provider sync guidance](docs/llm-guides/providers.md) when changing imports, pending transactions, FX metadata or diagnostics. Use `DebugLogEntry.capture(...)` for support-relevant failures and partial responses, with provider/source metadata and family/account-provider context where available.
- For securities providers, follow [adding a securities provider](docs/llm-guides/adding-a-securities-provider.md).
- For AI transports, AI HTTP clients, AI usage rows or tracing, follow the [AI pipeline guide](docs/llm-guides/ai-pipeline.md).
- For feature rollout, follow [preview-feature gating](docs/llm-guides/gating-a-preview-feature.md); for goals, read the [Goals guide](docs/llm-guides/goals.md).

## Sure and Zakat

Sure is a Rails 8.1 web application. PostgreSQL stores the financial ledger and
saved reports. Redis and Sidekiq handle background work, including balance
synchronization. Hotwire, Stimulus, ERB and ViewComponent render the web UI.
[Architecture and conventions](docs/llm-guides/architecture.md) describes how
the ledger, accounts, permissions and imports fit together. [Design](design.md)
covers the shared visual system and how the Zakat screens use it.

| Where | Responsibility |
| --- | --- |
| [Routes](config/routes.rb), [Reports index](app/views/reports/index.html.erb), [Zakat controller](app/controllers/zakat_reviews_controller.rb) | Expose **Reports → Zakat** through the existing per-user Preview Features gate. Validate the request and serve private, uncached pages. |
| [Review](app/models/zakat_review.rb), [migration](db/migrate/20261204120000_create_zakat_reviews.rb) | Store assessment date, report currency, method version, the user's inputs and the original estimate. Resolve included accounts through the viewer's current access. |
| [Report](app/models/zakat_review/report.rb), [Transfers](app/models/zakat_review/transfers.rb) | Read dated balances and exchange rates, review recorded transfers, validate facts and detect relevant balance-history changes. |
| [Calculation](app/models/zakat_review/calculation.rb) | Compute the thresholds, per-section amounts and total with exact decimal arithmetic. Keep these rules in Ruby. |
| [Views](app/views/zakat_reviews/), [Arabic and English strings](config/locales/views/zakat_reviews/) | Collect assessment inputs and show missing information, the breakdown, changes and the sources. |
| [Model tests](test/models/zakat_review/), [request tests](test/controllers/zakat_reviews_controller_test.rb), [rules and demo](docs/zakat.md) | Cover the supported behavior and explain the adopted rulings and limits. |

### Requirements and workflow for Zakat changes

1. Start with the expected user outcome and reproduce it with a dated example.
   Inspect the existing code, data, migration and tests before choosing where to
   change behavior. Reuse the app's balance and sync machinery.
2. Use the Jordan General Iftaa Department sources and the documented Shafi‘i
   method in [the Zakat rules](docs/zakat.md). If a new case has competing
   rulings or the data cannot establish the outcome, identify the missing fact or
   the rule that needs review. When changing a calculation rule, update the
   rule documentation, bilingual explanation and tests together. Preserve the
   meaning of estimates saved under earlier method versions.
3. Use dated balances and dated exchange rates. Require the user to confirm
   ownership and hawl. Treat missing inputs, incomplete synchronization and
   ambiguous transfers as review states. Show a zero amount only when the
   available facts support it. Count a proven transfer between included cash
   accounts once and keep paid transfer fees as expenses.
4. Keep reviews private to the current user. Recheck access to every included
   account when a saved review is opened or copied. Retain the saved estimate
   when earlier records change and make a revised estimate visibly provisional
   until the user confirms the facts again. Keep calculation and review
   persistence separate from actual Zakat payments.
5. Use focused tests for thresholds, missing data, dated edits or imports,
   ownership, revoked access and transfers around the assessment date.
   For a shared component or layout change, check its other callers and verify
   the Arabic RTL and English LTR flows on narrow and wide screens. Follow the
   repository's verification checklist before pushing or opening a PR.
6. Report what actually ran. Isolated Ruby or browser previews help verify
   logic and presentation. A full-app result requires the branch's Rails
   application, PostgreSQL schema and background worker.
