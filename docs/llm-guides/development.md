# Development and verification

## Environment and commands

Use the Ruby version in [`.ruby-version`](../../.ruby-version) and dependencies in
[`Gemfile`](../../Gemfile) / [`package.json`](../../package.json).
[CONTRIBUTING.md](../../CONTRIBUTING.md) describes local and devcontainer setup.
Start environment configuration from [`.env.local.example`](../../.env.local.example)
and [`.env.test.example`](../../.env.test.example); never commit secrets or local credentials.

These are command references, not permission to start servers, restart the app,
edit credentials or automatically migrate a database. Run setup/database operations
only when that environment work has been explicitly requested. In particular,
`bin/setup` prepares the database and restarts the app; it is not a read-only check.

| Task | Command |
| --- | --- |
| Initial setup | `cp .env.local.example .env.local` (only if the file does not exist), then `bin/setup` |
| Development processes | `bin/dev` (Rails, Sidekiq, Tailwind watcher) |
| Rails console | `bin/rails console` |
| Database preparation / migration | `bin/rails db:prepare` / `bin/rails db:migrate` |
| Database rollback / seed | `bin/rails db:rollback` / `bin/rails db:seed` |
| Full behavioral suite | `bin/rails test` |
| One file / test at a line | `bin/rails test test/models/account_test.rb` / `bin/rails test test/models/account_test.rb:42` |
| Reset test database and test | `bin/rails test:db` (database-changing task) |
| System tests | `DISABLE_PARALLELIZATION=true bin/rails test:system` |
| Ruby lint | `bin/rubocop` |
| Safe Ruby autocorrection | `bin/rubocop -a` (`-A` also enables unsafe corrections) |
| JavaScript/TypeScript lint / fix | `npm run lint` / `npm run lint:fix` |
| Biome formatting check / fix | `npm run format:check` / `npm run format` |
| Security analysis | `bin/brakeman --no-pager` |
| Ruby dependency audit | `bundle exec bundler-audit check --update` |

Lookbook is mounted at `/design-system` outside production; see
[`config/routes.rb`](../../config/routes.rb). Letter Opener supports development
email previews. Use Docker/devcontainers where useful for consistent environments.

## Focused checks while working

While a task is in progress, run only the tests for what you changed. The full
suite takes longer than an agent session usually allows, so running it after every
edit means the work often stops before it is finished.

- Run the test files you added or edited, the test files mirroring each changed
  `app/` file, and test files that `grep` shows call the changed method, class or
  `lib/`/`config/` code, in one foreground command:
  `bin/rails test test/models/foo_test.rb test/controllers/foo_controller_test.rb`.
  `bin/rails test` runs Minitest files only. Run any rswag spec you edited, or
  that grep selects, with `bundle exec rspec spec/requests/api/v1/foo_spec.rb`.
- Do not run the bare `bin/rails test` or a whole directory such as
  `bin/rails test test/models` during the task, and do not sleep or poll on a
  background test run.
- Lint only the files you changed: `bin/rubocop <files>`,
  `bundle exec erb_lint <files>`.

Focused checks replace the full suite only during the task. They never replace the
pre-PR checks below.

## Before opening a pull request

Run these checks locally before **every** PR. All required checks must pass before
PR creation; the full suite is also required to be green before pushing.

1. `bin/rails test` — the full Minitest suite is always required.
2. `DISABLE_PARALLELIZATION=true bin/rails test:system` — required when system tests
   are applicable to the change; keep system-test additions focused on critical flows.
3. `bin/rubocop -f github -a` — Ruby lint with safe autocorrection.
4. `bundle exec erb_lint ./app/**/*.erb -a` — ERB lint with autocorrection.
5. `npm run lint` — keep Biome clean. Use `npm run format:check` for formatting
   changes and `npm run format` when corrections are needed.
6. `bin/brakeman --no-pager` — security analysis for every PR.

Inspect autocorrections before committing; keep the diff focused. Record checks
and any failures accurately. [Focused checks](#focused-checks-while-working) are
for the task in progress and do not replace the required full pre-PR suite.

The Ruby CI security job also runs `bundle exec bundler-audit check --update`.
Unlike Brakeman (application-code analysis), this checks locked gem versions
against ruby-advisory-db, refreshing the database on each run. Advisory matches
and database-update failures fail the job. Fix affected dependencies rather than
adding blanket ignores; a version match still needs application-specific triage.

CI has its own executable definition in [`.github/workflows/ci.yml`](../../.github/workflows/ci.yml)
and callers. Its unit and system jobs are separate; CI runs system tests even though
the local checklist makes them conditional on applicability. Local ERB lint is an
existing additional requirement. Passing local checks does not replace the
[contributor requirement](../../CONTRIBUTING.md#making-a-pull-request) for green
GitHub checks and an up-to-date branch before requesting review.

## System tests in a devcontainer

The [devcontainer configuration](../../.devcontainer/docker-compose.yml) includes
Selenium Chromium and sets `SELENIUM_REMOTE_URL`; no local Chrome is needed there.
Run `DISABLE_PARALLELIZATION=true bin/rails test:system`. The browser runs
headless, as in CI. To watch it, add `E2E_BROWSER=chrome` and open
`http://localhost:7900` or `http://localhost:4444` (development password: `secret`).
Keep such a run serial: headed sessions share the node's display, and one session's
window interrupts hovers in another.
