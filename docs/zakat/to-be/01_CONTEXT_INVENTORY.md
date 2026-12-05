# 01 — Shared planning context and review index

Prepared 2026-12-05 (Asia/Hebron). **Conditional proposal; implementation is not authorized.** Only Hanafi-only methodology is confirmed. The supplied requirements govern scope; the current source governs Sure mechanics; religious research supports proposals, not approvals. No external religious sources or submission portal were independently revalidated.

## Inputs read

All paths below are relative to `docs/zakat/`. Originals were preserved. Read `as-is/BASELINE.md` and `as-is/DISCOVERY_SUMMARY.md` first, then reused their evidence and the traceability index for focused source checks.

| Input | Provenance / use |
| --- | --- |
| `CODEX_01_PLANNING_PROMPT.md` | Required outputs and planning-only boundary |
| `requirements/ZAKAT_FEATURE_REQUIREMENTS.md` | Complete candidate FR/NFR, AC-01–09 and R01–R12, including appendix |
| `as-is/BASELINE.md` | Pinned identity and evidence limits |
| `as-is/DISCOVERY_SUMMARY.md` | Findings and stakeholder gaps |
| `as-is/ARCHITECTURE.md` | Rails, auth, tenant, API and jobs |
| `as-is/PROJECT_STRUCTURE.md` | Native locations and runtime pins |
| `as-is/DATABASE_SCHEMA.md` | UUIDs, decimal components and source relationships |
| `as-is/BUSINESS_LOGIC.md` | Signs, anchors, FX, reports and liabilities |
| `as-is/DATA_FLOW.md` | Actual writes/import/sync/materialization |
| `as-is/EXISTING_AI.md` | Shared assistant/MCP exposure boundary |
| `as-is/UI_COMPONENTS.md` | DS, Hotwire, localization, navigation |
| `as-is/REUSABLE_SERVICES.md` | Candidate interfaces and unsafe fallbacks |
| `as-is/INTEGRATION_POINTS.md` | Additive integration seams |
| `as-is/TESTING_BASELINE.md` | Test declarations; explicitly no runtime proof |
| `as-is/RISKS_AND_UNKNOWNS.md` | Financial, privacy and policy risks |
| `as-is/_discovery/assumptions-register.md` | A-01–A-10; D-01–D-03 |
| `as-is/_discovery/discovery-state.md` | Code-only scope and resume state |
| `as-is/_discovery/recon-manifest.md` | Coverage boundaries |
| `as-is/_discovery/traceability-index.md` | C-001–C-118 source paths/lines |
| `research/zakat_hanafi_en.md` | All ten topics, additional rules, URLs and limitations |
| `research/stage_1_product_user_flow_zakat.md` | Arabic/English product handoff and unverified UI observations |
| `research/# Partner 3 — Stage 1 Research Outp.txt` | Reported Docker boot and 8,425 synthetic records; not suite evidence |
| `planning/zakat_hanafi_rules_for_codex.md` | Earlier candidate executable rules |
| `planning/stage_2_zakat_feature_plan.md` | Earlier candidate streams and demo |

Also read root [AGENTS.md](../../../AGENTS.md), architecture, development, testing, UI, design-system and preview-gating guides, README, CONTRIBUTING, local skill files and TDD's `writing-good-tests.md`. No nested AGENTS.md was found by repository inventory.

## Skill and evidence availability

| Required / useful item | Verified state | Consequence |
| --- | --- | --- |
| `regression-guard` | Installed and discoverable at [.agents/skills/regression-guard/SKILL.md](../../../.agents/skills/regression-guard/SKILL.md); read from disk | Used for baseline, task gates and preservation audit |
| `test-driven-development` | Installed and discoverable at [.agents/skills/test-driven-development/SKILL.md](../../../.agents/skills/test-driven-development/SKILL.md); read with reference | Implementation must record RED → GREEN → REFACTOR; no TDD cycle is claimed during planning |
| `codebase-discovery` | Not in session catalog or repository skill directories; filename search of user Codex skills, user `.agents/skills` when present, and installed plugin cache found no matching skill | Cannot execute or claim skill compliance. Reused all 17 completed outputs instead; mandatory skill-installation requirement remains unmet |
| Spec Kit / specification-planning skill | No compatible installed skill found in those locations or catalog | Used planning prompt's explicit manual Markdown fallback; installed artifact templates are not specification skills |
| `TESTING_DISCOVERY.md` | Not found by repository filename inventory | Command detail in Regression Guard is supplied context, rechecked against current files |
| `TESTING_BASELINE.md` | Present in AS-IS; code-only | Preserve and supplement, do not turn into an invented green baseline |
| Prior `REGRESSION_BASELINE.md` | Not found | New report [REGRESSION_BASELINE.md](REGRESSION_BASELINE.md) records actual failures and unexecuted scopes |
| Approved team base / policies | Discovery reference exists; explicit team baseline approval absent | Same HEAD is a candidate base, not an approved execution baseline |

No skills/dependencies were installed and no agent/configuration files changed. The missing discovery skill does not prevent conditional document preparation using completed reports; it prevents claiming all mandatory prerequisites are satisfied. Team must supply/discover it or explicitly accept reuse as satisfying this planning requirement before implementation.

## Conflicts resolved only for planning precedence

- Earlier drafts say discovery is pending; all 17 reports now exist. They also place some recalculation in P1: unified FR-08 makes historical add/edit/delete/import recalculation **P0**.
- Discovery reports no tests executed. Regression Guard's historical note reports Node 323/323 from another discovery context, without a local raw log. Neither proves current health. Current Windows run: 305 pass / 18 fail; Rails not run. See the baseline report.
- D-01–D-03 are genuine documentation qualifications confirmed against source, not changes requested to finance/AI code. See [02](02_BASELINE_DRIFT.md).
- Product draft uses “Cash” as a type; source delegated type is `Depository`. Current holdings, report inclusion and demo startup cannot prove as-of values, religious ownership or test health.
- Old relative research filenames in previous drafts resolve from the old handoff context, not their present `planning/` folder. Canonical inputs are the explicit paths above; originals remain intact. No missing required research/discovery file was found.

The AS-IS link audit resolved **1,321 local Markdown links**, including cited line-bound checks, with **zero missing targets or out-of-bounds citations**. This does not independently prove every linked claim; focused semantic verification is recorded in02/04. Additional current-source checks identified inherited AutoSync/usage callbacks and incomplete Zakat input-log filtering; see10 and SEC-01. These were not repaired during planning.

## Deliverables and approval order

1. [02 Drift](02_BASELINE_DRIFT.md), [03 Existing behavior](03_EXISTING_FUNCTIONALITY.md), [04 Reuse](04_REUSE_MAP.md), [05 Gaps](05_FEATURE_GAPS.md).
2. [DECISIONS](DECISIONS.md): domain/product/privacy choices and approval record.
3. [06 Architecture](06_ARCHITECTURE.md), [DATA_CONTRACT](DATA_CONTRACT.md), [07 Mapping](07_ASSET_DATA_MAPPING.md), [08 Database](08_DATABASE_PLAN.md), [10 Security](10_SECURITY_PRIVACY.md).
4. [09 Exclusive ownership](09_FILE_OWNERSHIP.md), [12 Tasks](12_IMPLEMENTATION_PLAN.md), [13 Verification](13_TEST_REGRESSION_PLAN.md), [14 Acceptance](14_ACCEPTANCE_TRACEABILITY.md), [Regression baseline](REGRESSION_BASELINE.md).

The numbered output 11 is `DECISIONS.md` as requested; output 12 includes `DATA_CONTRACT.md`. There are 14 explicit numbered outputs plus contract and baseline reports. All are proposals. STOP for team approval of requirements/scope, policies, contract, persistence/lifecycle and ownership, with runtime baseline deficiencies still visible.

Final document checks:16 Markdown files;136 local TO-BE links resolved with zero missing targets/out-of-bounds lines; code fences and Markdown table column counts checked. All27 collected original-input/skill/pre-existing CSS fingerprints matched; HEAD and staged/application/test/migration/config diffs unchanged. No feature implementation or Git write action occurred. These document checks are not runtime regression verification.


## Preserved input fingerprints

SHA-256 values captured before TO-BE generation and rechecked afterward; paths relative to repository root. This table protects untracked supplied inputs as well as the pre-existing CSS bytes.

| Path | SHA-256 |
| --- | --- |
| `docs/zakat/as-is/ARCHITECTURE.md` | `071044443460e400ba0b48393c1f2eccd3e3368cdd01d684b1c4f83a60b6e753` |
| `docs/zakat/as-is/BASELINE.md` | `d995e26cc2ced9bca3b4c16a30e25caed640d7714e30d9620df2f11e1faec38e` |
| `docs/zakat/as-is/BUSINESS_LOGIC.md` | `10bc911d33a953ad658c139386f27524b5e974d5416e8783f06987a99aba6caa` |
| `docs/zakat/as-is/DATABASE_SCHEMA.md` | `172e644359433ff4911110073659377ae4159db512f40f2bf39f1e71067fc2f5` |
| `docs/zakat/as-is/DATA_FLOW.md` | `ab6db8b27f8573253fd7fe1a076b9d5f868ee56e940d9d50d2b2b6fa73ca4d6b` |
| `docs/zakat/as-is/DISCOVERY_SUMMARY.md` | `b26f06721fa99a7df736dd653c8fe2a5f41d9ef2b95e5b07bec06f214f5fa972` |
| `docs/zakat/as-is/EXISTING_AI.md` | `39577ea0d723bb7148506828ebd189429b05b473ed7f67c1461d56a03eac9a50` |
| `docs/zakat/as-is/INTEGRATION_POINTS.md` | `e182c7fbf3e82ba5d88c57a08fde3a33c07936d558b2c025f0ff369a0913e69d` |
| `docs/zakat/as-is/PROJECT_STRUCTURE.md` | `71be796b08d33a341c74bc095aae46a837d4c840a0478ec75a4f93c16458a9b9` |
| `docs/zakat/as-is/REUSABLE_SERVICES.md` | `edaf6432c705512d2f8c658eadb770106859fc5584fde3def198bb2c2fb45f60` |
| `docs/zakat/as-is/RISKS_AND_UNKNOWNS.md` | `63bed13b3d012e580b086d0b1ba43cbc64928aa59cd2d9e14c2aefc8b5ca1b25` |
| `docs/zakat/as-is/TESTING_BASELINE.md` | `8f6bbf8e60a0b20578ead18ed67e787e77233be29ae48c84d548aa3b4a218f68` |
| `docs/zakat/as-is/UI_COMPONENTS.md` | `e4175b00c7c9d9fe13ac5b20df20a0dccfbc3b1cc209540eacef4e50026ae199` |
| `docs/zakat/as-is/_discovery/assumptions-register.md` | `083177c972a5f705a5f51bb9ef72f83c045a3c14ed46dc1b79e9c662e06606fa` |
| `docs/zakat/as-is/_discovery/discovery-state.md` | `551f431e1e13a2685ccd04542db1694d4675cb9f6f5bd0c270be0a59c7768414` |
| `docs/zakat/as-is/_discovery/recon-manifest.md` | `b570edc3fb2901fe3f85540c0c1abaa840b8f01817f39855df8cbe656c594a66` |
| `docs/zakat/as-is/_discovery/traceability-index.md` | `ecb5e295359b4b5aa2ae55799abc704e6c58741fb242a08a86550dcafba88922` |
| `docs/zakat/research/# Partner 3 — Stage 1 Research Outp.txt` | `53c07f81ea87cc4cad64a7051f7cdebdbd2f203a6bceecd744592f3ffeedf61e` |
| `docs/zakat/research/stage_1_product_user_flow_zakat.md` | `659f7c68375fb5822da8370a144f49078800325faf871b90480343ae5d435a66` |
| `docs/zakat/research/zakat_hanafi_en.md` | `7803ca231a5077db6da8d5fce42ab6beb76d59c217d71c2827ed1342a81b0681` |
| `docs/zakat/planning/stage_2_zakat_feature_plan.md` | `d129a006df1cf1cebb6345b6d14c351b562c2451281e92d12c62c2fc839be22b` |
| `docs/zakat/planning/zakat_hanafi_rules_for_codex.md` | `7e7d74c2597c3707f4bcc52aaf5d4a6aaf028fb0906bc9ff730b8906060b4556` |
| `docs/zakat/requirements/ZAKAT_FEATURE_REQUIREMENTS.md` | `1b78bc9b0706eef0821fd2c6a233fceaaf24727f30bde640ae86b5f474b1243d` |
| `docs/zakat/CODEX_01_PLANNING_PROMPT.md` | `5058d1ceda4a69ec2f1dcfd188acf2720d1af3152c5866590a717dcdab9434ea` |
| `.agents/skills/regression-guard/SKILL.md` | `5b3a501690aa686f1ce3a4fdd4f5802719499fb507ea0b0566be6a44d79756b7` |
| `.agents/skills/test-driven-development/SKILL.md` | `64b03fce4aee5a97a93160cea8111f3ba13a17b7c001db4bd5836d67fd10705d` |
| `app/assets/tailwind/sure-design-system/_generated.css` | `192abab321636726dd930023c4e173c9d00d803de44e98bde25ef6dca3a95aab` |

