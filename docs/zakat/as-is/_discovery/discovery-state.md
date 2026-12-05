# Discovery state

> **Last updated:** 2026-12-05  
> **Purpose:** Local resume state for the FTS Hackathon AS-IS review.

- Mode is code-only. The request named no stakeholder for an interview and asked to stop after discovery.
- Output root is `docs/zakat/as-is/`, specified by the user. The destination was initially unoccupied. The repo search found no prior discovery state outside the skill templates and no general-purpose docs-site generator for this location. The existing API documentation has its own rswag surface. A main-branch workflow in the upstream repository calls an external Mintlify agent. The workflow does not establish automatic ingestion of this directory. [.github/workflows/update-docs.yml lines 3-29](../../../../.github/workflows/update-docs.yml#L3-L29).
- Inputs were Git, PowerShell, ripgrep, declared manifests, Ruby source, schema, test source and three isolated source scouts. There was no runtime or LSP inspection. Ruby and Bundler were not on the initial shell PATH.
- Exclusions are secrets, credentials, real financial data, generated or vendored material, and runtime operations. No drift option applied on this first run.
- The prescribed file list controls synthesis. [BASELINE.md](../BASELINE.md) serves as the discovery entry point.
- No existing README, application code, database, agent file or Git ignore rule was changed. All discovery work remains local and uncommitted.

## Existing documentation reviewed against source

| Area | Documentation assertion sampled | Disposition |
| --- | --- | --- |
| Rails UI and account access | The architecture guide describes Hotwire and family/owner sharing. | Matched the Gemfile, routes and account scopes. See [architecture](../ARCHITECTURE.md). |
| Finance | The architecture guide describes transfer and budget classifications, signs and dated FX. | Mechanics are tracked in [business logic](../BUSINESS_LOGIC.md). See D-01 and D-02. |
| AI | The AI guide introduces the RubyLLM route and describes a chat exception. | See D-03 for the scope correction and [AI baseline](../EXISTING_AI.md). |
| Tests | The testing guide describes Minitest for behavior, Mocha and VCR, and documentation-oriented rswag. | Matched test infrastructure and representative tests. See [testing baseline](../TESTING_BASELINE.md). |

## Resume

Source recon and documentation synthesis were scoped to the feature-adjacent paths in the [manifest](recon-manifest.md). No interview took place. If discovery resumes with stakeholders, check Git drift first and work through A-01 to A-06 with the applicable owners, then validate A-07 as a product-scope hypothesis. See the [register](assumptions-register.md).
