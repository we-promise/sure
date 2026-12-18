import {
  exceedsAmountLimit,
  isGroupedWholeNumberText,
  normalizeOperators,
  parseGroupedWholeNumber,
  readTypedAmount,
} from "utils/evaluate_amount_expression"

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

const SPACE = /[\u0020\u00a0\u202f]/

// Reads a number whose shape already says which separator groups and which
// is the decimal point, with the same grouping rule as typing
// (isGroupedWholeNumberText): one separator repeated is grouping in any
// currency ("1.500.000", "1,00,000"); with both, the last is the decimal
// point and comes once ("1.234,56", "12,34,567.89"); spaces only group
// ("1 234,56", "1 234 567"). Returns the number as plain dot text, null when
// such a shape does not group properly ("1.50.000", "1,5.25", "1 2 3"), and
// undefined for a shape this does not settle: no separator, or one separator
// once ("12,50", "1,234").
function readGroupedText(number, limit) {
  const separators = number.match(/[.,]/g) ?? []
  const kinds = new Set(separators)
  const spaced = SPACE.test(number)
  if (!spaced && separators.length <= 1) return undefined

  if (kinds.size === 1 && separators.length > 1) {
    const whole = parseGroupedWholeNumber(number, limit)
    return whole === null ? null : String(whole)
  }

  // The decimal point is the last separator, if any; what precedes it is the
  // whole part, grouped by the other separator or by spaces.
  const decimalAt = Math.max(number.lastIndexOf("."), number.lastIndexOf(","))
  const whole = decimalAt === -1 ? number : number.slice(0, decimalAt)
  const fraction = decimalAt === -1 ? "" : number.slice(decimalAt + 1)
  if (decimalAt !== -1) {
    if (!/^\d+$/.test(fraction) || whole.includes(number[decimalAt])) return null
  }
  if (!isGroupedWholeNumberText(whole)) return null

  return `${whole.replace(/[^\d]/g, "")}${fraction ? `.${fraction}` : ""}`
}

// Parses text pasted into a money field, or returns null when the text is not
// an amount at all. readAmountPaste returns the value with its exact dot text,
// so the field rounds the pasted digits themselves (a literal longer than a
// JS number keeps, "0.00499999999999999999999999999999999", still rounds to
// 0.00); the default export returns the value alone.
//
// Pasting gives what typing gives: text typing reads, with no operator in it,
// is read exactly as typed, with the field's typed options (`read`). That
// covers groups and signs ("(25)", "-(-25)" is 25, "(0,125)"), and a
// whole-number field's grouping ("(1,200)" or "(1500.00)" in JPY). An
// expression ("12+4") is left to the browser, so the field reads it as typed.
//
// Only text typing cannot read is a statement amount: an optional sign, an
// optional currency symbol on either side, and a number with thousands
// grouping. parseLocaleFloat coerces anything it cannot read to 0, which is
// unsafe for a paste ("USD 500" and "abc" would overwrite the field with 0),
// so the text is matched against that grammar first and anything else
// returns null for the browser to handle. There parentheses are the
// accounting negative of statement exports ("$(25)", "(1,200.00)"). The sign
// is read before the currency is stripped, because it can sit on either side
// of the symbol ("-$500", "$-500").
export default function parseAmountPaste(text, options = {}) {
  return readAmountPaste(text, options)?.value ?? null
}

export function readAmountPaste(text, options = {}) {
  // A typographic minus (U+2212, as spreadsheets and PDFs write negatives)
  // or an en dash is the same sign as "-".
  const trimmed = typeof text === "string" ? text.replace(/[\u2212\u2013]/g, "-").trim() : ""
  if (trimmed === "") return null

  const { separator, precision } = options
  if (hasBinaryOperator(trimmed)) return null
  // A field without the calculator (typedGroups: false) reads no typed
  // brackets, so there a pasted pair is always the statement's minus.
  const typedBrackets = options.typedGroups !== false || !/[()]/.test(trimmed)
  if (typedBrackets && !readsAsGrouping(trimmed, options)) {
    const typed = readTypedAmount(trimmed, options.read ?? { precision })
    if (typed) return { ...typed, decimal: trimmed.includes(",") ? "," : "." }
  }

  let rest = trimmed
  let negative = false

  const outerSign = rest.match(/^([+-])\s*/)
  if (outerSign) {
    negative = outerSign[1] === "-"
    rest = rest.slice(outerSign[0].length)
  }

  rest = stripCurrency(rest)

  const parenthesised = rest.match(/^\((.+)\)$/)
  if (parenthesised) rest = stripCurrency(parenthesised[1].trim())

  const match = rest.match(GROUPED_NUMBER)
  if (!match) return null
  // One minus only: here parentheses are the accounting minus, so "-$(12)",
  // "-(1,200.00)" or "--12" is not an amount a statement writes, and a plus
  // with a minus ("+-12") is refused too. Text typing reads ("-(-12)") never
  // gets here: it was read as typed above.
  const minuses = [outerSign?.[1] === "-", Boolean(parenthesised), match[1] === "-"].filter(Boolean).length
  if (minuses > 1 || (match[1] && outerSign)) return null
  if (match[1] === "-" || parenthesised) negative = true

  // A whole-number field (precision 0) reads a dot or comma as grouping, the
  // same rule as typing there: "150.000.000" is 150000000, and any other shape
  // is left to the browser instead of being rounded.
  let plain
  if (precision === 0 && /[.,]/.test(match[2])) {
    const whole = parseGroupedWholeNumber(match[2], options.read?.limit)
    if (whole === null) return null
    plain = String(whole)
  } else {
    const grouped = readGroupedText(match[2], options.read?.limit)
    if (grouped === null) return null
    plain = grouped ?? statementDecimalText(match[2], separator)
    if (plain === null) return null
  }

  // Past the largest amount the field reads, the written text would not read
  // again; such a paste is left to the browser, which shows it as invalid.
  const value = Number(plain)
  if (!Number.isFinite(value) || exceedsAmountLimit(plain, options.read?.limit)) return null
  return negative && value !== 0
    ? { value: -value, text: `-${plain}`, decimal: statementDecimal(match[2], plain) }
    : { value: value === 0 ? 0 : value, text: plain, decimal: statementDecimal(match[2], plain) }
}

// The decimal point a statement number was written with ("," in "1.234,56"),
// so the field can show the amount with it, as it keeps a typed comma.
function statementDecimal(number, plain) {
  if (!plain.includes(".")) return null
  const fraction = plain.split(".")[1]
  return number.endsWith(`,${fraction}`) ? "," : "."
}

// The one shape typing and the currency read differently: a single separator
// after a leading 1-9 and before exactly three digits ("1,234", "20,000") in
// a field with decimals. Typing takes it as the decimal point; a statement
// written in the currency groups thousands with it, and so does a paste, as
// "20,000" from a US statement is 20000, not 20. A leading 0 ("0,125") is
// never grouping, and the currency's own decimal point is read as typed.
function readsAsGrouping(text, { separator, precision } = {}) {
  if (precision === 0) return false
  return (text.match(/\d+[.,]\d+/g) || []).some((number) => {
    if (!/^[1-9]\d{0,2}[.,]\d{3}$/.test(number)) return false
    const char = number.match(/[.,]/)[0]
    return separator ? char !== separator : char === ","
  })
}

// Whether typing would read the text as a single amount: a paste the reader
// above refuses (a grouped number with two minuses, "-(1,200)") must then be
// refused outright, not left to the browser, where typing would read it with
// another meaning (-1.2).
export function typingReads(text, options = {}) {
  const trimmed = typeof text === "string" ? text.replace(/[\u2212\u2013]/g, "-").trim() : ""
  return trimmed !== "" && !hasBinaryOperator(trimmed) && readTypedAmount(trimmed, options.read ?? {}) !== null
}

// A binary operator: one that follows an operand, as the evaluator reads
// one: a digit, a trailing decimal separator ("12.+4") or a closing
// parenthesis. A sign ("-25", "-(-25)") is not one.
function hasBinaryOperator(text) {
  return /[\d.,)]\s*[+\-*/]/.test(normalizeOperators(text))
}

// A statement number as plain dot text, read like parseLocaleFloat, or null
// when it is not one number. A single separator before three digits is
// settled by the currency's separator, except after a leading 0: nobody
// groups 125 as "0,125", so that is always the decimal point.
function statementDecimalText(number, separator) {
  const cleaned = number.replace(/[\u0020\u00a0\u202f]/g, "")
  const single = AMBIGUOUS_SEPARATOR.test(cleaned) ? cleaned.match(/[.,]/)[0] : null
  const decimal = single && /^0[.,]/.test(cleaned) ? single : single ? separator : undefined

  let plain
  if (decimal === ",") {
    plain = cleaned.replace(/\./g, "").replace(",", ".")
  } else if (decimal === ".") {
    plain = cleaned.replace(/,/g, "")
  } else {
    const lastComma = cleaned.lastIndexOf(",")
    const lastDot = cleaned.lastIndexOf(".")
    const commaIsDecimal =
      lastComma > lastDot && !(lastDot === -1 && cleaned.length - lastComma - 1 === 3)
    plain = commaIsDecimal
      ? cleaned.replace(/\./g, "").replace(",", ".")
      : cleaned.replace(/,/g, "")
  }
  plain = plain.replace(/\.$/, "")
  return /^\d+(\.\d+)?$/.test(plain) ? plain : null
}
