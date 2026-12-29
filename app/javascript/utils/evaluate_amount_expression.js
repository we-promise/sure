// Only +, -, *, / are treated as operators; commas and dots always belong to
// a number (as a decimal separator), so tokenizing on these four characters
// is unambiguous.
const OPERATOR = /[+\-*/]/

// The operator row shows ×, ÷ and a real minus sign (−); a keyboard layout
// or a paste can produce them too, and many people type the letter x for
// times. They mean the ASCII operators, so they are read as such instead of
// being dropped ("12×4" or "12x4" must never become 124).
const OPERATOR_GLYPHS = { "×": "*", "✕": "*", x: "*", X: "*", "÷": "/", "−": "-", "–": "-" }
const OPERATOR_GLYPH = /[×✕xX÷−–]/g

export function normalizeOperators(value) {
  return typeof value === "string"
    ? value.replace(OPERATOR_GLYPH, (glyph) => OPERATOR_GLYPHS[glyph])
    : value
}

// A valid number token: an optional sign, then a digit, then any run of
// digits/dot/comma, or a separator followed by digits (".5", as a number
// input accepted it). Anything else (letters, an empty token, a bare sign,
// exponent notation) is not a number, so the whole input is rejected
// rather than silently parsed to 0. This is a coarse character-class check
// only — parseTypedNumber below still validates that at most one separator
// is present.
const NUMBER = /^[+-]?(?:\d[\d.,]*|[.,]\d+)$/

// A sane upper bound on how long a single number token can be. Nothing
// resembling a real amount needs more than this; without a cap a
// pathological typed string (thousands of digits) would still be handed to
// the regexes and Number.parseFloat for no legitimate reason. 40 covers a
// full decimal(34,18) share quantity with its sign and decimal point.
const MAX_TOKEN_LENGTH = 40

// Matches the old type="number" field's min/max attributes (dropped when the
// field became a text input, see the PR that introduced this file) — the
// amount columns are decimal(19,4), and nothing resembling a real
// transaction needs a 15-digit amount. Checked on every parsed operand and
// on the final result, so neither a single huge typed number nor an
// expression that multiplies its way past this bound reaches the server.
const MAX_AMOUNT = 99999999999999

// A field that is not an amount of money (a share quantity, see
// decimal_field) can allow more through `limit`, up to the largest integer
// a JavaScript number holds exactly. A lower limit never applies: the field's
// own max is checked separately (amountBoundViolation), with its own message.
function amountLimit(limit) {
  if (!Number.isFinite(limit)) return MAX_AMOUNT
  return Math.min(Math.max(MAX_AMOUNT, Math.abs(limit)), Number.MAX_SAFE_INTEGER)
}

// Parses one number token typed by hand into this field (as opposed to one
// pasted in from a bank statement — see parse_amount_paste.js/
// parseLocaleFloat, which favor a thousands-grouping reading of an
// ambiguous comma, because pasted statement data is often grouped).
//
// Someone typing digit by digit essentially never adds a thousands
// separator, and trying to guess when they *might* have — "is this comma a
// decimal point, or the start of a 3-digit group, or a typo?" — is exactly
// what kept producing new edge cases (bug reports: "10,321" silently became
// 10321; later, inputs with more than one separator like "12,50,30" or
// "1.2,3.4" were silently mis-parsed instead of rejected). Rather than add
// another shape to recognize, typed input now allows **at most one**
// separator (comma or dot) in a number, full stop — and that separator is
// always the decimal point, however many digits follow it. Two or more
// separators, in any combination, is not a supported way to type a number
// here and is rejected outright, with no attempt to guess what was meant.
// Thousands grouping remains fully supported when *pasting*, via the
// separate, unchanged parseAmountPaste/parseLocaleFloat path.
//
// An explicit `separator` hint (e.g. from a future user/family decimal-
// separator preference, mirroring the existing date format setting) locks
// in which single character is accepted as the decimal point — a token
// using the other one is then rejected rather than silently accepted, so
// once that preference exists there is no ambiguity left to resolve at all.
//
// A whole-number field (`precision: 0`, e.g. PYG, CLP, JPY) has no decimal
// point to type, so there a dot or comma can only be thousands grouping:
// "150.000.000" is 150000000. Only exact three-digit groups with one
// grouping character are accepted; anything else ("150.5", "150.000000") is
// rejected rather than rounded to a fraction of what was meant. Pasting uses
// the same rule (parse_amount_paste.js), so a value means the same typed or
// pasted. It applies to the terms that are added or subtracted only: a factor
// of * or / keeps the decimal reading, so "1000*1.1" (10% tax) still works,
// as long as it is a plain decimal multiplier (WHOLE_NUMBER_DECIMAL_FACTOR)
// whose decimal point is not the currency's thousands delimiter (in PYG,
// CLP, VND or ISK it is typed "1000*1,1").
//
// A pasted amount may also be grouped with spaces ("1 234,00", as pl or nb
// write it) or in the Indian style ("1,00,000", which lib/money/formatting.rb
// emits for Indian locales). A typed token cannot contain a space, so the
// space form only ever comes from a paste.
//
// The leading group starts with 1-9: nobody groups 500 as "0.500", so that
// shape is a decimal and is rejected rather than read as 500.
const WHOLE_NUMBER_GROUPED = /^[1-9]\d{0,2}(?:([.,\u0020\u00a0\u202f])\d{3})(?:\1\d{3})*$/
const WHOLE_NUMBER_INDIAN_GROUPED = /^[1-9]\d?(?:,\d{2})+,\d{3}$/

// In a whole-number field a factor of * or / with a separator must be a plain
// decimal multiplier: 0 and some decimals ("0.125"), or a whole part with no
// leading zero and one or two decimals ("1.1", "1.25"). The decimals cannot
// all be zero. Anything else is rejected instead of guessed, because the same
// text as an amount reads as grouping or is rejected as a likely typo:
// "150.000*12" could mean 1800000 or 1800, and "150.00*12" is probably a
// mistyped "150.000*12".
//
// When the field knows its currency's thousands delimiter (`delimiter`, from
// config/currencies.yml), a factor's decimal point cannot be that character
// either: PYG writes 150.000 for a hundred and fifty thousand, so "150.50*12"
// in a PYG field is rejected, while "150,50*12" is 150.5 × 12. JPY's
// delimiter is a comma, so "165.5*40" stays a decimal there.
const WHOLE_NUMBER_DECIMAL_FACTOR = /^(?:0[.,](?!0+$)\d+|[1-9]\d*[.,](?!0{1,2}$)\d{1,2})$/

// Whether text is a whole number as written: plain digits, thousands grouped
// with one of "." "," or a space ("1.500.000", "1 234 567"), or Indian
// comma grouping ("1,00,000"). The one grouping rule a paste checks too.
export function isGroupedWholeNumberText(text) {
  return /^\d+$/.test(text) || WHOLE_NUMBER_GROUPED.test(text) || WHOLE_NUMBER_INDIAN_GROUPED.test(text)
}

// Reads an unsigned digit string with a dot or comma in it as a grouped
// whole number, or returns null when it is not exactly that shape.
export function parseGroupedWholeNumber(input, limit) {
  let digits = input
  // A zero cents part ("1.500.000,00", "1500.00") is still a whole amount, as
  // long as its separator is not the grouping one.
  const zeroCents = digits.match(/^(.+)([.,])0{1,2}$/)
  if (zeroCents && !zeroCents[1].includes(zeroCents[2])) {
    digits = zeroCents[1]
    // An ungrouped lead of up to three digits ("150.00") is more likely a
    // mistyped group ("150.000") than zero cents, so it is rejected.
    if (/^\d{1,3}$/.test(digits)) return null
    if (/^\d+$/.test(digits)) {
      const plain = Number.parseInt(digits, 10)
      return plain <= amountLimit(limit) ? plain : null
    }
  }
  if (!WHOLE_NUMBER_GROUPED.test(digits) && !WHOLE_NUMBER_INDIAN_GROUPED.test(digits)) return null
  const value = Number.parseInt(digits.replace(/[^\d]/g, ""), 10)
  return Number.isFinite(value) && value <= amountLimit(limit) ? value : null
}

function hasBalancedParentheses(text) {
  let depth = 0
  for (const char of text) {
    if (char === "(") depth += 1
    if (char === ")" && --depth < 0) return false
  }
  return depth === 0
}

// True when a number in the text reads as thousands grouping in a
// whole-number field ("150.000" in "150.000*12"). Such text means something
// else in a currency with decimals, so a currency switch must not silently
// take the new reading. Text that is merely invalid ("25.50") has no other
// reading and is not flagged, nor is a zero cents part alone ("1500,00"),
// which means 1500 either way.
export function hasWholeNumberGrouping(value) {
  if (typeof value !== "string") return false

  // Parentheses only group: "(150.000)*12" reads 150.000 as grouping too.
  // Unbalanced brackets are invalid in every currency, so nothing to flag.
  // A token loses only its outer brackets and the spaces around them
  // ("( (150.000) )"), so "1(50.000)" stays merely invalid.
  const text = normalizeOperators(value)
  if (!hasBalancedParentheses(text)) return false

  return text.split(OPERATOR).some((token) => {
    const unsigned = token.replace(/^[\s(]+/, "").replace(/[\s)]+$/, "")
    const lead = unsigned.replace(/[.,]0{1,2}$/, "")
    return /[.,]/.test(lead) && parseGroupedWholeNumber(unsigned) !== null
  })
}

// A typed number as its value and its exact decimal text (dot, no grouping),
// or null when the token is not a number this field reads.
function parseTypedNumber(token, { separator, precision, limit } = {}) {
  if (token.length > MAX_TOKEN_LENGTH) return null

  const negative = token.startsWith("-")
  const unsigned = token.replace(/^[+-]/, "")

  if (precision === 0 && /[.,]/.test(unsigned)) {
    const value = parseGroupedWholeNumber(unsigned)
    if (value === null) return null
    return { value: negative ? -value : value, text: `${negative ? "-" : ""}${value}` }
  }

  const separators = unsigned.match(/[.,]/g) || []
  if (separators.length > 1) return null

  let normalized
  if (separators.length === 0) {
    if (!/^\d+$/.test(unsigned)) return null
    normalized = unsigned
  } else {
    const decimalChar = separators[0]
    if (separator && decimalChar !== separator) return null

    // "12.", "12.5" and ".5" (as a number input accepted it), not a bare ".".
    const shape = decimalChar === "." ? /^(?:\d+\.\d*|\.\d+)$/ : /^(?:\d+,\d*|,\d+)$/
    if (!shape.test(unsigned)) return null

    normalized = unsigned.replace(decimalChar, ".")
  }

  const value = Number.parseFloat(normalized)
  if (!Number.isFinite(value) || Math.abs(value) > amountLimit(limit)) return null

  return { value: negative ? -value : value, text: `${negative ? "-" : ""}${normalized}` }
}

// Splits a raw amount string into number/operator tokens, treating a +/- as
// a sign (part of the number) when it opens the string or follows another
// operator, and as a binary operator otherwise. Returns null if the string
// isn't a well-formed alternation of number, operator, number, ... .
function tokenize(trimmed) {
  const tokens = []
  let current = ""

  for (const ch of trimmed) {
    if (OPERATOR.test(ch)) {
      const isSign =
        current.trim() === "" &&
        (tokens.length === 0 || OPERATOR.test(tokens[tokens.length - 1]))
      if (isSign) {
        current += ch
        continue
      }
      tokens.push(current)
      tokens.push(ch)
      current = ""
    } else {
      current += ch
    }
  }
  tokens.push(current)

  if (tokens.length % 2 === 0) return null
  return tokens
}

// A parenthesized group that has already been evaluated, standing in for
// its value in the enclosing expression: "§0§" is the first group, "-§0§"
// its negation. The closing § keeps digits typed right after ")" from
// becoming part of the index ("(2)0" must not read as group 0).
const GROUP = /^([+-]?)§(\d+)§$/

// Parses a money field's raw text as a single typed amount, or as an
// arithmetic expression over such amounts (e.g. "12,50 + 4,30", "100/3" or
// "2*(3+4)"), with the usual * / before + - precedence and parentheses to
// group. Returns a finite, sanely-bounded number, or null when the text
// isn't a valid amount or expression (so the caller can leave the field
// untouched instead of overwriting a typo — or a deliberately malformed
// value — with 0).
export default function evaluateAmountExpression(value, options = {}) {
  return evaluateAmount(value, options)?.value ?? null
}

// The exact decimal text of an amount or expression ("0.0049999999999999999999"
// for "(0.0049999999999999999999)", "0.035" for "0.35/10"), read like
// evaluateAmountExpression; null when it is not one, or when its value has no
// exact decimal form (a division that repeats, like 100/3).
export function exactAmountText(value, options = {}) {
  const evaluated = evaluateAmount(value, options)
  return evaluated?.exact ? decimalText(evaluated.exact) : null
}

// Typed text read like evaluateAmountExpression, as its value and its exact
// decimal text (null for a quotient that repeats), or null when the text is
// not an amount or expression this field reads.
export function readTypedAmount(value, options = {}) {
  const evaluated = evaluateAmount(value, options)
  if (!evaluated) return null
  return { value: evaluated.value, text: evaluated.exact ? decimalText(evaluated.exact) : null }
}

function evaluateAmount(value, options) {
  if (typeof value !== "string") return null

  let trimmed = normalizeOperators(value).trim()
  if (trimmed === "" || trimmed.length > MAX_TOKEN_LENGTH * 8 || trimmed.includes("§")) return null

  // Innermost groups first; each is replaced by a placeholder for its value,
  // so the flat evaluation below never sees a parenthesis.
  const groups = []
  const innermost = /\(([^()]*)\)/
  let match = trimmed.match(innermost)
  while (match) {
    const end = match.index + match[0].length
    const factor = isFactorGroup(trimmed, match.index, end)
    const group = evaluateFlat(match[1].trim(), options, groups, factor)
    if (group === null) return null
    groups.push(group)
    trimmed = `${trimmed.slice(0, match.index)}§${groups.length - 1}§${trimmed.slice(end)}`
    match = trimmed.match(innermost)
  }
  if (/[()]/.test(trimmed)) return null

  return evaluateFlat(trimmed, options, groups)
}

// Whether the group from `start` to `end` (its parentheses included), or any
// group around it, is a factor of * or /. Its numbers are then multipliers
// like any other factor's, so "100*(0.5)" reads like "100*0.5".
function isFactorGroup(text, start, end) {
  let open = start
  let close = end
  while (open >= 0) {
    if (isNextToFactorOperator(text, open, close)) return true

    let depth = 0
    do {
      open--
      if (text[open] === ")") depth++
      else if (text[open] === "(") depth--
    } while (open >= 0 && depth >= 0)
    depth = 0
    while (close < text.length && depth >= 0) {
      if (text[close] === "(") depth++
      else if (text[close] === ")") depth--
      close++
    }
  }
  return false
}

function isNextToFactorOperator(text, open, close) {
  // A sign between the operator and the group ("2*-(3)") is skipped.
  const before = text.slice(0, open).replace(/\s*[+-]?\s*$/, "")
  const after = text.slice(close).trimStart()
  return /[*/]$/.test(before) || /^[*/]/.test(after)
}

// Evaluates an expression without parentheses (groups already replaced by
// placeholders) to its value and its exact decimal form (null when it has
// none, as for 100/3). In a `factor` group every number is a multiplier.
function evaluateFlat(trimmed, options, groups, factor = false) {
  if (trimmed === "") return null

  const tokens = tokenize(trimmed)
  if (tokens === null) return null

  const numberTokens = tokens.map((t) => t.trim()).filter((_, i) => i % 2 === 0)
  const operatorTokens = tokens.filter((_, i) => i % 2 === 1)

  const groupOf = (t) => {
    const found = t.match(GROUP)
    if (!found) return null
    const group = groups[Number(found[2])]
    if (!group) return null
    return found[1] === "-" ? negate(group) : group
  }

  if (numberTokens.some((t) => !NUMBER.test(t) && groupOf(t) === null)) return null

  // A factor of * or / is a multiplier, not an amount, so it is never read as
  // whole-number grouping. In a whole-number field it must then be a plain
  // decimal multiplier (WHOLE_NUMBER_DECIMAL_FACTOR) when it has a separator,
  // and that separator cannot be the currency's thousands delimiter.
  const isFactor = (i) =>
    factor || /[*/]/.test(`${tokens[2 * i - 1] ?? ""}${tokens[2 * i + 1] ?? ""}`)
  const isUnclearFactor = (t, i) => {
    const unsigned = t.replace(/^[+-]/, "")
    if (groupOf(t) !== null || !isFactor(i) || !/[.,]/.test(unsigned)) return false
    if (/^[.,]$/.test(options.delimiter ?? "") && unsigned.includes(options.delimiter)) return true
    return !WHOLE_NUMBER_DECIMAL_FACTOR.test(unsigned)
  }
  if (options.precision === 0 && numberTokens.some(isUnclearFactor)) return null
  const operands = numberTokens.map((t, i) => {
    const group = groupOf(t)
    if (group !== null) return group
    const typed = parseTypedNumber(t, isFactor(i) ? { ...options, precision: undefined } : options)
    return typed && { value: typed.value, exact: decimalOf(typed.text) }
  })
  if (operands.some((n) => n === null)) return null

  // Exact decimal arithmetic for + − × and a division that terminates, so an
  // expression or a group rounds like the digits it stands for: "(0.0049…9)",
  // "0.0049…9+0" and the bare "0.0049…9" all round to 0.00, and 1.005+0.2 is
  // 1.205, not 1.2049999999999998. Only a division that repeats (100/3) has
  // no exact form; it and anything computed from it use the float value.
  const values = [operands[0]]
  const additive = []
  for (let i = 0; i < operatorTokens.length; i++) {
    const op = operatorTokens[i]
    const next = operands[i + 1]
    if (op === "*" || op === "/") {
      if (op === "/" && next.value === 0) return null
      const prev = values.pop()
      values.push(op === "*" ? multiply(prev, next) : divide(prev, next))
    } else {
      additive.push(op)
      values.push(next)
    }
  }

  let result = values[0]
  for (let i = 0; i < additive.length; i++) {
    result = add(result, additive[i] === "+" ? values[i + 1] : negate(values[i + 1]))
  }

  if (!Number.isFinite(result.value) || Math.abs(result.value) > amountLimit(options.limit)) return null

  return result
}

// Exact decimals as a BigInt and a scale (value = n / 10^scale). Kept to a
// sane size; beyond it a result falls back to its float value.
const MAX_EXACT_DIGITS = 60

function decimalOf(text) {
  const negative = text.startsWith("-")
  const [whole, fraction = ""] = text.replace(/^[+-]/, "").split(".")
  const n = BigInt(`${whole}${fraction}` || "0")
  return { n: negative ? -n : n, scale: fraction.length }
}

function decimalText({ n, scale }) {
  const negative = n < 0n
  const digits = (negative ? -n : n).toString().padStart(scale + 1, "0")
  const text = scale === 0 ? digits : `${digits.slice(0, -scale)}.${digits.slice(-scale)}`
  return negative ? `-${text}` : text
}

function fromExact(exact) {
  if (exact === null) return null
  let { n, scale } = exact
  // Past MAX_EXACT_DIGITS decimals the result is rounded (half away from
  // zero), not dropped to a float, so it stays one exact value for the
  // preview, the bound check and the submit alike. It keeps at least
  // MAX_EXACT_DIGITS significant digits, so a tiny intermediate value
  // (1e-61 in "t*t*0.1*1e13*…") is never rounded to zero; the expression's
  // length bounds how many decimals that can take.
  if (n === 0n) scale = 0
  const significant = (n < 0n ? -n : n).toString().length
  const excess = Math.min(scale - MAX_EXACT_DIGITS, significant - MAX_EXACT_DIGITS)
  if (excess > 0) {
    const divisor = 10n ** BigInt(excess)
    const magnitude = n < 0n ? -n : n
    const rounded = (magnitude + divisor / 2n) / divisor
    n = n < 0n ? -rounded : rounded
    scale -= excess
  }
  // A whole part this long is far past any amount; the caller's limit rejects it.
  if ((n < 0n ? -n : n).toString().length - scale > MAX_EXACT_DIGITS) return null
  const rounded = { n, scale }
  return { value: Number(decimalText(rounded)), exact: rounded }
}

function aligned(a, b) {
  const scale = Math.max(a.scale, b.scale)
  return [a.n * 10n ** BigInt(scale - a.scale), b.n * 10n ** BigInt(scale - b.scale), scale]
}

function add(a, b) {
  if (a.exact && b.exact) {
    const [x, y, scale] = aligned(a.exact, b.exact)
    const sum = fromExact({ n: x + y, scale })
    if (sum) return sum
  }
  return { value: a.value + b.value, exact: null }
}

function negate(a) {
  return { value: -a.value, exact: a.exact && { n: -a.exact.n, scale: a.exact.scale } }
}

function multiply(a, b) {
  if (a.exact && b.exact) {
    const product = fromExact({ n: a.exact.n * b.exact.n, scale: a.exact.scale + b.exact.scale })
    if (product) return product
  }
  return { value: a.value * b.value, exact: null }
}

// a / b exactly when the quotient terminates: with a = A / 10^p and
// b = B / 10^q, a / b = A * 10^q / (B * 10^p), which terminates when the
// reduced denominator has no prime factors but 2 and 5.
function divide(a, b) {
  if (a.exact && b.exact && b.exact.n !== 0n) {
    let numerator = a.exact.n * 10n ** BigInt(b.exact.scale)
    let denominator = b.exact.n * 10n ** BigInt(a.exact.scale)
    if (denominator < 0n) {
      numerator = -numerator
      denominator = -denominator
    }
    let x = numerator < 0n ? -numerator : numerator
    let y = denominator
    while (y !== 0n) [x, y] = [y, x % y]
    if (x !== 0n) {
      numerator /= x
      denominator /= x
    }
    let rest = denominator
    let twos = 0
    let fives = 0
    while (rest % 2n === 0n) {
      rest /= 2n
      twos++
    }
    while (rest % 5n === 0n) {
      rest /= 5n
      fives++
    }
    if (rest === 1n) {
      const scale = Math.max(twos, fives)
      const quotient = fromExact({ n: (numerator * 10n ** BigInt(scale)) / denominator, scale })
      if (quotient) return quotient
    }
  }
  return { value: a.value / b.value, exact: null }
}

// True when the text contains a binary operator ("12+4", and also the
// unfinished "12+"), not a single, possibly signed, amount. Says nothing
// about validity; evaluateAmountExpression decides that.
export function isAmountExpression(value) {
  if (typeof value !== "string") return false

  const tokens = tokenize(normalizeOperators(value).trim())
  return tokens !== null && tokens.length > 1
}

// An unrounded amount as text: the exact value of what was typed when it has
// one (an expression keeps every digit of its operands), else
// formatUnroundedAmount of its parsed value.
export function unroundedAmountText(amount, raw, options = {}) {
  const exact = typeof raw === "string" ? exactAmountText(raw, options) : null
  return exact !== null && Number(exact) === amount
    ? unroundedDecimalText(exact)
    : unroundedDecimalText(formatUnroundedAmount(amount))
}

// Exact dot text as an unrounded field writes it: trailing zeros dropped, and
// rounded (half away from zero) to as many decimals as fit in one typed
// number (MAX_TOKEN_LENGTH), so whatever the field writes back it reads again
// as the same value: "1/8589934592" is 0.000000000116415321826934814453125
// exactly, one character too long to type, and is written rounded.
export function unroundedDecimalText(text) {
  // Leading zeros carry nothing ("0001.25" is 1.25) and must not take the
  // decimals' room.
  let fitted = text.replace(/^([+-]?)0+(?=\d)/, "$1")
  if (fitted.length > MAX_TOKEN_LENGTH && fitted.includes(".")) {
    const decimals = Math.max(0, MAX_TOKEN_LENGTH - fitted.indexOf(".") - 1)
    fitted = roundDecimalText(fitted, decimals)
  }
  if (fitted.includes(".")) fitted = fitted.replace(/0+$/, "").replace(/\.$/, "")
  return fitted === "-0" ? "0" : fitted
}

// Whether `token` is short enough to be read as one typed number.
export function fitsTypedNumber(token) {
  return token.length <= MAX_TOKEN_LENGTH
}

// toFixed rounds away IEEE-754 float drift (e.g. "0.1+0.2" evaluates to
// 0.30000000000000004) but, unlike Number/String round-tripping, never
// switches to exponential notation for very small magnitudes — that only
// happens when a number below 1e-6 is converted back through Number()/
// String(). Trimming the padding zeros toFixed leaves behind keeps a
// sub-cent crypto price ("0.00000001") intact instead of rounding it to 0.
// Rounds to 15 significant digits when that only drops float drift (0.1 +
// 0.2, a few units in the last place) and keeps the 16th and 17th digit
// otherwise, so a large amount keeps its cents (12345678901234.25) and a
// tiny exchange rate to BTC (3.8e-10) keeps its digits. Never falls back to
// exponential notation.
export function formatUnroundedAmount(amount) {
  if (amount === 0 || !Number.isFinite(amount)) return amount.toFixed(0)

  const integerDigits = Math.floor(Math.log10(Math.abs(amount))) + 1
  const decimals = Math.min(20, Math.max(0, 15 - integerDigits))
  const driftTolerance = Math.abs(amount) * Number.EPSILON
  let fixed = amount.toFixed(decimals)
  for (let extra = 1; extra <= 2 && Math.abs(Number(fixed) - amount) > driftTolerance; extra++) {
    fixed = amount.toFixed(Math.min(20, decimals + extra))
  }
  return fixed.includes(".") ? fixed.replace(/0+$/, "").replace(/\.$/, "") : fixed
}

const PLAIN_NUMBER = /^([+-]?)(\d*)(?:[.,](\d+))?$/

// A single plain number ("0.123456789012345678", "12,5") as dot text, or null
// for anything else (an expression, grouping). An unrounded field submits
// such text as typed rather than through a JS number, which keeps only about
// 16 significant digits, so a share quantity with 18 decimals is not shortened.
export function plainNumberText(text) {
  const match = typeof text === "string" ? text.trim().match(PLAIN_NUMBER) : null
  if (!match || (match[2] === "" && match[3] === undefined)) return null

  const sign = match[1] === "-" ? "-" : ""
  // ".5" is 0.5.
  const whole = match[2] === "" ? "0" : match[2]
  return match[3] === undefined ? `${sign}${whole}` : `${sign}${whole}.${match[3]}`
}

// Rounds a plain number's text to `precision` decimals, digit by digit, so
// the amount is rounded as written, halves away from zero. toFixed rounds
// the binary value instead: a half the float stores a little below (16.805
// is 16.80499...) rounds down, so 12,505+4,3 gave 16,80; and past about 16
// significant digits it invents digits (0.1 at 18 decimals is
// "0.100000000000000006"). A result that rounds to zero is "0.00", never
// "-0.00".
function roundDecimalText(plain, precision) {
  const negative = plain.startsWith("-")
  const [whole, fraction = ""] = plain.replace(/^[+-]/, "").split(".")
  const padded = fraction.padEnd(precision + 1, "0")
  let units = BigInt(`${whole}${padded.slice(0, precision)}`)
  if (padded[precision] >= "5") units += 1n

  const digits = units.toString().padStart(precision + 1, "0")
  const text =
    precision === 0 ? digits : `${digits.slice(0, -precision)}.${digits.slice(-precision)}`
  return negative && units !== 0n ? `-${text}` : text
}

// A parsed amount rounded to `precision` decimals, as dot text. Rounds the
// number's shortest decimal text ("16.805"), which keeps amounts with many
// digits exact, e.g. 50000000000000.125 to 50000000000000.13.
export function formatFixedAmount(amount, precision) {
  if (!Number.isFinite(amount)) return amount.toFixed(precision)

  const text = plainDecimalText(Math.abs(amount))
  return roundDecimalText(amount < 0 ? `-${text}` : text, precision)
}

// The text a field with `precision` decimals (null: unrounded) submits for
// exact dot text, rounded on its digits: a pasted literal longer than a typed
// number ("0.00499999999999999999999999999999999") still rounds to 0.00.
export function decimalOutputText(text, precision) {
  return precision === null || precision === undefined
    ? unroundedDecimalText(text)
    : roundDecimalText(text, precision)
}

// The text the field submits for an amount read from `raw`: rounded to
// `precision` decimals, or unrounded (null). The bound check, the preview, the
// value written on blur and the submit all use it, so they agree on one value.
export function submittedAmountText(amount, precision, raw, options = {}) {
  return precision === null || precision === undefined
    ? unroundedAmountText(amount, raw, options)
    : fixedAmountText(amount, precision, raw, options)
}

// The amount at `precision` decimals as dot text, rounded on the exact value
// of what was typed: text with more digits than a JS number keeps
// ("1.00499999999999999999999" reads as 1.005) still rounds to 1.00, and so
// does the same text in a group or an expression that does no more than
// carry it ("(1.00499…)", "1.00499…+0"). Pass the options the text was read
// with (its delimiter, its precision for grouping); text it cannot read
// exactly (a repeating division) rounds through its parsed value.
export function fixedAmountText(amount, precision, raw, options = {}) {
  const exact = typeof raw === "string" ? exactAmountText(raw, options) : null
  return exact !== null && Number(exact) === amount
    ? roundDecimalText(exact, precision)
    : formatFixedAmount(amount, precision)
}

// The shortest decimal text of a non-negative finite number, without the
// exponent String() uses below 1e-6 and from 1e21 ("1e-7" is "0.0000001").
function plainDecimalText(magnitude) {
  const [coefficient, exponentText] = String(magnitude).split("e")
  if (exponentText === undefined) return coefficient

  const exponent = Number(exponentText)
  const [lead, rest = ""] = coefficient.split(".")
  const digits = `${lead}${rest}`
  const point = lead.length + exponent
  if (point <= 0) return `0.${"0".repeat(-point)}${digits}`
  if (point >= digits.length) return `${digits}${"0".repeat(point - digits.length)}`
  return `${digits.slice(0, point)}.${digits.slice(point)}`
}

// Formats a parsed amount back into field text, matching whichever decimal
// separator the raw text the user typed actually used. `toFixed` always
// renders a dot (it isn't locale-aware), so without this a comma typed as
// "12,50" would flip back to "12.50" the instant the field is normalized —
// exported as a pure function (no DOM) so the round trip is covered by a
// plain unit test rather than only trusted to work inside a real browser.
export function formatAmountForDisplay(amount, precision, raw, options = {}) {
  const formatted = submittedAmountText(amount, precision, raw, options)
  return typeof raw === "string" && raw.includes(",")
    ? formatted.replace(".", ",")
    : formatted
}

// Derives a decimal-places count from an <input step="..."> attribute (e.g.
// "0.01" -> 2, "1" -> 0, "0.25" -> 2). BTC's step arrives as "1.0e-08", so
// this reads the step's own decimal representation (via toString, including
// its exponent) rather than deriving a power-of-ten count from -log10 —
// log10(0.25) isn't a whole number, so that approach rounded a 0.25 step
// down to 1 decimal place and truncated "1.25" to "1.3". Returns null for
// step="any" (or any other non-positive/non-finite step), matching the
// step="any" fields (trade amount, price, fee) that want an unrounded value
// rather than being truncated to a default that would drop a sub-cent
// crypto price to "0.00". Shared by money_field_controller (its own
// precision-value override takes priority over this) and goal_form_controller
// (which has no such override, only the rendered field's step).
export function precisionFromStep(step) {
  const parsed = Number(step)
  if (!Number.isFinite(parsed) || parsed <= 0) return null

  const [coefficient, exponentText = "0"] = parsed.toString().split("e")
  const [, fraction = ""] = coefficient.split(".")
  return Math.max(0, fraction.length - Number(exponentText))
}

// The money field is a plain text input, so the browser no longer enforces
// the min/max the old type="number" field carried (e.g. min: 0 on a trade's
// price and fee). Checked against the amount as it will be submitted — i.e.
// after rounding to the field's precision — so "0.001" on a 2-decimal field
// with min 0.01 is caught, since it would be submitted as "0.00". Returns
// "min" or "max" for the bound that is violated, or null when the amount is
// within bounds (a missing/non-finite bound is not enforced). Pass the
// typed `raw` text so a plain number is rounded on its own digits, as the
// field submits it (fixedAmountText): "0.0049999999999999999999" is about
// 0.005 as a JS number, which would round to 0.01, but it is sent as 0.00.
export function amountBoundViolation(amount, { min, max, maxDecimals, precision = null, raw, read = {} } = {}) {
  // Compared as exact decimals: through a JS number "99999999999999.001"
  // would equal a 99999999999999 maximum, though that text is what is sent.
  const text = submittedAmountText(amount, precision, raw, read)
  const submitted = decimalOf(text)
  if (Number.isFinite(min) && compareDecimals(submitted, decimalOf(boundText(min))) < 0) return "min"
  if (Number.isFinite(max) && compareDecimals(submitted, decimalOf(boundText(max))) > 0) return "max"
  // More decimals than the column stores (12.345 in a decimal(10, 2) column)
  // would be rounded by the database without a word, so they are refused.
  if (Number.isInteger(maxDecimals) && significantDecimals(text) > maxDecimals) return "decimals"
  return null
}

// The decimals of plain dot text that carry a value ("12.350" has 2).
function significantDecimals(text) {
  const fraction = text.split(".")[1] ?? ""
  return fraction.replace(/0+$/, "").length
}

// Whether exact dot text is past the largest amount a field reads (its
// `limit`, see amountLimit), so text a paste would write is text the field
// reads again.
export function exceedsAmountLimit(text, limit) {
  const magnitude = decimalOf(text.replace(/^-/, ""))
  return compareDecimals(magnitude, decimalOf(boundText(amountLimit(limit)))) > 0
}

// A bound (a JS number from the field's min/max) as plain dot text.
function boundText(bound) {
  const text = plainDecimalText(Math.abs(bound))
  return bound < 0 ? `-${text}` : text
}

function compareDecimals(a, b) {
  const [x, y] = aligned(a, b)
  return x === y ? 0 : x < y ? -1 : 1
}
