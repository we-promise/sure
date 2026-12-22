# The prompt a generation sends. Every prompt is a folder in app/prompts:
#
#   app/prompts/<name>/instructions.txt.erb   the system prompt
#   app/prompts/<name>/input.txt.erb          the user message, filled with the request's items
#   app/prompts/<name>/context.txt.erb        chat's: what follows the instructions, even an override
#
# rendered by RubyLLM.render_prompt, with partials under app/prompts/shared/. Which prompt runs is
# the first that applies:
#
#   1. the family's version (Family::AiPromptable#ai_prompt_version), for the features a family can
#      choose one for: a folder below, or its own words, which replace the instructions as plain text
#      (never compiled: ERB runs Ruby, and a family admin isn't trusted with the server);
#   2. the route entry's `prompt:`, set by the instance admin;
#   3. the variant that suits the entry's endpoint (automatic);
#   4. the feature's default folder.
#
# For whichever folder was chosen, `<part>.<locale>.txt.erb` is used when it exists.
class Ai::Prompt
  ROOT = Rails.root.join("app/prompts")

  # Features whose instructions a family can override, and the Family::AiPromptable key: one per
  # feature, whichever provider serves it.
  OVERRIDES = { categorize: :categorize_transactions, detect_merchants: :detect_merchants, chat: :chat_system }.freeze

  # The features with a variant for some endpoints, and their folder: `_anthropic` for Claude, and
  # `_simple`, where there is one, for an OpenAI-compatible server that isn't OpenAI's own.
  VARIANTS = { categorize: "categorize_transactions", detect_merchants: "detect_merchants", enhance_merchants: "enhance_merchants",
               bill_setup: "bill_setup" }.freeze

  # The versions a family can choose for those, by the end of their folder's name.
  VERSIONS = { "standard" => "", "simple" => "_simple", "anthropic" => "_anthropic" }.freeze

  # The family's choice for merchants covers finding their websites and logos too.
  VERSIONED = OVERRIDES.merge(enhance_merchants: :detect_merchants).freeze

  # A part the folder doesn't have is nil.
  Rendered = Data.define(:instructions, :input, :context)

  def self.for(feature, default:, route:, family:, locale:, locals:)
    new(feature, default:, route:, family:, locale:).render(**locals)
  end

  # The folder that suits `endpoint`, for an entry that names none; nil for a feature with one folder.
  def self.automatic(feature, endpoint)
    base = VARIANTS[Ai::Routes.source_of(feature)]   # a shadow runs its primary's
    return if base.nil? || endpoint.protocol == :jev
    return "#{base}_anthropic" if endpoint.protocol == :anthropic

    simple = "#{base}_simple"
    exists?(simple) && endpoint.custom_server? ? simple : base
  end

  # The folder of one version of a feature's prompt, or nil when it has no such version.
  def self.version_folder(feature, version)
    base = VARIANTS[feature.to_sym]
    folder = "#{base}#{VERSIONS[version]}" if base && VERSIONS.key?(version)
    folder if folder && exists?(folder)
  end

  # The version a folder is, or nil for one that isn't a version (a config file can name any).
  def self.version_of(folder)
    VARIANTS.each_value { |base| VERSIONS.each { |version, ending| return version if folder == "#{base}#{ending}" } }
    nil
  end

  def self.exists?(name) = ROOT.join(name.to_s, "instructions.txt.erb").exist?

  # The template RubyLLM.render_prompt takes for a folder's part: `<part>.<locale>` when the folder
  # has one for `locale`, else `<part>`.
  def self.template(name, part, locale)
    localized = "#{part}.#{locale}" if locale.present?
    "#{name}/#{localized && ROOT.join(name.to_s, "#{localized}.txt.erb").exist? ? localized : part}"
  end

  def initialize(feature, default:, route:, family:, locale:)
    @feature = feature.to_sym
    @name = (family_folder(family) || route&.prompt.presence || (self.class.automatic(@feature, route.endpoint) if route) || default).to_s
    @family = family
    @locale = locale&.to_s
    raise ArgumentError, "no prompt folder app/prompts/#{@name}" unless self.class.exists?(@name)
  end

  def render(**locals)
    Rendered.new(instructions: override_text || part("instructions", **locals), input: part("input", **locals),
                 context: part("context", **locals))
  end

  private
    def family_folder(family)
      key = VERSIONED[@feature]
      self.class.version_folder(@feature, family.ai_prompt_version(key)) if key && family
    end

    def override_text
      key = OVERRIDES[@feature]
      key && @family&.ai_prompt(key)
    end

    def part(part, **locals)
      return unless ROOT.join(@name, "#{part}.txt.erb").exist?

      RubyLLM.render_prompt(self.class.template(@name, part, @locale), **locals)
    end
end
