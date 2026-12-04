# Sure Zakat handoff

The Windows test runs were stopped at the user's request. The branch has not been pushed. The user chose to wait for the full Rails suite to pass before pushing and then asked to stop and move to a new chat.

## Branch and preview

- Local branch `codex/zakat-metal-quotes` is at `a8d63f7934ea791ba7a1ff57e79835eeff110402`. Its two commits add live gold and silver buying quotes and simplify the display.
- Publish to `origin` at `https://github.com/AustilityNeura/sure.git` after verification. A dry-run push succeeded. No real push or PR was made.
- The existing Windows preview was on [port 3001](http://localhost:3001/zakat_reviews/new?locale=ar). Its last verified build shows two prices with reduced display precision and puts quote and conversion details in the saved report.

## Verification

- All 18 focused Zakat tests passed with 88 assertions. Arabic at 390 px and English at 1200 px were checked in Chromium. Both showed two live prices without horizontal overflow, and a historical date opened manual entry.
- The full suite did not complete. Native Windows has fixture and test-runner differences. The three PDF upload failures reproduced on `main` and passed after the isolated runner used binary fixture uploads. The release-note workflow tests passed on `main` after reading the output as UTF-8 bytes to preserve CRLF. A PDF extraction fixture also requires checkout with `core.autocrlf=false` to preserve its byte offsets.
- The full suite was split over three temporary checkouts that together cover the same 1,319 test files as the CI file selection. The first two had no reported failures when stopped. The third reported AI configuration and encryption checks that need another run. A scoped run on `main` verified that loading `Setting` before supplying a fake OpenAI test key avoids the AI-default conflict. The encryption checks still need a real throwaway test secret in place of `SECRET_KEY_BASE_DUMMY` and a Ruby interpreter prefix for the test that starts `bin/rails` as a subprocess on Windows. Those fixes were identified but not applied.
- The Windows test adjustments were confined to temporary test copies. The committed branch contains only the Zakat feature changes.

## Where to resume

The temporary working directory is `C:/Users/UnclePC/.codex/visualizations/2026/12/04/01a24123-670f-7763-a611-d2b403fb9169`. It contains `sure-metal-shard-1` through `sure-metal-shard-3`, the corresponding `sure-metal-shard-*.log` and file lists, and `zakat-push-test-env.ps1`. The same directory holds the `main` comparison logs. Use the isolated test databases and Redis indexes already set up for the test batches. After the required verification succeeds, push only `codex/zakat-metal-quotes` to `origin` and confirm the remote commit.
