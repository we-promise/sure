class DS::RadioOption < DesignSystemComponent
  def initialize(form:, field:, value:, label:, **options)
    @form = form
    @field = field
    @value = value
    @label = label
    @options = options
  end
end
