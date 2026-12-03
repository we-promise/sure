import { parseGroupedWholeNumber } from "utils/evaluate_amount_expression"
import parseLocaleFloat from "utils/parse_locale_float"

// The currency symbols carried by config/currencies.yml, restricted to the
// ones that contain no letters. A letter-bearing marker ("kr", "R$", "USD")
// cannot be told apart from prose such as "fee 500" or "TAX 500" without
// consulting the currency list itself, and a paste event has nothing to await,
// so those pastes fall through to the browser untouched.
// test/architecture/currency_paste_symbols_test.rb keeps this list in sync.
const CURRENCY_SYMBOL = "[$£¥֏؋৳฿៛₡₦₨₩₪₫€₭₮₱₲₴₵₸₹₺₼₽₾₿﷼]"

// Only the spaces that locales actually use to group digits ("1 234,56") are
// allowed inside the number. Any other whitespace is a token boundary, not a
// separator, so a multi-cell spreadsheet paste ("100\t200") is rejected rather
// than concatenated into one amount.
const GROUPED_NUMBER = /^([+-]?)(\d[\d.,\u0020\u00a0\u202f]*)$/

// A single separator followed by exactly three digits ("1,234", "1.234") is
// the one shape that reads both ways: a thousands group or three decimals. Any
// other shape already says which separator is the decimal one, so a separator
// hint is only applied here; forcing it onto "$1,234.56" pasted into a euro
// field would read 1.23456. The unhinted heuristic in parse_locale_float.js is
// narrower on purpose: it picks one reading (only a comma before three digits
// is grouping), while this marks every shape a hint should settle.
const AMBIGUOUS_SEPARATOR = /^[^.,]*[.,]\d{3}$/

const stripCurrency = (value) =>
  value
    .replace(new RegExp(`^${CURRENCY_SYMBOL}\\s*`), "")
    .replace(new RegExp(`\\s*${CURRENCY_SYMBOL}$`), "")
    .trim()

// Parses text pasted into a money field, or returns null when the text is not
// an amount at all.
//
// parseLocaleFloat coerces anything it cannot read to 0, which is unsafe for a
// paste: "$1,234.56", "USD 500" and "abc" would all silently overwrite the
// field with 0. So the text is matched against a strict grammar first — an
// optional sign, an optional currency symbol on either side, and a number —
// and anything else returns null so the browser handles the paste.
//
// The sign is read before the currency is stripped, because it can sit on
// either side of the symbol ("-$500", "$-500"), and because a negative that is
// only recognised after stripping would post a debit as a credit.
//
// Parentheses read the way typing reads them wherever typing could have
// produced the text: "(25)", "+(25)", "( 25 )" and "(25.50)" are a group, so
// pasting gives what typing gives. They are the accounting negative used by
// statement exports only where the text carries what typing never does — a
// currency symbol ("$(25)", "(25) €") or thousands grouping ("(1,200.00)",
// "(1.200)" in a euro field, "(1,200)" in a whole-number field).
export default function parseAmountPaste(text, options = {}) {
  const trimmed = typeof text === "string" ? text.trim() : ""
  if (trimmed === "") return null

  let rest = trimmed
  let negative = false

  const outerSign = rest.match(/^([+-])\s*/)
  if (outerSign) {
    negative = outerSign[1] === "-"
    rest = rest.slice(outerSign[0].length)
  }

  let symbol = false
  const strip = (value) => {
    const stripped = stripCurrency(value)
    if (stripped !== value.trim()) symbol = true
    return stripped
  }

  rest = strip(rest)

  const parenthesised = rest.match(/^\((.+)\)$/)
  if (parenthesised) rest = strip(parenthesised[1].trim())

  const match = rest.match(GROUPED_NUMBER)
  if (!match) return null
  if (match[1] === "-") negative = true

  const { separator, precision } = options
  if (parenthesised && (symbol || hasGrouping(match[2], options))) negative = true

  // A whole-number field (precision 0) reads a dot or comma as grouping, the
  // same rule as typing there: "150.000.000" is 150000000, and any other shape
  // is left to the browser instead of being rounded.
  if (precision === 0 && /[.,]/.test(match[2])) {
    const whole = parseGroupedWholeNumber(match[2])
    if (whole === null) return null
    return negative ? -whole : whole
  }

  const parsed = parseLocaleFloat(
    match[2],
    AMBIGUOUS_SEPARATOR.test(match[2]) ? { separator } : {},
  )
  if (!Number.isFinite(parsed)) return null

  return negative ? -Math.abs(parsed) : parsed
}

// Whether the number groups its thousands, as this paste reads it: a grouping
// space, two separators, any separator in a whole-number field, or a single
// separator before three digits that the currency (or, without one, the
// comma-is-grouping default) reads as grouping. Typing never groups thousands
// in a decimal field, so this is text typing could not have produced.
function hasGrouping(number, { separator, precision } = {}) {
  if (/[\u0020\u00a0\u202f]/.test(number)) return true
  const separators = number.match(/[.,]/g) || []
  if (separators.length === 0) return false
  if (separators.length > 1 || precision === 0) return true
  if (!AMBIGUOUS_SEPARATOR.test(number)) return false
  return separator ? !number.includes(separator) : number.includes(",")
}
