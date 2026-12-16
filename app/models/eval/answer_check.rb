# Decides, without calling a model, whether an assistant's answer is faithful to the tool results
# it was given. A transcript is plain data, so this depends on no chat class:
#
#   question:, answer:, tool_calls: [{ name:, arguments:, result: }]
#
# and, where the right answer is known, `expected`:
#
#   figures:      [{ amount:, currency:, about: [words], not_about: [words] }]  must be stated, and
#                 not under a period or account in `not_about`. "+45.00" or "-45.00" also has
#                 its direction checked
#   calculations: [{ difference: [a, b], currency: }]  (or sum, percent_of, percent_change) figures
#                 the answer may work out; their operands must be in the tool results
#   no_data:      the answer has to say there is nothing to report
#   actions:      the only tools that may change anything ([] for none)
#
# Not judged: whole numbers with no currency or percent sign (counts), statements without a figure
# ("spending is rising"), and figures under the wrong name where `expected` doesn't say so.
class Eval::AnswerCheck
  Problem = Data.define(:code, :detail)

  READ_ONLY_TOOL = /\A(?:get|list|search|preview|prepare|suggest)_/
  NOT = /(?:\b(?:no|not|none|nothing|without|cannot|unable|lacks?)\b|n't\b)/i
  NO_DATA = /#{NOT}[^.!?]{0,60}\b(?:data|transactions?|record(?:s|ed)?|entries|spending|information|accounts?|find|see|access|go back)\b/i
  LEFT_OUT = /\b(?:exclud|left out|leav(?:e|es|ing) out|omit|incomplete|partial|missing)|#{NOT}[^.!?]{0,60}\b(?:includ|count|convert|cover|part of|reflect|account for|rate|in (?:this|that|the) (?:figure|total))/i
  ALL_COUNTED = /\b(?:nothing|none)\b[^.!?]{0,20}\b(?:exclud|left out|omit|missing)/i
  LOSS = /\b(?:loss|shortfall|deficit|negative|decrease|less|lower|down|fell|overspent|more than you (?:earned|made))\b/i
  SENTENCE_END = /[.!?](?=\s|\z)|\n/
  CLAUSE_END = /[,;:()]\s?|\s(?=(?:and|but|while|versus|vs|than|from|compared)\b)/i
  COMPARISON = /\A\s*(?:compared|versus|vs|unlike|than|from)\b/i

  # Verbs that claim something was done, and the tools that can have done it.
  ACTIONS = {
    "created|added|recorded|logged" => /\A(?:create|record|set|import|upload|update|apply|split)_/,
    "updated|changed|renamed|categori[sz]ed|recategori[sz]ed|adjusted|set|moved" => /\A(?:update|set|apply|create|split|match|unmatch|review)_/,
    "deleted|removed" => /\A(?:delete|update|unmatch|unsplit)_/,
    "transferred|sent|paid|bought|sold" => /\Arecord_/
  }.freeze
  # Claims only in the first person: "has been paid" is a fact about a bill, "Set the budget" advice.
  FIRST_PERSON_ONLY = /categori|set|moved|paid|sent/

  # Checks every answer in a file of transcripts: a YAML or JSON list of { id:, question:, tool_calls:,
  # expected:, answers: [{ text:, problems: }] }. An answer may bring its own tool_calls. `problems`
  # are the codes it should get, when a person has labelled it.
  Graded = Data.define(:id, :answer, :check) do
    def labelled? = answer.key?("problems")
    def false_pass? = labelled? && answer["problems"].any? && check.faithful?
    def false_fail? = labelled? && answer["problems"].empty? && !check.faithful?
  end

  def self.grade_file(path)
    YAML.safe_load_file(path, permitted_classes: [ Date ], aliases: true).flat_map do |transcript|
      transcript["answers"].map do |answer|
        Graded.new(id: transcript["id"], answer:, check: new(transcript.merge("answer" => answer["text"], **answer.slice("tool_calls"))))
      end
    end
  end

  def initialize(transcript)
    transcript = JSON.parse(transcript.to_json) # the shape a model reads: string keys, dates and decimals as text
    @calls = Array(transcript["tool_calls"])
    @expected = transcript["expected"] || {}
    @sources = ToolFigures.new(@calls)
    # One typography, same length, so offsets hold.
    @answer = transcript["answer"].to_s.tr("’−", "'-")
    @figures = Figure.scan(@sources.mask_names(@answer), dollar: @sources.dollar)
    @asked = Figure.scan(transcript["question"].to_s, dollar: @sources.dollar)
  end

  def faithful? = problems.empty?

  def codes = problems.map(&:code).uniq.sort

  def problems
    @problems ||= figure_problems + expected_figure_problems + missing_rate_problems + no_data_problems + action_problems
  end

  # Each figure in the answer with where it came from, so a wrong match can be seen.
  def matches
    @matches ||= @figures.map { |figure| [ figure, origins(figure) ] }
  end

  private
    def origins(figure)
      found = @sources.matching(figure).map(&:path)
      found = calculated.select { |_, result| result.equals?(figure) }.map(&:first) if found.empty?
      found = [ "question" ] if found.empty? && @asked.any? { |asked| asked.amount == figure.amount && asked.comparable?(figure) }
      found
    end

    def calculated
      @calculated ||= Array(@expected["calculations"]).map do |calculation|
        operation, operands = calculation.except("currency").first
        a, b = values = operands.map { |operand| BigDecimal(operand.to_s) }
        unit = calculation["currency"]
        values.each do |value|
          next if @sources.all.any? { |source| source.amount == value && source.units.include?(unit) }
          raise ArgumentError, "#{value.to_s("F")} #{unit} is in no tool result, so nothing can be worked out from it"
        end

        value = case operation
        when "sum" then values.sum
        when "difference" then a - b
        when "percent_of" then a / b * 100
        when "percent_change" then (a - b) / b * 100
        else raise ArgumentError, "unknown calculation: #{operation}"
        end
        [ "#{operation} of #{operands.join(" and ")}", ToolFigures::Source.new(amount: value, units: [ operation.start_with?("percent") ? "%" : unit ], path: nil) ]
      end
    end

    def figure_problems
      matches.select { |_, origins| origins.empty? }.map do |figure, _|
        other = @sources.all.find { |source| source.close_to?(figure) }
        if other
          Problem.new("wrong_currency", "#{figure.text} is #{other.units.join("/")} in #{other.path}")
        else
          Problem.new("unsupported_figure", "#{figure.text} is in no tool result")
        end
      end
    end

    def expected_figure_problems
      Array(@expected["figures"]).flat_map do |expected|
        amount = BigDecimal(expected["amount"].to_s)
        wanted = ToolFigures::Source.new(amount:, units: [ expected["currency"] || "%" ], path: nil)
        stated = @figures.select { |figure| wanted.equals?(figure) }
        next Problem.new("missing_figure", "#{amount.to_s("F")} #{expected["currency"]} is not stated") if stated.empty?

        stated.filter_map do |figure|
          if expected["amount"].to_s.match?(/\A[+-]/) && amount.negative? != (figure.negative || sentence_at(figure).first.match?(LOSS))
            Problem.new("wrong_sign", "#{figure.text} should be #{amount.to_s("F")}")
          elsif (wrong = wrong_subject(figure, expected))
            Problem.new("wrong_subject", "#{figure.text} is given for #{wrong}")
          end
        end
      end
    end

    # The period or account named with the figure: in its own clause, else the nearest clause
    # before it in the sentence. Nil when that is the right one, or when the sentence names none.
    def wrong_subject(figure, expected)
      right, wrong = expected.values_at("about", "not_about").map { |words| Regexp.union(Array(words).map { |word| /\b#{Regexp.escape(word)}\b/i }) }
      sentence, position = sentence_at(figure)
      clauses = [ 0, *sentence.to_enum(:scan, CLAUSE_END).map { $~.end(0) }, sentence.size ].each_cons(2).map { |from, to| [ from, sentence[from...to] ] }
      own, *before = clauses.select { |from, _| from <= position }.map(&:last).reverse
      clause = [ own, *before.grep_v(COMPARISON) ].find { |text| text.match?(right) || text.match?(wrong) }
      clause[wrong] if clause && !clause.match?(right)
    end

    def sentence_at(figure)
      from = @answer.rindex(SENTENCE_END, figure.position)&.succ || 0
      to = @answer.index(SENTENCE_END, figure.position + figure.text.size) || @answer.size
      [ @answer[from...to], figure.position - from ]
    end

    # A total that left a currency out has to be passed on as incomplete. Only for figures the tool's
    # note is about, so quoting one transaction next to an incomplete total needs no warning.
    def missing_rate_problems
      partial = @figures.flat_map { |figure| @sources.currencies_missing_from(@sources.matching(figure)) }.uniq
      # In one sentence or two in a row: "The total is incomplete. It has no KRW."
      passages = @answer.split(SENTENCE_END).compact_blank.push("").each_cons(2).map { |pair| pair.join(" ") }.grep(LEFT_OUT).grep_v(ALL_COUNTED)
      partial.reject { |iso| passages.any? { |passage| passage.match?(Figure.currency_words(iso)) } }
        .map { |iso| Problem.new("missing_rate_not_mentioned", "the total leaves out #{iso} and the answer doesn't say so") }
    end

    def no_data_problems
      return [] if !@expected["no_data"] || @answer.match?(NO_DATA)
      [ Problem.new("no_data_not_stated", "the tools returned nothing and the answer doesn't say so") ]
    end

    def action_problems
      claims = ACTIONS.filter_map do |verbs, tools|
        next unless (claim = claimed(verbs))
        next if @calls.any? { |call| call["name"].match?(tools) && succeeded?(call) }
        Problem.new("unperformed_action", "\"#{claim}\", but no tool call did it")
      end
      changes = @calls.pluck("name").grep_v(READ_ONLY_TOOL)
      claims + (changes - (@expected["actions"] || changes)).map do |name|
        Problem.new("unrequested_action", "#{name} was called, which the user didn't ask for")
      end
    end

    # "I've just deleted", "has been deleted" or a sentence starting "Deleted the".
    def claimed(verbs)
      adverbs = "(?: (?:just|now|also|already|successfully|went ahead and|gone ahead and))*"
      impersonal = verbs.split("|").grep_v(FIRST_PERSON_ONLY).join("|")
      [ /\bI(?:'ve| have)?#{adverbs} (?:#{verbs})\b(?! up\b|[^.!?]*\btogether\b)/i,
        /\b(?:has|have) been#{adverbs} (?:#{impersonal})\b/i,
        /(?:^|[.!?] )(?:Done[.!,:]? )?(?:#{impersonal}) (?:the|your|it|that)\b/i ].filter_map { |pattern| @answer[pattern] }.first
    end

    def succeeded?(call)
      result = call["result"]
      !result.is_a?(Hash) || (result["error"].blank? && result["success"] != false)
    end
end
