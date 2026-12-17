import { describe, it } from "node:test"
import assert from "node:assert/strict"

// Runs the shipped module directly, matching the other test/javascript files
// in this directory.
const MODULE_URL = new URL(
  "../../app/javascript/utils/evaluate_amount_expression.js",
  import.meta.url,
)

const {
  default: evaluateAmountExpression,
  amountBoundViolation,
  formatFixedAmount,
  formatAmountForDisplay,
  fixedAmountText,
  hasWholeNumberGrouping,
  plainNumberText,
  isAmountExpression,
  precisionFromStep,
  exactAmountText,
  formatUnroundedAmount,
  unroundedAmountText,
  decimalOutputText,
  submittedAmountText,
  unroundedDecimalText,
  parseGroupedWholeNumber,
  exceedsAmountLimit,
  readTypedAmount,
} = await import(MODULE_URL)

describe("evaluateAmountExpression", () => {
  describe("plain amounts (no operator)", () => {
    it("parses a dot-decimal amount", () => {
      assert.equal(evaluateAmountExpression("12.50"), 12.5)
    })

    it("parses a comma-decimal amount", () => {
      assert.equal(evaluateAmountExpression("12,50"), 12.5)
    })

    it("parses a plain integer", () => {
      assert.equal(evaluateAmountExpression("100"), 100)
    })

    it("parses a negative amount", () => {
      assert.equal(evaluateAmountExpression("-12.50"), -12.5)
    })

    it("parses zero", () => {
      assert.equal(evaluateAmountExpression("0"), 0)
    })

    it("parses a leading-zero decimal", () => {
      assert.equal(evaluateAmountExpression("0.5"), 0.5)
      assert.equal(evaluateAmountExpression("0,5"), 0.5)
    })

    it("parses a trailing separator with no digits after it", () => {
      assert.equal(evaluateAmountExpression("12."), 12)
      assert.equal(evaluateAmountExpression("12,"), 12)
    })
  })

  describe("a single separator is always the decimal point (iOS bug report)", () => {
    // Someone typing digit by digit never adds a thousands separator, so
    // there's no ambiguity to resolve here — a lone comma or dot is always
    // the decimal point, however many digits follow it.
    it("reads a 3-decimal comma amount as a decimal, not thousands", () => {
      assert.equal(evaluateAmountExpression("10,321"), 10.321)
    })

    it("reads a 1-decimal comma amount correctly", () => {
      assert.equal(evaluateAmountExpression("10,3"), 10.3)
    })

    it("reads a 4-decimal comma amount correctly", () => {
      assert.equal(evaluateAmountExpression("10,3210"), 10.321)
    })

    it("still reads the classic 2-decimal comma case correctly", () => {
      assert.equal(evaluateAmountExpression("256,54"), 256.54)
    })

    it("reads a 3-digit comma amount as a decimal even though it looks like a thousands group", () => {
      assert.equal(evaluateAmountExpression("1,234"), 1.234)
      assert.equal(evaluateAmountExpression("12,345"), 12.345)
    })
  })

  describe("thousands grouping is not supported while typing — only when pasting", () => {
    // Grouping is a paste-only concern (parse_amount_paste.js/
    // parseLocaleFloat, unchanged by this module): pasted statement data is
    // often grouped, but nobody types a grouping separator digit by digit.
    // Anything with more than one comma/dot, in any combination, is
    // rejected outright rather than guessed at.
    it("rejects a repeated comma", () => {
      assert.equal(evaluateAmountExpression("1,234,567"), null)
    })

    it("rejects a repeated dot", () => {
      assert.equal(evaluateAmountExpression("1.234.567"), null)
    })

    it("rejects dot-thousands + comma-decimal (European grouped format)", () => {
      assert.equal(evaluateAmountExpression("1.234,56"), null)
    })

    it("rejects comma-thousands + dot-decimal (English grouped format)", () => {
      assert.equal(evaluateAmountExpression("1,234.56"), null)
    })

    it("intentionally reads the same literal text differently than pasting would", () => {
      // parseAmountPaste("1,234") -> 1234 (thousands, tested in
      // parse_amount_paste_test.mjs) because pasted statement data is
      // usually grouped. Typed input has no such context to lean on, so a
      // lone comma is always the decimal point instead — same text, two
      // different (and each internally consistent) readings depending on
      // how it arrived in the field.
      assert.equal(evaluateAmountExpression("1,234"), 1.234)
    })
  })

  describe("malformed separator use is rejected, not guessed at", () => {
    it("rejects groups that aren't exactly 3 digits", () => {
      assert.equal(evaluateAmountExpression("12,50,30"), null)
      assert.equal(evaluateAmountExpression("1,23,456"), null)
      assert.equal(evaluateAmountExpression("12.50.30"), null)
    })

    it("rejects a double separator with an empty group", () => {
      assert.equal(evaluateAmountExpression("1,,234"), null)
      assert.equal(evaluateAmountExpression("1..234"), null)
      assert.equal(evaluateAmountExpression(",,"), null)
      assert.equal(evaluateAmountExpression(".."), null)
    })

    it("rejects mixed separators regardless of shape", () => {
      assert.equal(evaluateAmountExpression("1.2,3.4"), null)
      assert.equal(evaluateAmountExpression("1,2.3,4"), null)
      assert.equal(evaluateAmountExpression("1,234.56,78"), null)
      assert.equal(evaluateAmountExpression("1.234,56.78"), null)
    })

    it("rejects two decimal points of the same kind", () => {
      assert.equal(evaluateAmountExpression("12.50.00"), null)
      assert.equal(evaluateAmountExpression("12,50,00"), null)
    })

    it("rejects a separator with nothing before it", () => {
      assert.equal(evaluateAmountExpression(","), null)
      assert.equal(evaluateAmountExpression("."), null)
    })
  })

  describe("addition and subtraction", () => {
    it("adds two amounts", () => {
      assert.equal(evaluateAmountExpression("12.50+4.30"), 16.8)
    })

    it("adds two comma-decimal amounts", () => {
      assert.equal(evaluateAmountExpression("12,50 + 4,30"), 16.8)
    })

    it("subtracts", () => {
      assert.equal(evaluateAmountExpression("20-4.5"), 15.5)
    })

    it("chains additions and subtractions", () => {
      assert.equal(evaluateAmountExpression("10+5-3+2"), 14)
    })

    it("adds a negative second operand", () => {
      assert.equal(evaluateAmountExpression("5+-3"), 2)
    })

    it("subtracts a negative second operand", () => {
      assert.equal(evaluateAmountExpression("5--3"), 8)
    })

    it("leads with a negative amount", () => {
      assert.equal(evaluateAmountExpression("-5+3"), -2)
    })

    it("subtracts to a negative result", () => {
      assert.equal(evaluateAmountExpression("3-10"), -7)
    })

    it("adds three or more terms", () => {
      assert.equal(evaluateAmountExpression("1+2+3+4+5"), 15)
    })

    it("rejects a malformed operand inside an expression", () => {
      assert.equal(evaluateAmountExpression("12,50,30+1"), null)
      assert.equal(evaluateAmountExpression("1+12,50,30"), null)
    })
  })

  describe("multiplication and division", () => {
    it("multiplies", () => {
      assert.equal(evaluateAmountExpression("12*3"), 36)
    })

    it("divides", () => {
      assert.equal(evaluateAmountExpression("100/4"), 25)
    })

    it("divides to a repeating decimal", () => {
      assert.equal(evaluateAmountExpression("10/3"), 10 / 3)
    })

    it("applies * and / before + and -", () => {
      assert.equal(evaluateAmountExpression("10+2*3"), 16)
      assert.equal(evaluateAmountExpression("2*3+10"), 16)
      assert.equal(evaluateAmountExpression("20-10/2"), 15)
    })

    it("chains multiplications and divisions left to right", () => {
      assert.equal(evaluateAmountExpression("100/4/5"), 5)
      assert.equal(evaluateAmountExpression("2*3*4"), 24)
    })

    it("multiplies a comma-decimal amount", () => {
      assert.equal(evaluateAmountExpression("12,50*2"), 25)
    })

    it("divides a comma-decimal amount", () => {
      assert.equal(evaluateAmountExpression("25,00/2"), 12.5)
    })

    it("multiplies by a negative number", () => {
      assert.equal(evaluateAmountExpression("12*-3"), -36)
    })
  })

  describe("mixed precedence chains", () => {
    it("evaluates a long mixed chain left to right with precedence", () => {
      // 2 + 3*4 - 6/3 = 2 + 12 - 2 = 12
      assert.equal(evaluateAmountExpression("2+3*4-6/3"), 12)
    })

    it("evaluates another mixed chain", () => {
      // 100 - 4*5 + 10/2 = 100 - 20 + 5 = 85
      assert.equal(evaluateAmountExpression("100-4*5+10/2"), 85)
    })

    it("evaluates a chain starting with multiplication", () => {
      // 3*4/2+1 = 12/2+1 = 6+1 = 7
      assert.equal(evaluateAmountExpression("3*4/2+1"), 7)
    })
  })

  describe("parentheses", () => {
    it("evaluates a group first", () => {
      assert.equal(evaluateAmountExpression("2*(3+4)"), 14)
      assert.equal(evaluateAmountExpression("(10-4)/(1+2)"), 2)
      assert.equal(evaluateAmountExpression("(1,5+2,5)*3"), 12)
    })

    it("nests groups", () => {
      assert.equal(evaluateAmountExpression("2*((1+2)*(3+1))"), 24)
      assert.equal(evaluateAmountExpression("((7))"), 7)
    })

    it("takes a sign in front of a group", () => {
      assert.equal(evaluateAmountExpression("-(3+4)"), -7)
      assert.equal(evaluateAmountExpression("2*-(3+4)"), -14)
    })

    it("keeps a group's exact decimals for the rest of the expression", () => {
      assert.equal(evaluateAmountExpression("(1.005+0.2)*1"), 1.205)
      assert.equal(evaluateAmountExpression("(5/2)+1", { precision: 0 }), 3.5)
      assert.equal(evaluateAmountExpression("(100/3)*3"), 100)
    })

    it("rejects unbalanced, empty or implicit-multiplication groups", () => {
      assert.equal(evaluateAmountExpression("2*(3+4"), null)
      assert.equal(evaluateAmountExpression("2*3)"), null)
      assert.equal(evaluateAmountExpression(")("), null)
      assert.equal(evaluateAmountExpression("()"), null)
      assert.equal(evaluateAmountExpression("2(3)"), null)
      assert.equal(evaluateAmountExpression("(2)(3)"), null)
      assert.equal(evaluateAmountExpression("(1/0)+1"), null)
      assert.equal(evaluateAmountExpression("(2)0"), null)
      assert.equal(evaluateAmountExpression("(2)1+(3)"), null)
      assert.equal(evaluateAmountExpression("-(3)"), -3)
    })

    it("reads the numbers of a factor group as multipliers in a whole-number field", () => {
      const options = { precision: 0, delimiter: "," }
      assert.equal(evaluateAmountExpression("100*(0.5)", options), 50)
      assert.equal(evaluateAmountExpression("(0.5)*100", options), 50)
      assert.equal(evaluateAmountExpression("100*-(0.5)", options), -50)
      assert.equal(evaluateAmountExpression("100*((0.25+0.25))", options), 50)
      assert.equal(evaluateAmountExpression("100/(0.5)", options), 200)
      // An added group is still an amount: "1,000" is whole-number grouping.
      assert.equal(evaluateAmountExpression("(1,000)+1", options), 1001)
    })

    it("never reads the placeholder used for a group as typed input", () => {
      assert.equal(evaluateAmountExpression("§0"), null)
      assert.equal(evaluateAmountExpression("(1)+§0§"), null)
    })

    it("counts a grouped expression as an expression", () => {
      assert.equal(isAmountExpression("2*(3+4)"), true)
    })
  })

  describe("whitespace tolerance", () => {
    it("ignores surrounding and internal spaces around operators", () => {
      assert.equal(evaluateAmountExpression("  12.50  +  4.30  "), 16.8)
    })

    it("rejects a space used as thousands grouping (not supported while typing)", () => {
      assert.equal(evaluateAmountExpression("1 234,56"), null)
      assert.equal(evaluateAmountExpression("12 50"), null)
    })

    it("trims incidental whitespace, including newlines, around a token", () => {
      assert.equal(evaluateAmountExpression("12\n+3"), 15)
    })
  })

  describe("magnitude bound (matches the old type=number min/max)", () => {
    it("accepts an amount right at the bound", () => {
      assert.equal(evaluateAmountExpression("99999999999999"), 99999999999999)
    })

    it("rejects a single amount over the bound", () => {
      assert.equal(evaluateAmountExpression("999999999999999"), null)
    })

    it("rejects an expression whose result exceeds the bound, even if each operand doesn't", () => {
      assert.equal(evaluateAmountExpression("99999999999999*10"), null)
    })

    it("rejects a negative amount over the bound", () => {
      assert.equal(evaluateAmountExpression("-999999999999999"), null)
    })
  })

  describe("invalid input returns null instead of guessing", () => {
    it("rejects empty string", () => {
      assert.equal(evaluateAmountExpression(""), null)
    })

    it("rejects a non-numeric string", () => {
      assert.equal(evaluateAmountExpression("abc"), null)
    })

    it("rejects a trailing operator", () => {
      assert.equal(evaluateAmountExpression("12+"), null)
    })

    it("rejects a leading operator with no sign meaning", () => {
      assert.equal(evaluateAmountExpression("*12"), null)
      assert.equal(evaluateAmountExpression("/12"), null)
    })

    it("rejects a lone sign", () => {
      assert.equal(evaluateAmountExpression("-"), null)
      assert.equal(evaluateAmountExpression("+"), null)
    })

    it("rejects division by zero", () => {
      assert.equal(evaluateAmountExpression("5/0"), null)
    })

    it("rejects division by zero mid-chain", () => {
      assert.equal(evaluateAmountExpression("5+10/0"), null)
    })

    it("rejects a number with letters mixed in", () => {
      assert.equal(evaluateAmountExpression("12a+3"), null)
    })

    it("rejects non-string input", () => {
      assert.equal(evaluateAmountExpression(42), null)
      assert.equal(evaluateAmountExpression(null), null)
      assert.equal(evaluateAmountExpression(undefined), null)
      assert.equal(evaluateAmountExpression({}), null)
      assert.equal(evaluateAmountExpression([1, 2]), null)
      assert.equal(evaluateAmountExpression(true), null)
    })
  })

  describe("deliberately adversarial input (malformed, oversized, or injection-shaped)", () => {
    it("rejects HTML/script-looking payloads", () => {
      assert.equal(evaluateAmountExpression("<script>alert(1)</script>"), null)
      assert.equal(evaluateAmountExpression("<img src=x onerror=alert(1)>"), null)
      assert.equal(evaluateAmountExpression("javascript:alert(1)"), null)
    })

    it("rejects SQL-injection-shaped strings", () => {
      assert.equal(evaluateAmountExpression("1; DROP TABLE users;--"), null)
      assert.equal(evaluateAmountExpression("1' OR '1'='1"), null)
    })

    it("rejects JS-prototype-shaped strings", () => {
      assert.equal(evaluateAmountExpression("__proto__"), null)
      assert.equal(evaluateAmountExpression("constructor.constructor"), null)
    })

    it("rejects template-literal/expression-injection-shaped strings", () => {
      assert.equal(evaluateAmountExpression("${alert(1)}"), null)
      assert.equal(evaluateAmountExpression("`${1+1}`"), null)
    })

    it("rejects a very long digit string instead of hanging or overflowing silently", () => {
      const huge = "9".repeat(400)
      assert.equal(evaluateAmountExpression(huge), null)
    })

    it("rejects a very long expression instead of hanging", () => {
      const longExpr = Array(500).fill("1").join("+")
      assert.equal(evaluateAmountExpression(longExpr), null)
    })

    it("rejects a number so large it would parse to Infinity", () => {
      assert.equal(evaluateAmountExpression("1e400"), null)
    })

    it("rejects NaN/Infinity spelled out as text", () => {
      assert.equal(evaluateAmountExpression("NaN"), null)
      assert.equal(evaluateAmountExpression("Infinity"), null)
    })

    it("rejects a null byte or other control character embedded in a number", () => {
      assert.equal(evaluateAmountExpression("1\x002"), null)
      assert.equal(evaluateAmountExpression("12\x1b[31m3"), null)
    })

    it("rejects full-width/unicode digit look-alikes", () => {
      // U+FF11 etc. ("１２" fullwidth) are not ASCII digits and must not be
      // silently treated as 0/rejected-to-0 — they should be refused outright.
      assert.equal(evaluateAmountExpression("１２"), null)
    })

    it("rejects whitespace-only input", () => {
      assert.equal(evaluateAmountExpression("   "), null)
      assert.equal(evaluateAmountExpression("\t\n"), null)
    })
  })

  describe("separator hint (deterministic — for a future user/family decimal-separator preference)", () => {
    it("accepts the hinted separator", () => {
      assert.equal(evaluateAmountExpression("1,234", { separator: "," }), 1.234)
      assert.equal(evaluateAmountExpression("1.234", { separator: "." }), 1.234)
    })

    it("rejects the other separator instead of reinterpreting it as grouping", () => {
      assert.equal(evaluateAmountExpression("1,234", { separator: "." }), null)
      assert.equal(evaluateAmountExpression("1.234", { separator: "," }), null)
    })

    it("applies the hint to every operand in an expression", () => {
      assert.equal(
        evaluateAmountExpression("1,234+1", { separator: "," }),
        2.234,
      )
      assert.equal(evaluateAmountExpression("1,234+1", { separator: "." }), null)
    })

    it("still rejects malformed groups under a hint", () => {
      assert.equal(evaluateAmountExpression("12,50,30", { separator: "," }), null)
      assert.equal(evaluateAmountExpression("1,,234", { separator: "," }), null)
    })

    it("plain integers are unaffected by the hint", () => {
      assert.equal(evaluateAmountExpression("1234", { separator: "," }), 1234)
      assert.equal(evaluateAmountExpression("1234", { separator: "." }), 1234)
    })
  })
})

describe("whole-number fields (precision 0, e.g. PYG, CLP, JPY)", () => {
  // A currency with no decimals has no decimal point to type, so a dot or
  // comma there can only be grouping. Without this, "150.000.000" typed into
  // a PYG field was read as 150.000000, i.e. 150.
  const whole = { precision: 0 }

  it("reads dot-grouped thousands as one whole amount", () => {
    assert.equal(evaluateAmountExpression("150.000.000", whole), 150000000)
    assert.equal(evaluateAmountExpression("500.000", whole), 500000)
    assert.equal(evaluateAmountExpression("1.500", whole), 1500)
  })

  it("reads comma-grouped thousands as one whole amount", () => {
    assert.equal(evaluateAmountExpression("150,000,000", whole), 150000000)
    assert.equal(evaluateAmountExpression("1,500", whole), 1500)
  })

  it("groups every added or subtracted term in an expression", () => {
    assert.equal(evaluateAmountExpression("150.000.000+5.000", whole), 150005000)
    assert.equal(evaluateAmountExpression("1.000-500", whole), 500)
  })

  it("keeps the decimal reading for a factor of * or /", () => {
    // 10% consumption tax on a JPY amount; on main this gave 1100.
    assert.equal(Math.round(evaluateAmountExpression("1000*1.1", whole)), 1100)
    assert.equal(evaluateAmountExpression("10000*1.5", whole), 15000)
    assert.equal(evaluateAmountExpression("3000/1,5", whole), 2000)
    assert.equal(evaluateAmountExpression("1.000+1000*1.5", whole), 2500)
  })

  it("rejects a factor of * or / that reads both as grouping and as a decimal", () => {
    // "150.000*12" could be 150000 a month for a year or 150 times 12.
    assert.equal(evaluateAmountExpression("150.000*12", whole), null)
    assert.equal(evaluateAmountExpression("12*150.000", whole), null)
    assert.equal(evaluateAmountExpression("150.000+150.000*2", whole), null)
    assert.equal(evaluateAmountExpression("1.000*1.1", whole), null)
    assert.equal(evaluateAmountExpression("1,500/3", whole), null)
    assert.equal(evaluateAmountExpression("-1.500*2", whole), null)
    // Not a thousands group, so still a plain decimal factor.
    assert.equal(evaluateAmountExpression("1000*0.125", whole), 125)
    assert.equal(evaluateAmountExpression("1000*1.25", whole), 1250)
    // Fields with decimals are unaffected.
    assert.equal(evaluateAmountExpression("1.500*2", { precision: 2 }), 3)
  })

  it("accepts only a plain decimal multiplier as a factor", () => {
    // The same text as an amount is a likely typo, so it is not a multiplier.
    assert.equal(evaluateAmountExpression("150.00*12", whole), null)
    assert.equal(evaluateAmountExpression("150,00*12", whole), null)
    assert.equal(evaluateAmountExpression("10.00*12", whole), null)
    assert.equal(evaluateAmountExpression("150.000+150.00*12", whole), null)
    assert.equal(evaluateAmountExpression("05.000*2", whole), null)
    assert.equal(evaluateAmountExpression("00.000*2", whole), null)
    assert.equal(evaluateAmountExpression("1500.000*2", whole), null)
    assert.equal(evaluateAmountExpression("1500,000*2", whole), null)
    assert.equal(evaluateAmountExpression("150.0000*12", whole), null)
    assert.equal(evaluateAmountExpression("1000*1.125", whole), null)
    assert.equal(evaluateAmountExpression("1000*1.0", whole), null)
    // Plain decimal multipliers.
    assert.equal(evaluateAmountExpression("1000*1.10", whole), 1100)
    assert.equal(evaluateAmountExpression("1000*0.5", whole), 500)
    assert.equal(evaluateAmountExpression("1000*0,125", whole), 125)
    assert.equal(evaluateAmountExpression("2*1500", whole), 3000)
    // Fields with decimals are unaffected.
    assert.equal(evaluateAmountExpression("150.00*12", { precision: 2 }), 1800)
  })

  it("rejects a factor whose decimal point is the currency's thousands delimiter", () => {
    // PYG writes a hundred and fifty thousand as 150.000, so a dot is never
    // its decimal point. Without the delimiter, "150.50*12" was 1806.
    const pyg = { precision: 0, delimiter: "." }
    assert.equal(evaluateAmountExpression("150.50*12", pyg), null)
    assert.equal(evaluateAmountExpression("1000*1.1", pyg), null)
    assert.equal(evaluateAmountExpression("150,50*12", pyg), 1806)
    assert.equal(Math.round(evaluateAmountExpression("1000*1,1", pyg)), 1100)
    assert.equal(evaluateAmountExpression("150.000.000", pyg), 150000000)
    assert.equal(evaluateAmountExpression("150.000*12", pyg), null)
    // JPY groups with a comma, so a dot stays a decimal there.
    const jpy = { precision: 0, delimiter: "," }
    assert.equal(evaluateAmountExpression("165.5*40", jpy), 6620)
    assert.equal(evaluateAmountExpression("165,5*40", jpy), null)
    assert.equal(Math.round(evaluateAmountExpression("1000*1.1", jpy)), 1100)
    // HUF groups with a space, so neither character is ruled out.
    const huf = { precision: 0, delimiter: " " }
    assert.equal(evaluateAmountExpression("165.5*40", huf), 6620)
    assert.equal(evaluateAmountExpression("165,5*40", huf), 6620)
    // Fields with decimals are unaffected.
    assert.equal(evaluateAmountExpression("165.5*40", { precision: 2, delimiter: "." }), 6620)
  })

  it("rejects a leading zero group instead of reading it as grouping", () => {
    assert.equal(evaluateAmountExpression("0.500", whole), null)
    assert.equal(evaluateAmountExpression("05.000", whole), null)
    assert.equal(evaluateAmountExpression("0.500,00", whole), null)
    assert.equal(evaluateAmountExpression("01,00,000", whole), null)
    assert.equal(evaluateAmountExpression("0", whole), 0)
  })

  it("accepts a zero cents part on a whole amount", () => {
    assert.equal(evaluateAmountExpression("1.500.000,00", whole), 1500000)
    assert.equal(evaluateAmountExpression("1500.00", whole), 1500)
    assert.equal(evaluateAmountExpression("1,000.00", whole), 1000)
    assert.equal(evaluateAmountExpression("1.000.00", whole), null)
    assert.equal(evaluateAmountExpression("1.50", whole), null)
    // Up to three ungrouped digits could be a mistyped group ("150.000").
    assert.equal(evaluateAmountExpression("150.00", whole), null)
    assert.equal(evaluateAmountExpression("150,00", whole), null)
  })

  it("rejects a separator that is not a three-digit group instead of rounding it", () => {
    assert.equal(evaluateAmountExpression("150.5", whole), null)
    assert.equal(evaluateAmountExpression("150.000000", whole), null)
    assert.equal(evaluateAmountExpression("1.23.456", whole), null)
    assert.equal(evaluateAmountExpression("1234.567", whole), null)
    assert.equal(evaluateAmountExpression("12.", whole), null)
  })

  it("rejects mixed grouping characters", () => {
    assert.equal(evaluateAmountExpression("1.234,567", whole), null)
  })

  it("reads Indian grouping the same as a paste does", () => {
    assert.equal(evaluateAmountExpression("1,00,000", whole), 100000)
    assert.equal(evaluateAmountExpression("12,34,567.00", whole), 1234567)
    assert.equal(evaluateAmountExpression("1.00.000", whole), null)
  })

  it("leaves plain integers alone", () => {
    assert.equal(evaluateAmountExpression("150000000", whole), 150000000)
  })

  it("keeps the decimal reading for fields with decimals", () => {
    assert.equal(evaluateAmountExpression("1.500", { precision: 2 }), 1.5)
    assert.equal(evaluateAmountExpression("150.000.000", { precision: 2 }), null)
    assert.equal(evaluateAmountExpression("1.500", { precision: null }), 1.5)
  })
})

describe("formatAmountForDisplay", () => {
  it("renders a dot when the raw text had no comma", () => {
    assert.equal(formatAmountForDisplay(12.5, 2, "12.50"), "12.50")
  })

  it("renders a comma when the raw text the user typed had one", () => {
    assert.equal(formatAmountForDisplay(12.5, 2, "12,50"), "12,50")
  })

  it("re-renders a 3-decimal comma amount rounded to the field's precision", () => {
    // The exact iOS bug report round trip: "10,321" evaluates to 10.321,
    // and at 2-decimal precision must redisplay as "10,32", not "10.32".
    assert.equal(formatAmountForDisplay(10.321, 2, "10,321"), "10,32")
  })

  it("uses a comma even when the comma was inside an expression, not the result", () => {
    assert.equal(formatAmountForDisplay(16.8, 2, "12,50+4,30"), "16,80")
  })

  it("only substitutes the decimal point, not a negative sign", () => {
    assert.equal(formatAmountForDisplay(-12.5, 2, "-12,50"), "-12,50")
  })

  describe('null precision (step="any" fields, e.g. crypto price/fee)', () => {
    it("rounds away float drift instead of rendering it verbatim", () => {
      // 0.1 + 0.2 in IEEE-754 double math is 0.30000000000000004.
      assert.equal(formatAmountForDisplay(0.1 + 0.2, null, "0.1+0.2"), "0.3")
    })

    it("keeps a sub-cent crypto price intact", () => {
      assert.equal(formatAmountForDisplay(0.00000001, null, "0.00000001"), "0.00000001")
    })

    it("never falls back to exponential notation for a very small amount", () => {
      const formatted = formatAmountForDisplay(0.0000000001, null, "0.0000000001")
      assert.ok(!formatted.includes("e"), `expected no exponential notation, got ${formatted}`)
    })

    it("keeps the significant digits of a tiny exchange rate", () => {
      assert.equal(formatAmountForDisplay(0.00000000038, null, "0.00000000038"), "0.00000000038")
      assert.equal(formatAmountForDisplay(0.00000006712345, null, "x"), "0.00000006712345")
    })

    it("drops float drift on a large amount", () => {
      assert.equal(formatAmountForDisplay(12345678.9, null, "12345678.9"), "12345678.9")
    })

    it("keeps the cents of a large amount", () => {
      assert.equal(formatAmountForDisplay(12345678901234.25, null, "12345678901234.25"), "12345678901234.25")
      assert.equal(formatAmountForDisplay(1234567890123.15, null, "1234567890123.15"), "1234567890123.15")
      assert.equal(formatAmountForDisplay(12345678901234.01, null, "12345678901234.01"), "12345678901234.01")
    })

    // The cases above hand over the exact text, which is shown before the
    // float formatter runs; these exercise that formatter on its own, as for
    // a value without exact text (a repeating quotient, a script-set value).
    it("formats a large amount from its float alone, cents and sign kept", () => {
      assert.equal(formatUnroundedAmount(12345678901234.25), "12345678901234.25")
      assert.equal(formatUnroundedAmount(1234567890123.15), "1234567890123.15")
      assert.equal(formatUnroundedAmount(12345678901234.01), "12345678901234.01")
      assert.equal(formatUnroundedAmount(-12345678901234.25), "-12345678901234.25")
      assert.equal(formatUnroundedAmount(12345678.9), "12345678.9")
      assert.equal(formatAmountForDisplay(12345678901234.25, null, "x"), "12345678901234.25")
      assert.equal(formatAmountForDisplay(1234567890123.15, null, "x"), "1234567890123.15")
    })

    it("drops float drift from the float alone", () => {
      assert.equal(formatUnroundedAmount(0.1 + 0.7), "0.8")
      assert.equal(formatUnroundedAmount(4.35 * 100), "435")
      assert.equal(formatUnroundedAmount(0.00000000038), "0.00000000038")
      assert.equal(formatAmountForDisplay(0.1 + 0.7, null, "x"), "0.8")
    })

    it("drops float drift in the last digits", () => {
      assert.equal(formatAmountForDisplay(0.1 + 0.7, null, "0.1+0.7"), "0.8")
      assert.equal(formatAmountForDisplay(4.35 * 100, null, "4.35*100"), "435")
    })

    it("renders a whole number without a trailing decimal point", () => {
      assert.equal(formatAmountForDisplay(12, null, "12"), "12")
    })

    it("still substitutes a comma when the raw text used one", () => {
      assert.equal(formatAmountForDisplay(0.1 + 0.2, null, "0,1+0,2"), "0,3")
    })
  })
})

describe("precisionFromStep", () => {
  it("derives 2 decimal places from a 0.01 step", () => {
    assert.equal(precisionFromStep("0.01"), 2)
  })

  it("derives 0 decimal places from a whole-number step", () => {
    assert.equal(precisionFromStep("1"), 0)
  })

  it("derives 8 decimal places from BTC's exponential step", () => {
    assert.equal(precisionFromStep("1.0e-08"), 8)
  })

  it("derives 2 decimal places from a non-power-of-ten 0.25 step", () => {
    assert.equal(precisionFromStep("0.25"), 2)
  })

  it("returns null for step=\"any\"", () => {
    assert.equal(precisionFromStep("any"), null)
  })

  it("returns null for a zero or negative step", () => {
    assert.equal(precisionFromStep("0"), null)
    assert.equal(precisionFromStep("-1"), null)
  })

  it("returns null for an empty or missing step", () => {
    assert.equal(precisionFromStep(""), null)
    assert.equal(precisionFromStep(undefined), null)
  })
})

describe("amountBoundViolation", () => {
  it("flags an amount below min", () => {
    assert.equal(amountBoundViolation(-10, { min: 0 }), "min")
  })

  it("flags an amount above max", () => {
    assert.equal(amountBoundViolation(150, { min: 0, max: 100 }), "max")
  })

  it("accepts amounts on and within the bounds", () => {
    assert.equal(amountBoundViolation(0, { min: 0, max: 100 }), null)
    assert.equal(amountBoundViolation(100, { min: 0, max: 100 }), null)
    assert.equal(amountBoundViolation(42.5, { min: 0, max: 100 }), null)
  })

  it("does not enforce missing or non-finite bounds", () => {
    assert.equal(amountBoundViolation(-1e9), null)
    assert.equal(amountBoundViolation(-5, { min: undefined, max: Number.NaN }), null)
  })

  it("rounds a typed plain number on its own digits, as it is submitted", () => {
    const raw = "0.0049999999999999999999"
    const amount = evaluateAmountExpression(raw)
    // As a JS number this is 0.005, which rounds to 0.01 ...
    assert.equal(amountBoundViolation(amount, { min: 0.01, precision: 2 }), null)
    // ... but the field submits the typed digits rounded: 0.00.
    assert.equal(amountBoundViolation(amount, { min: 0.01, precision: 2, raw }), "min")
    assert.equal(amountBoundViolation(1.005, { max: 1, precision: 2, raw: "1.005" }), "max")
  })

  it("checks the amount as rounded to the field's precision", () => {
    // "0.001" on a 2-decimal field is submitted as "0.00", below a 0.01 min.
    assert.equal(amountBoundViolation(0.001, { min: 0.01, precision: 2 }), "min")
    // "-0.001" rounds to 0 and so satisfies min 0.
    assert.equal(amountBoundViolation(-0.001, { min: 0, precision: 2 }), null)
  })

  it("checks the unrounded amount when the field has no precision", () => {
    assert.equal(amountBoundViolation(-0.001, { min: 0, precision: null }), "min")
  })

  it("rounds a half the way the submitted value is rounded", () => {
    // 1.005 is submitted as 1.01 (formatFixedAmount), so it is above max 1.
    assert.equal(amountBoundViolation(1.005, { max: 1, precision: 2 }), "max")
    // 0.995 is submitted as 1.00, so it meets min 1.
    assert.equal(amountBoundViolation(0.995, { min: 1, precision: 2 }), null)
  })
})

describe("hasWholeNumberGrouping", () => {
  // Every shape a grouped number can take in an expression: signs,
  // operators and their glyphs, spaces, single, nested and spaced brackets.
  // A grouped number is flagged in each well-formed shape; malformed text
  // (unbalanced brackets, a number glued to a bracket) is invalid in every
  // currency and is not.
  const WELL_FORMED = [
    (x) => x, (x) => `${x}*12`, (x) => `12*${x}`, (x) => `-${x}`, (x) => `+${x}`, (x) => ` ${x} `,
    (x) => `(${x})`, (x) => `((${x}))`, (x) => `( (${x}) )`, (x) => `(${x})*12`, (x) => `2*(${x}+3)`,
    (x) => `-(${x})`, (x) => `(-${x})`, (x) => `${x} *  2`, (x) => `${x}×2`, (x) => `${x}−1`,
  ]
  const MALFORMED = [
    (x) => `(${x}`, (x) => `${x})`, (x) => `(${x}))*2`, (x) => `1(${x})`, (x) => `(${x})(2)`, (x) => `( )${x}`,
  ]

  it("flags a grouped number in every well-formed shape and no malformed one", () => {
    for (const grouped of ["150.000", "1.500", "1,500", "1.500,00", "1.500.000"]) {
      for (const shape of WELL_FORMED) assert.equal(hasWholeNumberGrouping(shape(grouped)), true, shape(grouped))
      for (const shape of MALFORMED) assert.equal(hasWholeNumberGrouping(shape(grouped)), false, shape(grouped))
    }
  })

  it("flags no plain decimal or zero cents in any shape", () => {
    for (const plain of ["25.50", "150.00", "1500,00"]) {
      for (const shape of [...WELL_FORMED, ...MALFORMED]) {
        assert.equal(hasWholeNumberGrouping(shape(plain)), false, shape(plain))
      }
    }
  })

  // Decides whether text a whole-number currency rejected still has a
  // grouping reading that a switch to a currency with decimals would change.
  it("is true when a number reads as thousands grouping", () => {
    assert.equal(hasWholeNumberGrouping("150.000*12"), true)
    assert.equal(hasWholeNumberGrouping("(150.000)*12"), true)
    assert.equal(hasWholeNumberGrouping("2*(1.500+3)"), true)
    assert.equal(hasWholeNumberGrouping("(25.50)*2"), false)
    assert.equal(hasWholeNumberGrouping("12*-1.500"), true)
    assert.equal(hasWholeNumberGrouping("1,500/3"), true)
    assert.equal(hasWholeNumberGrouping("1.500,00*2"), true)
  })

  it("sees grouping inside parentheses", () => {
    assert.equal(hasWholeNumberGrouping("(150.000)*12"), true)
    assert.equal(hasWholeNumberGrouping("2*(1.500+3)"), true)
    assert.equal(hasWholeNumberGrouping("( (150.000) )*12"), true)
    assert.equal(hasWholeNumberGrouping("(25.50)*2"), false)
    // Invalid in every currency, so nothing for a switch to change.
    assert.equal(hasWholeNumberGrouping("1(50.000)"), false)
    assert.equal(hasWholeNumberGrouping("150 .000*2"), false)
    assert.equal(hasWholeNumberGrouping("(150.000))*12"), false)
    assert.equal(hasWholeNumberGrouping("( )150.000*2"), false)
    assert.equal(hasWholeNumberGrouping("(150.000)(2)"), false)
  })

  it("is false for text that is only invalid", () => {
    assert.equal(hasWholeNumberGrouping("25.50"), false)
    assert.equal(hasWholeNumberGrouping("1000*1.1"), false)
    assert.equal(hasWholeNumberGrouping("150.00*12"), false)
    // A zero cents part alone is 1500 in either currency.
    assert.equal(hasWholeNumberGrouping("1500,00*12"), false)
    assert.equal(hasWholeNumberGrouping("abc"), false)
    assert.equal(hasWholeNumberGrouping(null), false)
  })
})

describe("plainNumberText", () => {
  it("keeps every digit of a plain number, which a JS number would shorten", () => {
    assert.equal(plainNumberText("0.123456789012345678"), "0.123456789012345678")
    assert.equal(plainNumberText("0,123456789012345678"), "0.123456789012345678")
    assert.equal(plainNumberText(" 12,50 "), "12.50")
    assert.equal(plainNumberText("-5"), "-5")
    assert.equal(plainNumberText("+7"), "7")
  })

  it("is null for anything that is not one plain number", () => {
    assert.equal(plainNumberText("1,50+1"), null)
    assert.equal(plainNumberText("1.234,56"), null)
    assert.equal(plainNumberText("12."), null)
    assert.equal(plainNumberText(""), null)
    assert.equal(plainNumberText("abc"), null)
    assert.equal(plainNumberText(undefined), null)
  })
})

describe("evaluateAmountExpression limit", () => {
  it("keeps the money cap by default and never lowers it", () => {
    assert.equal(evaluateAmountExpression("100000000000000"), null)
    assert.equal(evaluateAmountExpression("5", { limit: 1 }), 5)
    assert.equal(evaluateAmountExpression("99999999999999", { limit: 1 }), 99999999999999)
  })

  it("lets a quantity field read values above the money cap", () => {
    const limit = 9007199254740991
    assert.equal(evaluateAmountExpression("500000000000000", { limit }), 500000000000000)
    assert.equal(evaluateAmountExpression("250000000000000*2", { limit }), 500000000000000)
    assert.equal(evaluateAmountExpression("9007199254740992", { limit }), null)
  })
})

describe("long quantity tokens", () => {
  it("reads a full decimal(34,18) quantity", () => {
    const limit = 9007199254740991
    assert.equal(
      evaluateAmountExpression("10000000000000.000000000000000001", { limit }),
      10000000000000,
    )
    assert.equal(
      evaluateAmountExpression("-1234567890123456.123456789012345678", { limit }),
      -1234567890123456.1,
    )
  })
})

describe("isAmountExpression", () => {
  it("is true for operands joined by an operator", () => {
    assert.equal(isAmountExpression("12.50+4.30"), true)
    assert.equal(isAmountExpression("12,50 * 3"), true)
    assert.equal(isAmountExpression("100/3"), true)
    assert.equal(isAmountExpression("-5-3"), true)
  })

  it("is false for a single amount, signed or not", () => {
    assert.equal(isAmountExpression("16.80"), false)
    assert.equal(isAmountExpression("-12,50"), false)
    assert.equal(isAmountExpression("+7"), false)
  })

  it("is false for empty or missing text", () => {
    assert.equal(isAmountExpression(""), false)
    assert.equal(isAmountExpression("   "), false)
    assert.equal(isAmountExpression(undefined), false)
  })

  it("is true while an operator still waits for its operand", () => {
    assert.equal(isAmountExpression("12+"), true)
  })
})

describe("formatFixedAmount", () => {
  it("rounds a half up as written, though the float stores it a little below", () => {
    assert.equal(formatFixedAmount(12.505 + 4.3, 2), "16.81")
    assert.equal(formatFixedAmount(1.005, 2), "1.01")
    assert.equal(formatFixedAmount(2.675, 2), "2.68")
    assert.equal(formatFixedAmount(8.345, 2), "8.35")
    assert.equal(formatFixedAmount(2.23456789, 3), "2.235")
    assert.equal(formatFixedAmount(37.5, 0), "38")
  })

  it("rounds negative halves away from zero and never shows -0", () => {
    assert.equal(formatFixedAmount(-1.005, 2), "-1.01")
    assert.equal(formatFixedAmount(-0.004, 2), "0.00")
  })

  it("keeps float drift out and rounds many digits exactly", () => {
    assert.equal(formatFixedAmount(0.1 + 0.2, 2), "0.30")
    assert.equal(formatFixedAmount(50000000000000.125, 2), "50000000000000.13")
  })

  it("keeps float drift out of the result", () => {
    assert.equal(formatFixedAmount(0.1 + 0.2, 2), "0.30")
    assert.equal(formatFixedAmount(1e-7, 2), "0.00")
  })

  it("rounds amounts with many digits exactly", () => {
    assert.equal(formatFixedAmount(50000000000000.125, 2), "50000000000000.13")
    assert.equal(formatFixedAmount(-50000000000000.125, 2), "-50000000000000.13")
    assert.equal(formatFixedAmount(99999999999999, 2), "99999999999999.00")
  })

  it("formats numbers String() writes with an exponent", () => {
    assert.equal(formatFixedAmount(-1e-7, 2), "0.00")
    assert.equal(formatFixedAmount(5e-7, 6), "0.000001")
    assert.equal(formatFixedAmount(1.5e-7, 8), "0.00000015")
    assert.equal(formatFixedAmount(1e21, 2), "1000000000000000000000.00")
  })

  it("rounds a plain number and the same value typed as an expression alike", () => {
    assert.equal(decimalOutputText("2.675", 2), "2.68")
    assert.equal(formatFixedAmount(evaluateAmountExpression("2,675+0"), 2), "2.68")
    assert.equal(formatAmountForDisplay(12.505 + 4.3, 2, "12,505+4,3"), "16,81")
  })

  it("is what the bound check compares", () => {
    // 1.005 is submitted as 1.01, so it meets min 1.01 and exceeds max 1.
    assert.equal(amountBoundViolation(1.005, { min: 1.01, precision: 2 }), null)
    assert.equal(amountBoundViolation(1.005, { max: 1, precision: 2 }), "max")
  })

  it("rounds an expression's exact decimal result, not its float", () => {
    // 1.005+0.2 adds to 1.2049999999999998 in binary; written it is 1.205.
    const sum = evaluateAmountExpression("1.005+0.2")
    assert.equal(sum, 1.205)
    assert.equal(formatFixedAmount(sum, 2), "1.21")
    assert.equal(formatFixedAmount(evaluateAmountExpression("1,005+0,2"), 2), "1.21")
    assert.equal(formatFixedAmount(evaluateAmountExpression("-1.005-0.2"), 2), "-1.21")
    assert.equal(formatFixedAmount(evaluateAmountExpression("0.335*3"), 2), "1.01")
    assert.equal(evaluateAmountExpression("0.1+0.2"), 0.3)
    // Trailing zeros add no decimal places, so they do not change the result.
    assert.equal(evaluateAmountExpression("1.005000000000000000000+0.2"), 1.205)
    assert.equal(formatFixedAmount(evaluateAmountExpression("1,00500+0,20"), 2), "1.21")
    assert.equal(evaluateAmountExpression("100/3+1"), 100 / 3 + 1)
  })
})

describe("operator glyphs", () => {
  it("reads the glyphs on the operator row as their operators", () => {
    assert.equal(evaluateAmountExpression("12×4"), 48)
    assert.equal(evaluateAmountExpression("12÷4"), 3)
    assert.equal(evaluateAmountExpression("12−4"), 8)
    assert.equal(evaluateAmountExpression("12–4"), 8)
    assert.equal(evaluateAmountExpression("12x4"), 48)
    assert.equal(evaluateAmountExpression("12 X 4"), 48)
    assert.equal(isAmountExpression("12×4"), true)
  })

  it("never turns a glyph expression into a plain amount", () => {
    assert.notEqual(evaluateAmountExpression("12×4"), 124)
  })
})

describe("terminating quotients", () => {
  it("rounds equivalent expressions to the same cent", () => {
    assert.equal(evaluateAmountExpression("0.35/10"), 0.035)
    assert.equal(formatFixedAmount(evaluateAmountExpression("0.35/10"), 2), "0.04")
    assert.equal(formatFixedAmount(evaluateAmountExpression("0.35*0.1"), 2), "0.04")
    assert.equal(formatFixedAmount(evaluateAmountExpression("-0.35/10"), 2), "-0.04")
    assert.equal(evaluateAmountExpression("1/8"), 0.125)
  })

  it("leaves a quotient that does not terminate as computed", () => {
    assert.equal(evaluateAmountExpression("100/3"), 100 / 3)
    assert.equal(evaluateAmountExpression("1/3"), 1 / 3)
  })
})

describe("fixedAmountText", () => {
  it("rounds a typed plain number on its own digits", () => {
    const raw = "1.00499999999999999999999"
    const amount = evaluateAmountExpression(raw)
    assert.equal(amount, 1.005)
    assert.equal(fixedAmountText(amount, 2, raw), "1.00")
    assert.equal(formatAmountForDisplay(amount, 2, raw), "1.00")
    assert.equal(fixedAmountText(1.005, 2, "1.005"), "1.01")
    assert.equal(fixedAmountText(1.005, 2, "1,005"), "1.01")
  })

  it("rounds an expression or a grouped amount through its value", () => {
    assert.equal(fixedAmountText(16.805, 2, "12.505+4.3"), "16.81")
    assert.equal(fixedAmountText(150000, 0, "150.000"), "150000")
  })
})

describe("leading separator and exponent", () => {
  it("reads a decimal without a leading digit, as a number input did", () => {
    assert.equal(evaluateAmountExpression(".5"), 0.5)
    assert.equal(evaluateAmountExpression(",5"), 0.5)
    assert.equal(evaluateAmountExpression("-.5"), -0.5)
    assert.equal(evaluateAmountExpression("12+.5"), 12.5)
    assert.equal(plainNumberText(".5"), "0.5")
    assert.equal(plainNumberText("-,25"), "-0.25")
    assert.equal(decimalOutputText("0.005", 2), "0.01")
  })

  it("still rejects a bare separator and exponent notation", () => {
    assert.equal(evaluateAmountExpression("."), null)
    assert.equal(evaluateAmountExpression("1e3"), null)
    assert.equal(plainNumberText("."), null)
    assert.equal(plainNumberText(""), null)
  })
})

describe("exact decimal arithmetic", () => {
  const tiny = "0.0049999999999999999999"

  it("never rounds a tiny intermediate value to zero", () => {
    const t = "0.000000000000000000000000000001"
    const f = "10000000000000"
    // t*t*0.1 is 1e-61, past the 60 decimals kept; five factors of 1e13
    // bring it back to 10000.
    const raw = `${t}*${t}*0.1*${f}*${f}*${f}*${f}*${f}`
    assert.equal(evaluateAmountExpression(raw, { precision: 2 }), 10000)
    assert.equal(fixedAmountText(evaluateAmountExpression(raw), 2, raw), "10000.00")
    // A value next to a cent boundary still rounds on its exact digits.
    assert.equal(fixedAmountText(evaluateAmountExpression(`${tiny}*1`), 2, `${tiny}*1`), "0.00")
  })

  it("rounds an expression or a group like the bare literal", () => {
    for (const raw of [tiny, `(${tiny})`, `${tiny}+0`, `${tiny}*1`, `(${tiny})*1`, `0+(${tiny})`, `${tiny}-0`, `${tiny}/1`, `((${tiny}))`]) {
      const amount = evaluateAmountExpression(raw)
      assert.equal(fixedAmountText(amount, 2, raw), "0.00", raw)
      assert.equal(formatAmountForDisplay(amount, 2, raw), "0.00", raw)
      assert.equal(exactAmountText(raw), tiny, raw)
    }
  })

  it("keeps a negated group exact", () => {
    assert.equal(exactAmountText(`-(${tiny})`), `-${tiny}`)
    assert.equal(fixedAmountText(evaluateAmountExpression(`-(${tiny})`), 2, `-(${tiny})`), "0.00")
    assert.equal(exactAmountText("10-(2.005+0.2)"), "7.795")
  })

  it("keeps every operator exact, and a terminating quotient", () => {
    assert.equal(exactAmountText("1.005+0.2"), "1.205")
    assert.equal(exactAmountText("1.2-0.005"), "1.195")
    assert.equal(exactAmountText("0.335*3"), "1.005")
    assert.equal(exactAmountText("0.35/10"), "0.035")
    assert.equal(exactAmountText("(1+2)*0.005"), "0.015")
    assert.equal(fixedAmountText(0.015, 2, "(1+2)*0.005"), "0.02")
  })

  it("leaves a repeating quotient as a float", () => {
    assert.equal(exactAmountText("100/3"), null)
    assert.equal(exactAmountText("(100/3)*3"), null)
    assert.equal(fixedAmountText(evaluateAmountExpression("100/3"), 2, "100/3"), "33.33")
  })

  it("checks a bound on the same exact value it shows and submits", () => {
    for (const raw of [`(${tiny})`, `${tiny}+0`, `${tiny}*1`]) {
      const amount = evaluateAmountExpression(raw)
      // Rounds to 0.00, so a positive minimum of 0.01 is not met.
      assert.equal(amountBoundViolation(amount, { min: 0.01, precision: 2, raw }), "min", raw)
      assert.equal(amountBoundViolation(amount, { max: 0, precision: 2, raw }), null, raw)
    }
  })

  it("shows the exact digits when the field has no precision", () => {
    assert.equal(unroundedAmountText(evaluateAmountExpression(`${tiny}*1`), `${tiny}*1`), tiny)
    assert.equal(unroundedAmountText(1.205, "1.005+0.2"), "1.205")
    assert.equal(unroundedAmountText(0.3, "0.10+0.20"), "0.3")
  })

  it("reads a comma or a grouped amount the way the field does", () => {
    assert.equal(exactAmountText("1,005+0,2", { delimiter: "." }), "1.205")
    assert.equal(exactAmountText("(150.000)+0", { precision: 0 }), "150000")
    assert.equal(fixedAmountText(150000, 0, "(150.000)+0", { precision: 0 }), "150000")
  })
})

describe("exact arithmetic with a leading separator and a raised limit", () => {
  it("keeps a decimal without a leading digit exact", () => {
    assert.equal(exactAmountText(".005+0"), "0.005")
    assert.equal(exactAmountText("-,5*1"), "-0.5")
    assert.equal(fixedAmountText(evaluateAmountExpression(".0049999999999999999999*1"), 2, ".0049999999999999999999*1"), "0.00")
    assert.equal(unroundedAmountText(evaluateAmountExpression(".125+0"), ".125+0"), "0.125")
  })

  it("checks the exact result against the field's limit", () => {
    const big = "99999999999999"
    assert.equal(evaluateAmountExpression(`${big}+1`), null)
    assert.equal(evaluateAmountExpression(`${big}+1`, { limit: 1e15 }), 1e14)
    assert.equal(exactAmountText(`${big}+1`, { limit: 1e15 }), "100000000000000")
  })
})

// One exact value everywhere: the bound check compares the text the field
// submits, as decimals, never through a JS number.
describe("bounds on the submitted text", () => {
  const MAX = 99999999999999
  const check = (raw, bounds, precision) => {
    const amount = evaluateAmountExpression(raw)
    return amountBoundViolation(amount, { ...bounds, precision, raw })
  }

  it("refuses more decimals than the column stores, not trailing zeros", () => {
    // A KWD field (3 decimals) in a decimal(10, 2) column.
    assert.equal(check("12.345", { maxDecimals: 2 }, 3), "decimals")
    assert.equal(check("12.350", { maxDecimals: 2 }, 3), null)
    assert.equal(check("12.34", { maxDecimals: 2 }, 3), null)
    // An expression is checked on what it submits: 10/8 is 1.25.
    assert.equal(check("10/8", { maxDecimals: 2 }, 3), null)
    assert.equal(check("10/16", { maxDecimals: 2 }, 3), "decimals")
    // Unrounded fields too, and the bounds come first.
    assert.equal(check("0.001", { maxDecimals: 2 }, null), "decimals")
    assert.equal(check("-1.001", { min: 0, maxDecimals: 2 }, 3), "min")
    assert.equal(check("12.345", {}, 3), null)
  })

  it("counts the decimals of comma text as it is read, and reads no exponent", () => {
    const read = (raw, options, precision) =>
      amountBoundViolation(evaluateAmountExpression(raw, options), { maxDecimals: 2, precision, raw, read: options })
    // A comma decimal: "12,345" is 12.345 where the comma is the decimal point.
    assert.equal(read("12,345", { precision: 3, delimiter: "." }, 3), "decimals")
    assert.equal(read("12,35", { precision: 3, delimiter: "." }, 3), null)
    // Where the comma groups thousands, "1,234" is 1234: no decimals at all.
    assert.equal(read("1,234", { precision: 2, delimiter: "," }, 2), null)
    // An exponent is not read as an amount, so it never reaches the check:
    // the field flags "1e-3" as not an amount instead.
    assert.equal(evaluateAmountExpression("1e-3", { precision: 3, delimiter: "," }), null)
  })

  it("catches an unrounded amount just past the maximum or minimum", () => {
    assert.equal(check("99999999999999.001", { max: MAX }, null), "max")
    assert.equal(check("99999999999999.0000001", { max: MAX }, null), "max")
    assert.equal(check("99999999999999", { max: MAX }, null), null)
    assert.equal(check("99999999999998.999", { max: MAX }, null), null)
    assert.equal(check("-99999999999999.001", { min: -MAX }, null), "min")
    assert.equal(check("-99999999999999", { min: -MAX }, null), null)
    assert.equal(check("99999999999999.001", { max: MAX }, null), "max")
  })

  it("checks a rounded amount after its own rounding, on both sides", () => {
    assert.equal(check("99999999999999.004", { max: MAX }, 2), null)
    assert.equal(check("99999999999999.005", { max: MAX }, 2), "max")
    assert.equal(check("-99999999999999.005", { min: -MAX }, 2), "min")
    assert.equal(check("0.005", { min: 0.01 }, 2), null)
    assert.equal(check("0.0049999999999999999999", { min: 0.01 }, 2), "min")
    assert.equal(check("(0.0049999999999999999999)*1", { min: 0.01 }, 2), "min")
    assert.equal(check("0.0050000000000000000001", { min: 0.01 }, 2), null)
  })

  it("submits and checks the same text", () => {
    for (const [raw, precision] of [["99999999999999.001", null], ["1/8589934592", null], ["0.125", 2], ["100/3", 2]]) {
      const amount = evaluateAmountExpression(raw)
      const submitted = submittedAmountText(amount, precision, raw)
      assert.equal(evaluateAmountExpression(submitted), Number(submitted), raw)
    }
  })
})

describe("long literals round on their digits", () => {
  const twentyOne = "0.004999999999999999999" // 21 decimals
  const thirtyFive = "0.00499999999999999999999999999999999"
  const sixtyPlus = `0.00${"4".padEnd(1, "4")}${"9".repeat(62)}`

  it("rounds a literal of any length exactly", () => {
    for (const text of [twentyOne, thirtyFive, sixtyPlus]) {
      assert.equal(decimalOutputText(text, 2), "0.00", text)
      assert.equal(decimalOutputText(`-${text}`, 2), "0.00", text)
      assert.equal(decimalOutputText(text.replace("0.004", "0.005"), 2), "0.01", text)
    }
    assert.equal(decimalOutputText("99999999999999.995", 2), "100000000000000.00")
  })

  it("keeps an expression exact past 60 decimals instead of a float", () => {
    const tiny = "0.0049999999999999999999"
    const raw = `${tiny}*${tiny}*${tiny}*1000000*1000000`
    // 66 decimals exactly, kept to 60: just under 125000.
    const exact = exactAmountText(raw)
    assert.match(exact, /^124999\.99999999999999/)
    assert.ok(exact.split(".")[1].length <= 60)
    const amount = evaluateAmountExpression(raw)
    assert.equal(fixedAmountText(amount, 2, raw), "125000.00")
    // At 20 decimals the exact digits show; a float would give 125000.
    assert.equal(fixedAmountText(amount, 20, raw), decimalOutputText(exact, 20))
    assert.match(fixedAmountText(amount, 20, raw), /^124999\.9{14}/)
  })
})

// What the field writes back (blur, "=", a paste, a currency switch) must be
// text it reads again as the same value, within the length of one typed
// number: rounding it twice changes nothing.
describe("the field's own output is valid input", () => {
  let seed = 20261205
  const random = () => {
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed / 2147483648
  }
  const number = () => {
    const whole = String(Math.floor(random() * 10 ** Math.floor(random() * 12)))
    const decimals = Math.floor(random() * 12)
    const fraction = Array.from({ length: decimals }, () => Math.floor(random() * 10)).join("")
    return decimals ? `${whole}.${fraction}` : whole
  }
  const expression = () => {
    const parts = [number()]
    const terms = Math.floor(random() * 4)
    for (let i = 0; i < terms; i++) parts.push("+-*/"[Math.floor(random() * 4)], number())
    const text = parts.join("")
    return random() < 0.3 ? `(${text})` : random() < 0.1 ? `-(${text})` : text
  }

  it("round-trips 2000 random expressions at every precision", () => {
    let checked = 0
    for (let i = 0; i < 2000; i++) {
      const raw = expression()
      const amount = evaluateAmountExpression(raw)
      if (amount === null) continue
      for (const precision of [null, 0, 2, 3, 8]) {
        const written = formatAmountForDisplay(amount, precision, raw)
        // One typed number here is up to 40 characters (a share quantity).
        assert.ok(written.length <= 40, `${raw} at ${precision} wrote ${written}`)
        const again = evaluateAmountExpression(written)
        if (Math.abs(Number(written)) > 99999999999999) continue
        assert.notEqual(again, null, `${raw} at ${precision} wrote ${written}, which does not read`)
        assert.equal(formatAmountForDisplay(again, precision, written), written, `${raw} at ${precision}`)
        checked++
      }
    }
    assert.ok(checked > 3000, `checked ${checked}`)
  })

  it("writes a long exact quotient rounded to fit one typed number", () => {
    const raw = "1/8589934592"
    const written = unroundedAmountText(evaluateAmountExpression(raw), raw)
    // Exactly, as it fits in 40 characters here.
    assert.equal(written, "0.000000000116415321826934814453125")
    assert.equal(evaluateAmountExpression(written), Number(written))
    assert.equal(unroundedDecimalText(`-0.${"0".repeat(40)}1`), "0")
    assert.equal(unroundedDecimalText("12.50"), "12.5")
  })

  it("does not count leading zeros against the decimals that fit", () => {
    const padded = `${"0".repeat(32)}1.25`
    assert.equal(unroundedDecimalText(padded), "1.25")
    assert.equal(unroundedDecimalText(`-${padded}`), "-1.25")
    assert.equal(decimalOutputText(padded, null), "1.25")
    assert.equal(unroundedDecimalText("0.5"), "0.5")
  })

  it("reads typed text to the same exact digits the paste uses", () => {
    assert.deepEqual(readTypedAmount("-(-25)"), { value: 25, text: "25" })
    assert.deepEqual(readTypedAmount("100/3"), { value: 100 / 3, text: null })
    assert.equal(readTypedAmount("12+"), null)
  })
})

describe("a raised limit on the paste path", () => {
  it("reads grouped thousands up to the field's limit", () => {
    assert.equal(parseGroupedWholeNumber("100,000,000,000,000"), null)
    assert.equal(parseGroupedWholeNumber("100,000,000,000,000", 9007199254740991), 100000000000000)
    assert.equal(exceedsAmountLimit("100000000000000"), true)
    assert.equal(exceedsAmountLimit("100000000000000", 9007199254740991), false)
    assert.equal(exceedsAmountLimit("-99999999999999.0001"), true)
  })
})
