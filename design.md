# Sure design

Use the existing Sure design system for product screens, including Zakat. The
[design system guide](docs/llm-guides/design-system.md) governs primitives and
tokens. The [UI guide](docs/llm-guides/ui.md) covers Hotwire, Stimulus and
translations. [Token source](design/tokens/sure.tokens.json) and
[generated CSS](app/assets/tailwind/sure-design-system/_generated.css) define the
values used by the app.

## Typography

- Use the existing `font-sans` stack. Sure ships Geist with system fallbacks.
  Use the stack's Arabic glyph fallback and let the text wrap naturally. Check
  mixed Arabic, Latin account names, dates and amounts together.
- Use the existing type scale. A page title, card title and amount need distinct
  sizes or weights. Use `font-mono` (Geist Mono) for content that benefits from
  a monospace font and `tabular-nums` for comparable financial figures.
- Format amounts and dates with Rails helpers. Wrap user-entered names and
  mixed-direction figures in `bdi` where needed. Keep the signed amount and
  currency legible as one value.

## Color, surfaces and components

| Purpose | Use |
| --- | --- |
| Page and card backgrounds | `bg-surface`, `bg-container`, `bg-container-inset` |
| Main and supporting text | `text-primary`, `text-secondary` |
| Boundaries and focus | `border-primary`, other established border tokens and `focus-ring` |
| Warnings and failure | `DS::Alert` variants and their semantic warning or destructive tokens |
| Primary action and navigation | `DS::Button`, `DS::Link` and the existing variants |
| Form fields and expandable details | `styled_form_with`, `StyledFormBuilder` and `DS::Disclosure` |

These roles follow the existing light, dark and system modes. Pair color with
text or an icon for meaningful states. Reuse the app's spacing, radius and
shadow utilities. Use the `icon` helper and the existing icon vocabulary.
Follow the design system guide when proposing a shared component or changing
tokens or stylesheets.

## Motion and interaction

- Use motion for feedback the user can associate with an action. The existing
  [disclosure chevron](app/components/DS/disclosure.html.erb) rotates with a
  150 ms transform under `motion-safe`. Prefer targeted transform, opacity or
  color transitions, and honor reduced-motion preferences.
- Expand sections with the native disclosure interaction. Use Turbo for a page
  or the specific section that needs a server response. Use Stimulus for small
  interactions that need immediate client feedback. Keep calculation on the
  server and recalculate when inputs are submitted or a report is reopened.
- Use visible focus states, descriptive labels and keyboard-operable controls.
  Keep the current inputs when validation returns a warning and give the user a
  specific action to resolve it. Animate an updated number only if its state and
  final value remain understandable with reduced motion.
- Follow document direction for Arabic and English. Use logical start and end
  spacing and borders. Keep buttons and text usable when lines wrap. Check
  desktop and mobile widths, including a narrow phone and the app's shared
  navigation.

## Zakat screens

- **Entry.** Access Zakat from Reports when Preview Features is enabled. The
  list opens saved reviews and offers a primary action to start a new review.
- **Form.** Show date and quote first. Group account inputs with disclosures and
  put the optional metal fields and source details in their own disclosures.
  Keep labels beside the fields and keep the confirmation next to the submit
  button.
- **Report.** Show the total, then the calculation by section. Place balances,
  exchange rates and transfer adjustments under account details. Keep the
  original estimate visible alongside a revision that needs reconfirmation.
  When a required fact is missing, show the warning where the total would be
  used and describe what needs attention.
- **Copy.** Explain financial terms in plain language and use the Arabic and
  English locale files. Say which assets the estimate covers and link the
  rulings. Preserve the distinction between a saved estimate and a payment.
