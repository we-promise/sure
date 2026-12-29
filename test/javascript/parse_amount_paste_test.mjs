import { readFile } from "node:fs/promises"
import { describe, it } from "node:test"
import assert from "node:assert/strict"

// The parser resolves "utils/parse_locale_float" through the importmap, which
// Node has no equivalent of, so the specifier is rewritten to a file URL and
// the module is imported as written. These cases therefore run the shipped
// parser rather than a copy of it that could drift.
const SOURCE_URL = new URL(
  "../../app/javascript/utils/parse_amount_paste.js",
  import.meta.url,
)
const PARSE_LOCALE_FLOAT_URL = new URL(
  "../../app/javascript/utils/parse_locale_float.js",
  import.meta.url,
)

const EVALUATE_AMOUNT_EXPRESSION_URL = new URL(
  "../../app/javascript/utils/evaluate_amount_expression.js",
  import.meta.url,
)

const source = (await readFile(SOURCE_URL, "utf8"))
  .replace('"utils/parse_locale_float"', JSON.stringify(PARSE_LOCALE_FLOAT_URL.href))
  .replace(
    '"utils/evaluate_amount_expression"',
    JSON.stringify(EVALUATE_AMOUNT_EXPRESSION_URL.href),
  )

const { default: evaluateAmountExpression, exactAmountText } = await import(EVALUATE_AMOUNT_EXPRESSION_URL)

const { default: parseAmountPaste, readAmountPaste, typingReads } = await import(
  `data:text/javascript;base64,${Buffer.from(source).toString("base64")}`
)

describe("parseAmountPaste", () => {
  describe("parses plain and locale-formatted amounts", () => {
    it('parses "20,000 " as 20000', () => {
      assert.equal(parseAmountPaste("20,000 "), 20000)
    })

    it('parses "1.234,56" as 1234.56', () => {
      assert.equal(parseAmountPaste("1.234,56"), 1234.56)
    })

    it('parses "1 234.56" as 1234.56', () => {
      assert.equal(parseAmountPaste("1 234.56"), 1234.56)
    })

    it('parses "0.00001234" as 0.00001234', () => {
      assert.equal(parseAmountPaste("0.00001234"), 0.00001234)
    })
  })

  describe("reads every grouping shape, the same way as typing", () => {
    const at = (text, options = {}) => parseAmountPaste(text, options)

    it("reads Indian grouping, with or without a symbol, sign or decimals", () => {
      for (const precision of [2, 3, undefined]) {
        assert.equal(at("1,00,000", { precision }), 100000)
        assert.equal(at("\u20b915,00,000", { precision }), 1500000)
        assert.equal(at("-\u20b91,00,000", { precision }), -100000)
        assert.equal(at("(\u20b91,00,000)", { precision }), -100000)
        assert.equal(at("1,00,000.50", { precision }), 100000.5)
        assert.equal(at("12,34,567.89", { precision }), 1234567.89)
      }
      assert.equal(at("1,00,000", { precision: 0 }), 100000)
    })

    it("reads thousands grouping with either separator, in any currency", () => {
      for (const separator of [".", ",", undefined]) {
        assert.equal(at("1.500.000", { separator, precision: 2 }), 1500000)
        assert.equal(at("1,500,000", { separator, precision: 2 }), 1500000)
        assert.equal(at("1.500.000,50", { separator, precision: 2 }), 1500000.5)
        assert.equal(at("12.345.678", { separator, precision: 3 }), 12345678)
      }
      assert.equal(at("1,234.56", { separator: ",", precision: 2 }), 1234.56)
      assert.equal(at("1.500.000", { precision: 0 }), 1500000)
    })

    it("reads space grouping", () => {
      assert.equal(at("1 234,56", { precision: 2 }), 1234.56)
      assert.equal(at("1 234.56", { precision: 2 }), 1234.56)
      assert.equal(at("1 234 567", { precision: 2 }), 1234567)
      assert.equal(at("1\u00a0234\u00a0567", { precision: 2 }), 1234567)
    })

    it("refuses a shape that does not group properly", () => {
      for (const text of ["1.50.000", "1.00.000", "1,5.25", "1,00.000,50", "1.234.56", "1,0,00", "1 2 3",
        "1.5.0", "0.500.000", "1 23,45", "1.234,5.6"]) {
        for (const precision of [2, 3]) assert.equal(at(text, { separator: ",", precision }), null, text)
      }
    })

    // Paste and typing side by side, with the options the money field hands
    // each reader for a currency: paste gets the currency's decimal separator,
    // typing its precision and thousands delimiter.
    const FIELDS = {
      USD: { paste: { separator: ".", precision: 2 }, typed: { precision: 2, delimiter: "," } },
      EUR: { paste: { separator: ",", precision: 2 }, typed: { precision: 2, delimiter: "." } },
      KWD: { paste: { separator: ".", precision: 3 }, typed: { precision: 3, delimiter: "," } },
      JPY: { paste: { separator: ".", precision: 0 }, typed: { precision: 0, delimiter: "," } },
      PYG: { paste: { separator: ",", precision: 0 }, typed: { precision: 0, delimiter: "." } },
    }
    const GROUPED = ["1,00,000", "15,00,000", "1.500.000", "1,500,000", "12.345.678", "1,234", "1.234"]
    const PLAIN = ["12,50", "12.50", "-12.50", "+12,5", "0,5", "1500"]

    it("pastes every shape typing reads as typing reads it", () => {
      for (const [currency, { paste, typed }] of Object.entries(FIELDS)) {
        const shapes = typed.precision === 0 ? GROUPED : PLAIN
        for (const text of shapes) {
          const typedValue = evaluateAmountExpression(text, typed)
          assert.notEqual(typedValue, null, `${currency} ${text} is typed`)
          assert.equal(at(text, paste), typedValue, `${currency} ${text}`)
        }
      }
    })

    it("reads grouping typing cannot enter in a decimal field", () => {
      // Typing is stricter here: guardSeparator blocks a second separator in
      // one number and a space ends it, so these shapes only arrive by paste.
      for (const [currency, { paste, typed }] of Object.entries(FIELDS)) {
        if (typed.precision === 0) continue
        for (const text of ["1,00,000", "12,34,567.89", "1.500.000", "1,500,000.50", "1 234 567"]) {
          assert.equal(evaluateAmountExpression(text, typed), null, `${currency} ${text} is not typed`)
          assert.notEqual(at(text, paste), null, `${currency} ${text} is pasted`)
        }
      }
    })

    it("settles the one ambiguous shape with the currency only when pasted", () => {
      // "1,234" in a decimal field: typed, a single separator is the decimal
      // point; pasted (from a statement), the currency's separator decides.
      assert.equal(evaluateAmountExpression("1,234", FIELDS.USD.typed), 1.234)
      assert.equal(at("1,234", FIELDS.USD.paste), 1234)
      assert.equal(evaluateAmountExpression("1,234", FIELDS.EUR.typed), 1.234)
      assert.equal(at("1,234", FIELDS.EUR.paste), 1.234)
    })

    it("leaves a plain decimal and the one ambiguous shape as they were", () => {
      assert.equal(at("12,50", { separator: ",", precision: 2 }), 12.5)
      assert.equal(at("12.50", { separator: ".", precision: 2 }), 12.5)
      assert.equal(at("1,234", { separator: ".", precision: 2 }), 1234)
      assert.equal(at("1,234", { separator: ",", precision: 3 }), 1.234)
    })
  })

  describe("strips currency symbols", () => {
    it('parses "$1,234.56" as 1234.56', () => {
      assert.equal(parseAmountPaste("$1,234.56"), 1234.56)
    })

    it('parses "1,234.56 €" as 1234.56', () => {
      assert.equal(parseAmountPaste("1,234.56 €"), 1234.56)
    })

    it('parses "£99.99" as 99.99', () => {
      assert.equal(parseAmountPaste("£99.99"), 99.99)
    })

    it('parses "₹500" as 500', () => {
      assert.equal(parseAmountPaste("₹500"), 500)
    })

    it('parses "¥1,200" as 1200', () => {
      assert.equal(parseAmountPaste("¥1,200"), 1200)
    })
  })

  describe("handles negatives", () => {
    it("reads a typographic minus or an en dash as a minus, once", () => {
      assert.equal(parseAmountPaste("\u221212.50"), -12.5)
      assert.equal(parseAmountPaste("\u201312.50"), -12.5)
      assert.equal(parseAmountPaste("\u2212\u20ac12"), -12)
      assert.equal(parseAmountPaste("\u20ac \u22121.234,56"), -1234.56)
      assert.equal(parseAmountPaste("\u2212\u221212"), null)
      assert.equal(parseAmountPaste("\u2212(12)"), -12)
      assert.equal(parseAmountPaste("\u2212$(12)"), null)
    })

    it("reads every one-sign shape and refuses every two-sign one", () => {
      const one = { "-12": -12, "+12": 12, "- 12": -12, "+ 12": 12, "(12)": 12, "+(12)": 12, "-(12)": -12,
        "(-12)": -12, "($12)": -12, "$(12)": -12, "$-12": -12, "-$12": -12, "+$12": 12, "$+12": 12,
        "(1,200.00)": -1200 }
      for (const [text, amount] of Object.entries(one)) assert.equal(parseAmountPaste(text), amount, text)
      // Typing reads "+(-12)" as -12 and "-(-12)" as 12, so a paste does too.
      assert.equal(parseAmountPaste("+(-12)"), -12)
      assert.equal(parseAmountPaste("-(-12)"), 12)
      for (const text of ["--12", "-+12", "+-12", "-$(12)", "-(1,200.00)", "($-12)", "$-(12)"]) {
        assert.equal(parseAmountPaste(text), null, text)
      }
    })

    it("reads accounting parentheses as the one minus, with a plus or the symbol around them", () => {
      assert.equal(parseAmountPaste("($12)"), -12)
      assert.equal(parseAmountPaste("+$(12)"), -12)
      assert.equal(parseAmountPaste("+(1,200.00)"), -1200)
      assert.equal(parseAmountPaste("-$(12)"), null)
    })

    it("reads every bracket as the accounting minus where typing reads none", () => {
      const plain = { typedGroups: false }
      const one = { "(12)": -12, "+(12)": -12, "($12)": -12, "(1,200.00)": -1200, "( 12 )": -12 }
      for (const [text, amount] of Object.entries(one)) assert.equal(parseAmountPaste(text, plain), amount, text)
      for (const text of ["-(12)", "(-12)", "-$(12)", "+(-12)"]) {
        assert.equal(parseAmountPaste(text, plain), null, text)
      }
    })

    it('parses "-45.20" as -45.2', () => {
      assert.equal(parseAmountPaste("-45.20"), -45.2)
    })

    it('parses "(1,200.00)" as -1200', () => {
      assert.equal(parseAmountPaste("(1,200.00)"), -1200)
    })

    it('parses "$-500" as -500', () => {
      assert.equal(parseAmountPaste("$-500"), -500)
    })

    it('parses "-$500" as -500', () => {
      assert.equal(parseAmountPaste("-$500"), -500)
    })

    it('parses "$(1,200.00)" as -1200', () => {
      assert.equal(parseAmountPaste("$(1,200.00)"), -1200)
    })

    it('parses "(1,200.00) €" as -1200', () => {
      assert.equal(parseAmountPaste("(1,200.00) €"), -1200)
    })
  })

  describe("rejects text that is not an amount (returns null)", () => {
    it("rejects a doubled sign", () => {
      assert.equal(parseAmountPaste("--12"), null)
      assert.equal(parseAmountPaste("-+12"), null)
      assert.equal(parseAmountPaste("+-12"), null)
      // A group typing reads keeps both of its signs, as typed.
      assert.equal(parseAmountPaste("-(-12)"), 12)
      assert.equal(parseAmountPaste("+(-12)"), -12)
      // Where typing reads no brackets, they are a second minus.
      assert.equal(parseAmountPaste("-(-12)", { typedGroups: false }), null)
      assert.equal(parseAmountPaste("+(-12)", { typedGroups: false }), null)
      // A group typing reads keeps its one sign.
      assert.equal(parseAmountPaste("(-12)"), -12)
      assert.equal(parseAmountPaste("-(12)"), -12)
      // One sign on either side of the symbol is still read.
      assert.equal(parseAmountPaste("$-500"), -500)
      assert.equal(parseAmountPaste("-$500"), -500)
      assert.equal(parseAmountPaste("+12.50"), 12.5)
    })

    it('rejects "abc"', () => {
      assert.equal(parseAmountPaste("abc"), null)
    })

    it('rejects ""', () => {
      assert.equal(parseAmountPaste(""), null)
    })

    it('rejects "   "', () => {
      assert.equal(parseAmountPaste("   "), null)
    })

    it('rejects "12/31/2025"', () => {
      assert.equal(parseAmountPaste("12/31/2025"), null)
    })

    it('rejects "-"', () => {
      assert.equal(parseAmountPaste("-"), null)
    })

    it("rejects null", () => {
      assert.equal(parseAmountPaste(null), null)
    })

    it("rejects undefined", () => {
      assert.equal(parseAmountPaste(undefined), null)
    })

    it('rejects "memo 500"', () => {
      assert.equal(parseAmountPaste("memo 500"), null)
    })

    it('rejects "500 memo"', () => {
      assert.equal(parseAmountPaste("500 memo"), null)
    })

    it('rejects "fee 500"', () => {
      assert.equal(parseAmountPaste("fee 500"), null)
    })

    it('rejects "500 tax"', () => {
      assert.equal(parseAmountPaste("500 tax"), null)
    })

    it('rejects "TAX 500"', () => {
      assert.equal(parseAmountPaste("TAX 500"), null)
    })

    it('rejects "500 TAX"', () => {
      assert.equal(parseAmountPaste("500 TAX"), null)
    })

    it('rejects "*** 500"', () => {
      assert.equal(parseAmountPaste("*** 500"), null)
    })

    it('rejects "500 ***"', () => {
      assert.equal(parseAmountPaste("500 ***"), null)
    })

    it('rejects "R$ 1.234,56", since a lettered marker cannot be told from prose', () => {
      assert.equal(parseAmountPaste("R$ 1.234,56"), null)
    })

    it('rejects "USD 500", since a lettered code cannot be told from prose', () => {
      assert.equal(parseAmountPaste("USD 500"), null)
    })

    it('rejects "1,234.56 EUR", since a lettered code cannot be told from prose', () => {
      assert.equal(parseAmountPaste("1,234.56 EUR"), null)
    })
  })

  describe("settles a single separator before three digits with the currency's separator", () => {
    it('parses "1,234" as 1.234 for a comma-decimal currency', () => {
      assert.equal(parseAmountPaste("1,234", { separator: "," }), 1.234)
    })

    it('parses "1,234" as 1234 for a dot-decimal currency', () => {
      assert.equal(parseAmountPaste("1,234", { separator: "." }), 1234)
    })

    it('parses "1.234" as 1234 for a comma-decimal currency', () => {
      assert.equal(parseAmountPaste("1.234", { separator: "," }), 1234)
    })

    it('parses "1.234" as 1.234 for a dot-decimal currency', () => {
      assert.equal(parseAmountPaste("1.234", { separator: "." }), 1.234)
    })

    it('parses "€1,234" as 1.234 for a comma-decimal currency', () => {
      assert.equal(parseAmountPaste("€1,234", { separator: "," }), 1.234)
    })

    it('parses "-1,234" as -1.234 for a comma-decimal currency', () => {
      assert.equal(parseAmountPaste("-1,234", { separator: "," }), -1.234)
    })

    it('parses "1,234" as 1234 without a separator hint', () => {
      assert.equal(parseAmountPaste("1,234"), 1234)
    })
  })

  describe("ignores the currency's separator when the paste is unambiguous", () => {
    it('parses "$1,234.56" as 1234.56 for a comma-decimal currency', () => {
      assert.equal(parseAmountPaste("$1,234.56", { separator: "," }), 1234.56)
    })

    it('parses "1.234,56" as 1234.56 for a dot-decimal currency', () => {
      assert.equal(parseAmountPaste("1.234,56", { separator: "." }), 1234.56)
    })

    it('parses "1,234,567" as 1234567 for a comma-decimal currency', () => {
      assert.equal(parseAmountPaste("1,234,567", { separator: "," }), 1234567)
    })

    it('parses "1,5" as 1.5 for a dot-decimal currency', () => {
      assert.equal(parseAmountPaste("1,5", { separator: "." }), 1.5)
    })

    it('parses "1.5" as 1.5 for a comma-decimal currency', () => {
      assert.equal(parseAmountPaste("1.5", { separator: "," }), 1.5)
    })

    it('parses "1,2345" as 1.2345 for a dot-decimal currency', () => {
      assert.equal(parseAmountPaste("1,2345", { separator: "." }), 1.2345)
    })
  })

  describe("dot-grouped whole amounts in decimal fields", () => {
    // Two or more dots with no comma can only be grouping when "." is not the
    // field's decimal separator, so the amount is read whole instead of being
    // cut at the second dot by the float fallback.
    const eur = { separator: ",", precision: 2 }
    const usd = { separator: ".", precision: 2 }

    it('parses "1.234.567" as 1234567', () => {
      assert.equal(parseAmountPaste("1.234.567", eur), 1234567)
    })

    it('parses "-€1.234.567" as -1234567', () => {
      assert.equal(parseAmountPaste("-€1.234.567", eur), -1234567)
    })

    it("leaves uneven dot groups to the browser instead of truncating them", () => {
      assert.equal(parseAmountPaste("1.234.56", eur), null)
      assert.equal(parseAmountPaste("1.23.456", eur), null)
    })

    it("reads valid dot groups like typed input and rejects uneven groups", () => {
      assert.equal(parseAmountPaste("1.234.567", usd), 1234567)
      assert.equal(parseAmountPaste("1.234.56", usd), null)
    })

    it("handles long multi-dot input with a trailing comma in linear time", () => {
      const start = performance.now()
      const result = parseAmountPaste(`1${".".repeat(2000)},00`, eur)
      // Invalid grouping must not silently collapse to a different amount.
      assert.equal(result, null)
      assert.ok(performance.now() - start < 500)
    })
  })

  describe("rejects multi-cell pastes rather than joining them", () => {
    it('rejects "100\\t200"', () => {
      assert.equal(parseAmountPaste("100\t200"), null)
    })

    it('rejects "1,234.56\\t500"', () => {
      assert.equal(parseAmountPaste("1,234.56\t500"), null)
    })

    it('rejects "100\\n200"', () => {
      assert.equal(parseAmountPaste("100\n200"), null)
    })

    it('still parses "1\\u00a0234,56" as 1234.56, since a no-break space groups digits', () => {
      assert.equal(parseAmountPaste("1\u00a0234,56"), 1234.56)
    })
  })

  describe("whole-number fields (precision 0, e.g. PYG, CLP, JPY)", () => {
    // Same rule as typing into the field: a dot or comma is grouping, so a
    // value means the same pasted as typed. The currency's separator hint
    // must not turn "1,500" into 1.5 (PYG's separator is ",").
    const pyg = { separator: ",", precision: 0 }
    const jpy = { separator: ".", precision: 0 }

    it('parses "150.000.000" as 150000000', () => {
      assert.equal(parseAmountPaste("150.000.000", pyg), 150000000)
    })

    it('parses "₲ 1.500.000" as 1500000', () => {
      assert.equal(parseAmountPaste("₲ 1.500.000", pyg), 1500000)
    })

    it('parses "-₲ 1.500" as -1500', () => {
      assert.equal(parseAmountPaste("-₲ 1.500", pyg), -1500)
    })

    it("reads a pasted amount the same as a typed one", () => {
      const whole = { precision: 0 }
      assert.equal(parseAmountPaste("1.000", jpy), evaluateAmountExpression("1.000", whole))
      assert.equal(parseAmountPaste("1,500", pyg), evaluateAmountExpression("1,500", whole))
    })

    it("leaves a non-grouped separator to the browser instead of rounding it", () => {
      assert.equal(parseAmountPaste("1.5", pyg), null)
      assert.equal(parseAmountPaste("$1,234.56", jpy), null)
    })

    it("accepts a zero cents part on a whole amount", () => {
      assert.equal(parseAmountPaste("₲ 150.000.000,00", pyg), 150000000)
      assert.equal(parseAmountPaste("¥1,000.00", jpy), 1000)
    })

    it("still parses plain and space-grouped integers", () => {
      assert.equal(parseAmountPaste("1500000", pyg), 1500000)
      assert.equal(parseAmountPaste("1 500 000", pyg), 1500000)
    })

    it("accepts a space-grouped amount with zero cents", () => {
      assert.equal(parseAmountPaste("1 234,00", jpy), 1234)
      assert.equal(parseAmountPaste("1\u00a0234,00", jpy), 1234)
      assert.equal(parseAmountPaste("1\u202f234\u202f567.00", pyg), 1234567)
    })

    it("accepts Indian grouping, as formatted for Indian locales", () => {
      assert.equal(parseAmountPaste("¥1,00,000", jpy), 100000)
      assert.equal(parseAmountPaste("¥12,34,567.00", jpy), 1234567)
    })

    it("rejects a leading zero group", () => {
      assert.equal(parseAmountPaste("0.500", jpy), null)
      assert.equal(parseAmountPaste("¥01,00,000", jpy), null)
    })

    it("still rejects mixed or uneven grouping", () => {
      assert.equal(parseAmountPaste("1 234.567", jpy), null)
      assert.equal(parseAmountPaste("1 234,5", jpy), null)
      assert.equal(parseAmountPaste("1.00.000", pyg), null)
      assert.equal(parseAmountPaste("1,00,00", jpy), null)
    })
  })
})

describe("parentheses read the way typing reads them", () => {
  // The options the money field hands the paste parser and the typed reader
  // for each currency.
  const CURRENCIES = {
    USD: { paste: { separator: ".", precision: 2 }, typed: { precision: 2, delimiter: "," } },
    EUR: { paste: { separator: ",", precision: 2 }, typed: { precision: 2, delimiter: "." } },
    JPY: { paste: { separator: ".", precision: 0 }, typed: { precision: 0, delimiter: "," } },
  }

  for (const [currency, { paste, typed }] of Object.entries(CURRENCIES)) {
    it(`pastes a group typing reads as typing reads it in ${currency}`, () => {
      for (const text of ["(25)", "+(25)", "( 25 )", "-(25)", "(-25)", "+( 25 )", "-( 25 )"]) {
        assert.equal(parseAmountPaste(text, paste), evaluateAmountExpression(text, typed), `${currency} ${text}`)
      }
      assert.equal(parseAmountPaste("(25)", paste), 25)
      assert.equal(parseAmountPaste("( 25 )", paste), 25)
    })

    it(`keeps parentheses with a currency symbol negative in ${currency}`, () => {
      for (const text of ["$(25)", "($25)", "(25) €", "€ (25)", "(€25)"]) {
        assert.equal(parseAmountPaste(text, paste), -25, `${currency} ${text}`)
      }
      // A minus and accounting parentheses are two signs.
      assert.equal(parseAmountPaste("-$(25)", paste), null)
    })
  }

  it("pastes a decimal group as typed, in either separator", () => {
    for (const currency of ["USD", "EUR"]) {
      const { paste, typed } = CURRENCIES[currency]
      for (const text of ["(25.50)", "(25,50)", "+(25.50)", "( 25.50 )", "(0.5)"]) {
        const value = parseAmountPaste(text, paste)
        assert.equal(value, evaluateAmountExpression(text, typed), `${currency} ${text}`)
        assert.ok(value > 0, `${currency} ${text}`)
      }
    }
  })

  it("keeps parentheses around grouped thousands negative", () => {
    const { USD, EUR, JPY } = CURRENCIES
    assert.equal(parseAmountPaste("(1,200.00)", USD.paste), -1200)
    assert.equal(parseAmountPaste("(1,200)", USD.paste), -1200)
    assert.equal(parseAmountPaste("(1 200.00)", USD.paste), -1200)
    assert.equal(parseAmountPaste("(1.200,00)", EUR.paste), -1200)
    assert.equal(parseAmountPaste("(1.200)", EUR.paste), -1200)
    assert.equal(parseAmountPaste("(1 200,00)", EUR.paste), -1200)
    assert.equal(parseAmountPaste("(1,200)"), -1200)
    // A whole-number field reads grouping when typed too, so there the
    // brackets are a group: copying "(1,200)" or "(1500.00)" keeps 1200/1500.
    assert.equal(parseAmountPaste("(1,200)", JPY.paste), 1200)
    assert.equal(parseAmountPaste("(1.200)", JPY.paste), 1200)
    assert.equal(parseAmountPaste("(1500.00)", JPY.paste), 1500)
    assert.equal(parseAmountPaste("\u00a5(1,200)", JPY.paste), -1200)
  })

  it("keeps a single separator the currency reads as decimal a positive group", () => {
    assert.equal(parseAmountPaste("(1.200)", CURRENCIES.USD.paste), 1.2)
    assert.equal(parseAmountPaste("(1,200)", CURRENCIES.EUR.paste), 1.2)
  })

  it("leaves unbalanced or nested brackets to the browser", () => {
    for (const text of ["(25", "25)", "(25)(3)", "()"]) {
      assert.equal(parseAmountPaste(text, CURRENCIES.USD.paste), null, text)
    }
  })
})

describe("parentheses around a grouping shape this paste reads", () => {
  const USD = { separator: ".", precision: 2 }
  const EUR = { separator: ",", precision: 2 }

  it("keeps Indian and other thousands grouping in parentheses negative", () => {
    assert.equal(parseAmountPaste("(1,00,000)", USD), -100000)
    assert.equal(parseAmountPaste("(1,00,000.50)", USD), -100000.5)
    assert.equal(parseAmountPaste("(12,34,567.89)", USD), -1234567.89)
    assert.equal(parseAmountPaste("₹(1,00,000)", USD), -100000)
    assert.equal(parseAmountPaste("(1 234,56)", EUR), -1234.56)
    assert.equal(parseAmountPaste("(1.234.567)", EUR), -1234567)
  })

  it("reads the same shapes without parentheses as positive", () => {
    assert.equal(parseAmountPaste("1,00,000", USD), 100000)
    assert.equal(parseAmountPaste("12,34,567.89", USD), 1234567.89)
  })

  it("still pastes an ungrouped group as typing reads it", () => {
    assert.equal(parseAmountPaste("(25)", USD), 25)
    assert.equal(parseAmountPaste("(25,50)", EUR), 25.5)
  })
})

// Pasting gives what typing gives: every text typing reads, built from signs,
// brackets, separators and leading zeros, pastes to the same value and the
// same exact digits, in currencies with 2, 3 and 0 decimals and in an
// unrounded (step="any") field. The one exception is the shape the currency
// reads as grouping ("1,234" in USD), asserted on its own below.
describe("paste and typing agree on every text typing reads", () => {
  const FIELDS = {
    USD: { paste: { separator: ".", precision: 2 }, typed: { precision: 2, delimiter: "," } },
    EUR: { paste: { separator: ",", precision: 2 }, typed: { precision: 2, delimiter: "." } },
    KWD: { paste: { separator: ".", precision: 3 }, typed: { precision: 3, delimiter: "," } },
    JPY: { paste: { separator: ".", precision: 0 }, typed: { precision: 0, delimiter: "," } },
    PYG: { paste: { separator: ",", precision: 0 }, typed: { precision: 0, delimiter: "." } },
    any: { paste: { precision: null }, typed: { precision: null, delimiter: "" } },
  }
  const NUMBERS = ["25", "0", "0,125", "0.125", "0,5", "25,50", "25.50", "12,5", "1500", "1500.00", "1500,00",
    "1,200", "1.200", "1.500.000", "1,500,000", "1,00,000", "007", "0,0049999999999999999999"]
  const SHAPES = ["x", "+x", "-x", "(x)", "( x )", "((x))", "-(x)", "+(x)", "(-x)", "(+x)", "-(-x)", "+(-x)", "-(+x)",
    "-((-x))", " x ", "- x", "(- x)"]

  for (const [name, { paste, typed }] of Object.entries(FIELDS)) {
    it(`in ${name}`, () => {
      let compared = 0
      for (const number of NUMBERS) {
        for (const shape of SHAPES) {
          const text = shape.replace("x", number)
          const typedValue = evaluateAmountExpression(text, typed)
          if (typedValue === null) continue
          const grouping = paste.precision !== 0 && /^[1-9]\d{0,2}[.,]\d{3}$/.test(number) && !number.includes(paste.separator ?? ".")
          if (grouping) continue
          const pasted = readAmountPaste(text, { ...paste, read: typed })
          assert.ok(pasted, `${name} ${text} pastes`)
          assert.equal(pasted.value, typedValue, `${name} ${text}`)
          // The same digits, not only the same float: "0,0049999999999999999999"
          // must keep the digits that round it to 0.00.
          assert.equal(pasted.text, exactAmountText(text, typed), `${name} ${text} text`)
          compared++
        }
      }
      assert.ok(compared > 50, `${name} compared ${compared}`)
    })
  }

  it("leaves an expression with a trailing decimal separator to the browser", () => {
    const { paste, typed } = FIELDS.USD
    for (const text of ["12.+4", "12,+4", "12.-4", "12.*4", "(12.)+4"]) {
      assert.equal(readAmountPaste(text, { ...paste, read: typed }), null, text)
    }
    // A sign is not an operator.
    assert.equal(readAmountPaste("-25.", { ...paste, read: typed }).value, -25)
  })

  it("reads -(-25) and other double signs as typing does", () => {
    const { paste, typed } = FIELDS.USD
    assert.equal(parseAmountPaste("-(-25)", { ...paste, read: typed }), 25)
    assert.equal(parseAmountPaste("-((-25))", { ...paste, read: typed }), 25)
    assert.equal(parseAmountPaste("+(-25)", { ...paste, read: typed }), -25)
  })

  it("never reads a leading 0 before a separator as grouping", () => {
    for (const [name, { paste, typed }] of Object.entries(FIELDS)) {
      if (paste.precision === 0) continue
      assert.equal(parseAmountPaste("(0,125)", { ...paste, read: typed }), 0.125, name)
      assert.equal(parseAmountPaste("$(0,125)", { ...paste, read: typed }), -0.125, name)
      assert.equal(parseAmountPaste("$0.125", { ...paste, read: typed }), 0.125, name)
    }
  })

  it("keeps the currency's grouping for the one shape typing reads as a decimal", () => {
    const { USD, EUR } = FIELDS
    assert.equal(parseAmountPaste("20,000", { ...USD.paste, read: USD.typed }), 20000)
    assert.equal(parseAmountPaste("(1,200)", { ...USD.paste, read: USD.typed }), -1200)
    assert.equal(parseAmountPaste("1.234", { ...EUR.paste, read: EUR.typed }), 1234)
    // The currency's own decimal point reads as typed.
    assert.equal(parseAmountPaste("(1.200)", { ...USD.paste, read: USD.typed }), 1.2)
  })

  it("returns the exact digits of a literal longer than a typed number", () => {
    const literal = "0.00499999999999999999999999999999999"
    assert.deepEqual(readAmountPaste(literal, FIELDS.USD.paste), { value: 0.005, text: literal, decimal: "." })
    assert.equal(readAmountPaste("-$1,234.5600", FIELDS.USD.paste).text, "-1234.5600")
    assert.equal(readAmountPaste("(1 234,50)", FIELDS.EUR.paste).text, "-1234.50")
  })

  // ("x" between numbers is the multiply sign, so "0x10" is 0×10, not hex.)
  it("never reads letters or an exponent, pasted or typed", () => {
    for (const [name, { paste, typed }] of Object.entries(FIELDS)) {
      for (const text of ["1e3", "1E-7", "1e+3", "12abc", "e5", "(1e3)", "-1e3", "$1e3", "Infinity", "NaN"]) {
        assert.equal(evaluateAmountExpression(text, typed), null, `${name} typed ${text}`)
        assert.equal(readAmountPaste(text, { ...paste, read: typed }), null, `${name} pasted ${text}`)
      }
    }
  })

  it("keeps the decimal point a paste was written with", () => {
    assert.equal(readAmountPaste("12,505", { ...FIELDS.EUR.paste, read: FIELDS.EUR.typed }).decimal, ",")
    assert.equal(readAmountPaste("1.234,56", FIELDS.EUR.paste).decimal, ",")
    assert.equal(readAmountPaste("$1,234.56", FIELDS.USD.paste).decimal, ".")
    assert.equal(readAmountPaste("1500", FIELDS.USD.paste).decimal, ".")
  })

  it("leaves a statement amount past the largest amount to the browser", () => {
    for (const text of ["$123456789012345678", "1,234,567,890,123,456.50", "(100,000,000,000,000)"]) {
      assert.equal(readAmountPaste(text, FIELDS.USD.paste), null, text)
    }
    assert.equal(readAmountPaste("$99,999,999,999,999", FIELDS.USD.paste).text, "99999999999999")
  })

  it("leaves an expression to the browser", () => {
    for (const text of ["12+4", "(25)+(3)", "2*(3+4)", "12x4", "-(12-4)"]) {
      assert.equal(readAmountPaste(text, FIELDS.USD.paste), null, text)
    }
  })
})

describe("a field's raised limit on the paste path", () => {
  it("pastes grouped thousands a share quantity field types", () => {
    const quantity = { precision: null, read: { precision: null, delimiter: "", limit: 9007199254740991 } }
    assert.equal(readAmountPaste("100,000,000,000,000", quantity).text, "100000000000000")
    assert.equal(readAmountPaste("100000000000000", quantity).value, 100000000000000)
    assert.equal(readAmountPaste("100,000,000,000,000", { precision: null }), null)
  })
})

describe("a statement paste refused with two minuses", () => {
  it("is one typing would read otherwise, so the field refuses it outright", () => {
    const usd = { separator: ".", precision: 2, read: { precision: 2, delimiter: "," } }
    for (const text of ["-(1,200)", "(-1,200)", "-$(1,200)"]) {
      assert.equal(readAmountPaste(text, usd), null, text)
    }
    assert.equal(typingReads("-(1,200)", usd), true)
    assert.equal(typingReads("(-1,200)", usd), true)
    assert.equal(typingReads("-$(1,200)", usd), false)
    assert.equal(typingReads("12+4", usd), false)
  })
})

describe("grouping shapes a statement writes, on their own", () => {
  const EUR = { separator: ",", precision: 2 }
  const USD = { separator: ".", precision: 2 }
  it("reads every proper grouping and refuses a broken one", () => {
    assert.equal(parseAmountPaste("1.234.567", EUR), 1234567)
    assert.equal(parseAmountPaste("1.234.567,89", EUR), 1234567.89)
    assert.equal(parseAmountPaste("1,234,567", USD), 1234567)
    assert.equal(parseAmountPaste("1,00,000", USD), 100000)
    assert.equal(parseAmountPaste("12,34,567.89", USD), 1234567.89)
    assert.equal(parseAmountPaste("1 234 567", EUR), 1234567)
    for (const text of ["1.50.000", "1,5.25", "1.234.56", "1 2 3"]) assert.equal(parseAmountPaste(text, EUR), null, text)
  })
})
