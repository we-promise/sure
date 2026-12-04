# The same data under every madhab, side by side. One dataset is loaded and
# shared, so the comparison costs a single set of queries.
class Zakat::Lens
  Column = Data.define(:madhab, :label, :result, :settings)

  attr_reader :dataset

  def initialize(dataset)
    @dataset = dataset
  end

  def columns
    @columns ||= Zakat::Profile::MADHABS.map do |madhab|
      profile = Zakat::Profile.new(madhab: madhab)
      result = Zakat::Calculator.new(dataset, profile: profile).result
      Column.new(madhab: madhab, label: profile.label, result: result, settings: profile.settings)
    end
  end

  # Topics where at least two schools answer differently, with each answer's
  # rule, so the page can colour the cells that explain a difference.
  def differences
    rulebook = Zakat::Rulebook.instance
    rulebook.contested_topics.map do |topic|
      {
        topic: topic,
        label: rulebook.topic_label(topic),
        answers: columns.to_h { |c| [ c.madhab, rulebook.rule_for(topic, c.settings[topic]).as_json.slice(:id, :title) ] }
      }
    end
  end

  def spread
    amounts = columns.map { |c| c.result.headline_amount }
    amounts.max - amounts.min
  end

  def as_json(*)
    {
      currency: dataset.currency,
      spread: spread.to_f,
      columns: columns.map do |c|
        { madhab: c.madhab, label: c.label, result: c.result.as_json(detail: false) }
      end,
      differences: differences
    }
  end
end
