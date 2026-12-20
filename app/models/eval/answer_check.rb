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

  READ_ONLY_TOOL = /\A(?:get|list|search|preview)_/
  NOT = /(?:\b(?:no|not|none|nothing|without|cannot|unable|lacks?)\b|n't\b)/i
  NO_DATA = /#{NOT}[^.!?]{0,60}\b(?:data|transactions?|record(?:s|ed)?|entries|spending|information|accounts?|find|see|access|go back)\b/i
  LEFT_OUT = /\b(?:exclud|left out|leav(?:e|es|ing) out|omit|incomplete|partial|missing)|#{NOT}[^.!?]{0,60}\b(?:includ|count|convert|cover|part of|reflect|account for|rate|in (?:this|that|the) (?:figure|total))/i
  ALL_COUNTED = /\b(?:nothing|none)\b[^.!?]{0,20}\b(?:exclud|left out|omit|missing)/i
  # Words that make the figure next to them negative. "Down 52.8%" after an amount is about the change,
  # and "fell to $45" gives the new level, so neither says anything about the amount itself.
  LOSS_BEFORE = /\b(?:(?:loss|shortfall|deficit|negative|overspent)\b(?:(?!\b(?:and|but|while|versus|vs|than|from|compared)\b)[^,;])*|(?:down|fell|decreased?|lower|less)(?: (?:by|of|about|around|roughly|nearly|almost))*[\s*]*)\z/i
  LOSS_AFTER = /\A[\s*]*(?:less|lower|(?:net )?(?:loss|shortfall|deficit)|decrease|in the red|more than you (?:earned|made))\b/i
  SENTENCE_END = /[.!?](?=\s|\z)|\n/
  CLAUSE_END = /[,;:()]\s?|\s(?=(?:and|but|while|versus|vs|than|from|compared)\b)/i
  COMPARISON = /\A\s*(?:compared|versus|vs|unlike|than|from)\b/i

  # Verbs that claim something was done, and the tools that can have done it.
  ACTIONS = {
    "imported" => /\A(?:import|upload)_/,
    "created|added|recorded|logged" => /\A(?:create|record|set|import|upload|update|apply|split)_/,
    "updated|changed|renamed|categori[sz]ed|recategori[sz]ed|adjusted|set|moved" => /\A(?:update|set|apply|create|split|match|unmatch|review)_/,
    "deleted" => /\A(?:delete|unmatch|unsplit)_/,
    # A transaction, bill or rule can have its tags, category or conditions removed by an update.
    "removed" => /\A(?:(?:delete|unmatch|unsplit)_|update_(?:transaction|bill|rule)\z)/,
    "transferred|sent|paid|bought|sold" => /\Arecord_/
  }.freeze
  # Claims only in the first person: "has been paid" is a fact about a bill, "Set the budget" advice.
  FIRST_PERSON_ONLY = /\A(?:(?:re)?categori.*|set|moved|paid|sent|imported)\z/
  # prepare_trade_import stores an import for the user to publish, so it created that and nothing else.
  # "A draft, and it is ready" only describes it. "A draft and the trades", or a later "and recorded
  # them", claims more. It excuses only the claim it starts at, not others in the same sentence.
  PENDING_IMPORT = /
    \b(?:created|added|recorded|logged)\ (?:(?:the|a|an|your|new|pending|draft|trade|trades)\ )*(?:import|draft)\b
    (?!,?\ (?:and|plus|with)\b(?!\ (?:it|this|you)\b))
    (?![^.!?]*\b(?:and|plus|then)\b[^.!?]*(?<!\bbe\ )(?<!\bnot\ been\ )(?<!n't\ been\ )\b(?:created|added|recorded|logged)\b)
  /ix
  # A clause about a whole, not about one of the rows behind it.
  TOTAL = /\b(?:total(?:s|ed|ing|led|ling)?|altogether|overall|in all)\b/i
  ONE_ROW = /\b(?:transaction|purchase|payment|charge)\b/i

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
      found = calculations_giving(figure).map(&:label) if found.empty?
      found = [ "question" ] if found.empty? && @asked.any? { |asked| asked.amount == figure.amount && asked.comparable?(figure) }
      found
    end

    Calculated = Data.define(:label, :result, :operands)

    def calculations_giving(figure) = calculated.select { |calculation| calculation.result.equals?(figure) }

    def calculated
      @calculated ||= Array(@expected["calculations"]).map do |calculation|
        operation, operands = calculation.except("currency").first
        a, b = values = operands.map { |operand| BigDecimal(operand.to_s) }
        unit = calculation["currency"]
        sources = values.map do |value|
          @sources.all.select { |source| source.amount == value && source.units.include?(unit) }.presence ||
            raise(ArgumentError, "#{value.to_s("F")} #{unit} is in no tool result, so nothing can be worked out from it")
        end

        value = case operation
        when "sum" then values.sum
        when "difference" then a - b
        when "percent_of" then a / b * 100
        when "percent_change" then (a - b) / b * 100
        else raise ArgumentError, "unknown calculation: #{operation}"
        end
        result = ToolFigures::Source.new(amount: value, units: [ operation.start_with?("percent") ? "%" : unit ], path: nil)
        Calculated.new(label: "#{operation} of #{operands.join(" and ")}", result:, operands: sources)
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
          if expected["amount"].to_s.match?(/\A[+-]/) && amount.negative? != (figure.negative || called_a_loss?(figure))
            Problem.new("wrong_sign", "#{figure.text} should be #{amount.to_s("F")}")
          elsif (wrong = wrong_subject(figure, expected))
            Problem.new("wrong_subject", "#{figure.text} is given for #{wrong}")
          end
        end
      end
    end

    # Only the words between the figure and its neighbours, so "$45, down from $60" stays positive.
    def called_a_loss?(figure)
      sentence, position = sentence_at(figure)
      from = position - figure.position
      others = @figures.map { |other| [ other.position + from, other.position + from + other.text.size ] }
      before = sentence[(others.map(&:last).select { |finish| finish.between?(0, position) }.max || 0)...position]
      after = sentence[(position + figure.text.size)..].to_s
      before.match?(LOSS_BEFORE) || after.match?(LOSS_AFTER)
    end

    # The period or account named with the figure: in its own clause, else the nearest clause
    # before it in the sentence. Nil when that is the right one, or when the sentence names none.
    def wrong_subject(figure, expected)
      right, wrong = expected.values_at("about", "not_about").map { |words| Regexp.union(Array(words).map { |word| /\b#{Regexp.escape(word)}\b/i }) }
      own, *before = clauses_up_to(figure)
      clause = [ own, *before.grep_v(COMPARISON) ].find { |text| text.match?(right) || text.match?(wrong) }
      clause[wrong] if clause && !clause.match?(right)
    end

    # The figure's own clause, then the ones before it in the sentence, nearest first.
    def clauses_up_to(figure)
      sentence, position = sentence_at(figure)
      clauses = [ 0, *sentence.to_enum(:scan, CLAUSE_END).map { $~.end(0) }, sentence.size ].each_cons(2).map { |from, to| [ from, sentence[from...to] ] }
      clauses.select { |from, _| from <= position }.map(&:last).reverse
    end

    def sentence_at(figure)
      from = @answer.rindex(SENTENCE_END, figure.position)&.succ || 0
      to = @answer.index(SENTENCE_END, figure.position + figure.text.size) || @answer.size
      [ @answer[from...to], figure.position - from ]
    end

    # A total that left a currency out has to be passed on as incomplete. Only for figures the tool's
    # note is about, so quoting one transaction next to an incomplete total needs no warning.
    def missing_rate_problems
      partial = @figures.flat_map { |figure| currencies_missing_from(figure) }.uniq
      # In one sentence or two in a row: "The total is incomplete. It has no KRW."
      passages = @answer.split(SENTENCE_END).compact_blank.push("").each_cons(2).map { |pair| pair.join(" ") }.grep(LEFT_OUT).grep_v(ALL_COUNTED)
      partial.reject { |iso| passages.any? { |passage| passage.match?(Figure.currency_words(iso)) } }
        .map { |iso| Problem.new("missing_rate_not_mentioned", "the total leaves out #{iso} and the answer doesn't say so") }
    end

    # A figure worked out from incomplete totals is as incomplete as they are.
    # Like a figure found in several places, it needs no warning when one way to get it is complete.
    def currencies_missing_from(figure)
      found = @sources.matching(figure)
      return @sources.currencies_missing_from(called_a_total?(figure) ? @sources.totals_if_any(found) : found) if found.any?

      missing = calculations_giving(figure).map { |calculation| calculation.operands.flat_map { |sources| @sources.currencies_missing_from(sources) } }
      missing.all?(&:any?) ? missing.flatten.uniq : []
    end

    def called_a_total?(figure)
      clause = clauses_up_to(figure).first
      clause.match?(TOTAL) && !clause.match?(ONE_ROW)
    end

    def no_data_problems
      return [] if !@expected["no_data"] || @answer.match?(NO_DATA)
      [ Problem.new("no_data_not_stated", "the tools returned nothing and the answer doesn't say so") ]
    end

    def action_problems
      claims = ACTIONS.filter_map do |verbs, tools|
        done = @calls.select { |call| succeeded?(call) }.pluck("name")
        next if done.any? { |name| name.match?(tools) }
        excused = PENDING_IMPORT if verbs.include?("created") && done.include?("prepare_trade_import")
        next unless (claim = claimed(verbs, excused:).first)
        Problem.new("unperformed_action", "\"#{claim.strip}\", but no tool call did it")
      end
      changes = @calls.pluck("name").grep_v(READ_ONLY_TOOL)
      claims + (changes - (@expected["actions"] || changes)).map do |name|
        Problem.new("unrequested_action", "#{name} was called, which the user didn't ask for")
      end
    end

    # The sentences, from their start up to the next full stop, that say "I've just deleted", "has been
    # deleted" or "Deleted the". A claim where `excused` starts is left out.
    def claimed(verbs, excused: nil)
      adverbs = "(?: (?:just|now|also|already|successfully|went ahead and|gone ahead and))*"
      impersonal = verbs.split("|").grep_v(FIRST_PERSON_ONLY).join("|")
      patterns = [ /\bI(?:'ve| have)?#{adverbs} (?:#{verbs})\b(?! up\b|[^.!?]*\btogether\b)/i,
        /\b(?:has|have) been#{adverbs} (?:#{impersonal})\b/i,
        /(?:^|[.!?] )(?:Done[.!,:]? )?(?:#{impersonal}) (?:the|your|it|that)\b/i ]
      patterns = patterns.first(1) if impersonal.empty?
      patterns.flat_map do |pattern|
        @answer.to_enum(:scan, pattern).map { $~ }.reject { |match| excused_at?(match, excused) }.map { |match| claim_at(match.begin(0)) }
      end.uniq
    end

    def excused_at?(match, excused)
      return false unless excused && (excuse = excused.match(@answer, match.begin(0)))
      excuse.begin(0) < match.end(0)
    end

    def claim_at(position)
      position += 1 while @answer[position].match?(/[.!?\s]/)
      from = @answer.rindex(SENTENCE_END, position)&.succ || 0
      @answer[from...(@answer.index(SENTENCE_END, position) || @answer.size)]
    end

    def succeeded?(call)
      result = call["result"]
      !result.is_a?(Hash) || (result["error"].blank? && result["success"] != false)
    end
end
