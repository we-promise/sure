# Zakat Feature Specification

## 1. Project Overview

Integrate an intelligent, transparent, and automated Zakat calculation system into Sure using the user's existing financial records.

The system will follow the Shafi'i school of Islamic jurisprudence and use the Palestinian Dar al-Ifta as the default authority for Nisab.

## 2. Project Objectives

- Automate Zakat calculations using Sure financial data.
- Determine Zakat eligibility based on Nisab and Hawl.
- Provide transparent and explainable calculations.
- Automatically update calculations when financial data changes.
- Identify incomplete or missing financial information.
- Preserve existing Sure functionality.

## 3. Core Features

### 3.1 Zakat Calculation Engine

- Calculate total Zakatable wealth.
- Classify eligible and exempt assets.
- Apply the 2.5% Zakat rate to eligible monetary wealth when the applicable conditions are satisfied.
- Distinguish between estimated Zakat and currently due Zakat.
- Support calculations for a selected date.

### 3.2 Nisab Management

- Use official Nisab values published by the Palestinian Dar al-Ifta.
- Use the equivalent of 85 grams of pure gold as the underlying Nisab standard.
- Store historical Nisab records, including:
  - Amount.
  - Currency.
  - Effective date.
  - Source URL.
- Use the appropriate historical Nisab for each calculation date.
- Never substitute today's Nisab for missing historical values.
- Support additional Nisab authorities in future versions.

### 3.3 Hawl Tracking

- Track Hawl using the Islamic lunar calendar.
- Identify when eligible monetary wealth reaches Nisab.
- Track whether eligible monetary wealth remains at or above Nisab.
- Identify interruptions in Hawl.
- Restart the applicable Hawl when wealth falls below Nisab and subsequently reaches it again.
- Determine the expected Zakat due date.
- Recalculate historical Hawl when financial records change.

Rules for independently acquired wealth and other special cases must be verified and documented before implementation.

### 3.4 Smart Asset Classification

Classify assets based on their type, ownership, and purpose.

**Potentially Zakatable Assets:**

- Cash.
- Bank accounts.
- Savings accounts.
- Gold held for savings or investment.
- Trade inventory, subject to verified rules.

**Generally Exempt Assets:**

- Primary residence.
- Personal vehicles.
- Personal belongings.
- Assets held exclusively for personal use.

**Assets Requiring Additional Information or Verified Rules:**

- Gold jewelry.
- Investments.
- Cryptocurrency.
- Loans and receivables.
- Liabilities.
- Rental properties.
- Real estate held for investment or resale.

Unknown assets must be marked as unresolved rather than automatically included or excluded.

### 3.5 Gold Management

Store the following information when available:

- Weight in grams.
- Karat.
- Acquisition date.
- Ownership purpose.
- Valuation.
- Valuation date.

Gold classification and calculation must follow verified Shafi'i jurisprudential rules.

### 3.6 Automatic Recalculation

Recalculate affected Zakat results when a user:

- Adds a transaction.
- Edits a transaction.
- Deletes a transaction.
- Imports financial records.
- Updates an asset.
- Changes historical financial data.

Internal transfers between the user's own accounts must not cause double counting.

### 3.7 Explainable Zakat

Every calculation should explain:

- Which assets were included and why.
- Which assets were excluded and why.
- Total eligible wealth.
- Applied Nisab and its source.
- Applicable Hawl status.
- Applied Zakat rate.
- Calculation result.
- Missing or unresolved information.

### 3.8 Data Completeness

Detect and report:

- Missing transaction history.
- Unknown asset purposes.
- Missing historical Nisab values.
- Missing currency exchange rates.
- Missing acquisition dates.
- Missing asset valuations.

Incomplete data must be clearly communicated to the user.

Unknown values must never be silently treated as zero.

### 3.9 Zakat Change Tracker

Track meaningful changes between calculations.

Display:

- Previous estimate.
- Updated estimate.
- Difference.
- Reason for the change.

Example:

Estimated Zakat increased from 1,000 ILS to 1,500 ILS following an increase in eligible wealth.

## 4. Currency Handling

- Initially prioritize cash and bank balances in ILS.
- Reuse Sure's existing currency conversion mechanisms where appropriate.
- Support multiple currencies when reliable exchange rates are available.
- Use date-appropriate exchange rates for historical calculations.
- Report missing exchange rates instead of inventing values.
- Use decimal arithmetic for financial calculations.
- Ensure all monetary values include their associated currency.

## 5. Zakat Dashboard

The dashboard should display:

- Total eligible wealth.
- Current Nisab.
- Estimated Zakat.
- Currently due Zakat.
- Hawl status and progress.
- Expected due date.
- Included assets.
- Excluded assets.
- Unresolved assets.
- Missing information.
- Calculation explanation.
- Recent Zakat changes.

### Optional Enhancements

- Monthly Zakat breakdown.
- Zakat reminders.
- Historical charts.
- What-if simulator.

The frontend must display backend results rather than independently calculate Zakat.

## 6. Shared Data Contract

The following proposed data contract defines how the calculation engine, backend, and frontend communicate.

| Field | Description |
|---|---|
| as_of | Calculation date |
| currency | Calculation currency |
| eligible_total | Total eligible wealth |
| estimated_zakat | Estimated Zakat |
| due_now | Currently due Zakat amount |
| nisab | Amount, currency, source and effective date |
| hawl_start | Applicable Hawl start date |
| due_date | Expected due date |
| hawl_status | Current Hawl status |
| included | Included assets and reasons |
| excluded | Excluded assets and reasons |
| unresolved | Unclassified assets |
| missing_data | Missing information |
| previous_estimate | Previous Zakat estimate |
| change_reason | Explanation of calculation changes |

### Proposed Hawl Statuses

- below_nisab
- in_progress
- completed
- interrupted
- insufficient_data

### Data Contract Rules

- All team members must use consistent field names.
- Unknown values must be represented explicitly.
- Missing information must not be treated as zero.
- The frontend must consume the backend calculation result.
- The calculation engine must remain independent of the user interface.
- Changes to the shared contract must be coordinated between team members.

The exact implementation structure must be agreed upon after inspecting Sure's existing architecture.

## 7. Team Responsibilities

### 7.1 Carmel — Zakat Calculation Engine

Branch: `carmel`

Responsibilities:

- Research and document Shafi'i jurisprudential rules.
- Implement Nisab calculation and management.
- Implement smart asset classification.
- Implement Zakat calculation logic.
- Implement Explainable Zakat.
- Handle calculation edge cases.
- Define calculation inputs and outputs.
- Write calculation engine unit tests.
- Coordinate calculation engine integration with Dana.

### 7.2 Dana — Backend & Hawl Tracking

Branch: `feat/zakat`

Responsibilities:

- Integrate with Sure's existing financial data.
- Extract accounts, balances, assets, and transactions.
- Retrieve historical financial balances.
- Implement Hijri Hawl tracking.
- Detect Hawl interruptions.
- Determine expected Zakat due dates.
- Implement automatic recalculation.
- Detect missing historical data.
- Integrate the calculation engine with the backend.
- Provide calculation results to the frontend.
- Write backend integration tests.
- Coordinate integration with Carmel and Hala.

### 7.3 Hala — Frontend & UI/UX

Branch: `feat/zakat`

Responsibilities:

- Design and implement the Zakat dashboard.
- Display total Zakatable wealth.
- Display current Nisab.
- Display estimated and currently due Zakat.
- Implement Hawl progress visualization.
- Display expected Zakat due dates.
- Display included and excluded assets.
- Display calculation explanations.
- Display missing data warnings.
- Implement Zakat change visualization.
- Ensure responsive and accessible design.
- Follow Sure's existing UI design system.
- Integrate frontend components with backend results.
- Test frontend functionality.

## 8. Git Branching Strategy

The project uses the following branches:

| Branch | Purpose | Members |
|---|---|---|
| main | Stable project version | All members |
| carmel | Zakat calculation engine | Carmel |
| feat/zakat | Backend, Hawl tracking and frontend | Dana and Hala |

### 8.1 Development Workflow

- Carmel develops the calculation engine independently on `carmel`.
- Dana develops the backend and Hawl tracking on `feat/zakat`.
- Hala develops the frontend and UI/UX on `feat/zakat`.
- All team members work in parallel.
- The shared data contract allows development without waiting for other components to be completed.
- Temporary mock data may be used for development and testing only.

### 8.2 Collaboration Rules

- All team members must follow this specification.
- Keep `docs/zakat/spec.md` consistent across both development branches.
- Pull the latest changes before starting new work.
- Use small, descriptive commits.
- Coordinate modifications to shared files.
- Avoid modifying another team member's components without coordination.
- Do not force-push shared branches.
- Do not commit credentials, secrets, or environment files containing sensitive values.
- Do not modify unrelated Sure functionality.
- Resolve merge conflicts carefully without removing another member's work.

### 8.3 Integration Workflow

1. Develop and test components independently.
2. Integrate the calculation engine from `carmel` into `feat/zakat`.
3. Connect the calculation engine to Sure's financial data.
4. Connect backend calculation results to the frontend.
5. Perform integration and end-to-end testing.
6. Fix identified issues.
7. Merge `feat/zakat` into `main` after successful testing.

## 9. Testing Requirements

### 9.1 Calculation Engine Tests

- Wealth below Nisab.
- Wealth exactly equal to Nisab.
- Wealth above Nisab.
- Zero eligible wealth.
- Multiple eligible assets.
- Exempt assets.
- Unresolved asset classification.
- Missing asset valuations.
- Missing Nisab values.
- Correct Zakat rate.
- Financial decimal precision.

### 9.2 Backend and Hawl Tests

- Completed Hawl.
- Incomplete Hawl.
- Hawl interruption and restart.
- Wealth reaching Nisab for the first time.
- Internal account transfers.
- Historical transaction modification.
- Transaction deletion.
- Transaction import.
- Missing historical Nisab.
- Missing exchange rates.
- Incomplete financial history.
- Automatic recalculation after data changes.

### 9.3 Frontend Tests

- Correct display of calculation results.
- Hawl progress visualization.
- Below-Nisab state.
- Completed-Hawl state.
- Missing data warnings.
- Included and excluded asset breakdown.
- Calculation explanations.
- Empty data state.
- Loading state.
- Error state.
- Responsive layout.

### 9.4 Integration Tests

- Calculation engine receives correct financial data.
- Backend returns correct calculation results.
- Frontend displays backend results accurately.
- Transaction changes trigger recalculation.
- Historical changes update affected Hawl calculations.
- Existing Sure functionality remains operational.
- Users can only access their own financial information.

## 10. Technical Requirements

- Follow Sure's existing architecture and coding conventions.
- Inspect existing models, services, controllers, and frontend components before implementation.
- Reuse existing functionality where appropriate.
- Avoid unnecessary dependencies.
- Keep business logic separate from presentation logic.
- Maintain existing authentication and authorization mechanisms.
- Preserve user data isolation.
- Use decimal arithmetic for financial calculations.
- Keep calculation results deterministic and testable.
- Handle errors explicitly.
- Do not invent financial data.
- Do not invent Islamic jurisprudential rules.
- Document all assumptions and limitations.
- Maintain compatibility with the existing Docker development environment.

## 11. AI Development Guidelines

All AI coding assistants working on this project must:

- Read `docs/zakat/spec.md` before implementing any feature.
- Inspect the existing Sure codebase before creating new files.
- Respect the assigned branch and team responsibilities.
- Follow the shared data contract.
- Reuse existing project components whenever possible.
- Avoid modifying unrelated files.
- Avoid unnecessary architectural changes.
- Never invent Islamic jurisprudential rules or official Nisab values.
- Clearly identify assumptions and unresolved cases.
- Add appropriate tests for new functionality.
- Report modified files and important implementation decisions.
- Coordinate any changes affecting another team member.
- Never push, merge, or force-push branches without explicit permission.

This specification is the shared source of truth for all team members and AI coding assistants.

## 12. Islamic References

Default school: Shafi'i.

Default Nisab authority: Palestinian Dar al-Ifta.

Official website:

https://www.darifta.ps/

2026 Nisab decision reference:

https://www.darifta.ps/majles/show.php?id=481

Official decisions, their effective dates, and their applicability must be verified before implementation.

Additional jurisprudential references must be documented alongside their corresponding calculation rules.

Any rule that has not been verified must be marked as unresolved.

## 13. Scope and Limitations

### 13.1 MVP Scope

The initial implementation focuses on:

- Monetary Zakat.
- Cash and bank accounts.
- Nisab management.
- Hijri Hawl tracking.
- Asset classification.
- Automatic recalculation.
- Explainable Zakat.
- Missing data detection.
- Zakat dashboard.
- Integration with Sure's existing financial data.

### 13.2 Future Enhancements

- Additional Islamic schools of jurisprudence.
- Advanced investment Zakat.
- Advanced gold and jewelry calculations.
- Agricultural Zakat.
- Livestock Zakat.
- Advanced business Zakat.
- Multiple Nisab authorities.
- Advanced simulation tools.
- Zakat payment integrations.

Complex asset categories and unverified jurisprudential cases must remain unresolved until their rules are validated.

The system provides calculation assistance based on available financial records and documented rules. It does not replace a qualified Islamic scholar.

## 14. Definition of Done

The feature is considered complete when:

- Zakat can be calculated using Sure's existing financial data.
- Nisab is correctly evaluated within the supported scope.
- Hijri Hawl is correctly tracked within the supported scope.
- Historical financial changes trigger recalculation.
- Calculation results are transparent and explainable.
- Missing information is clearly reported.
- The Zakat dashboard is integrated into Sure.
- Calculation engine, backend, and frontend communicate correctly.
- Required tests pass.
- Existing Sure functionality remains operational.
- Rules, sources, assumptions, and limitations are documented.
- All components are successfully integrated into `feat/zakat`.
- The integrated feature is ready to merge into `main`.