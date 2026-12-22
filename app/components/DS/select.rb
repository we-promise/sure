module DS
  class Select < ViewComponent::Base
    attr_reader :form, :method, :items, :selected_value, :placeholder, :variant, :searchable, :menu_placement, :options

    VARIANTS = %i[simple logo badge].freeze
    MENU_PLACEMENTS = %w[auto down up].freeze
    HEX_COLOR_REGEX = /\A#[0-9a-fA-F]{3}(?:[0-9a-fA-F]{3})?\z/
    RGB_COLOR_REGEX = /\Argb\(\s*\d{1,3}\s*,\s*\d{1,3}\s*,\s*\d{1,3}\s*\)\z/
    DEFAULT_COLOR = "#737373"

    def initialize(form:, method:, items:, selected: nil, placeholder: I18n.t("helpers.select.default_label"), variant: :simple, include_blank: nil, searchable: false, menu_placement: :auto, scoped_ids: false, omit_unless_selected: false, **options)
      @form = form
      @method = method
      @placeholder = placeholder
      @variant = variant
      @searchable = searchable
      @menu_placement = normalize_menu_placement(menu_placement)
      @scoped_ids = scoped_ids
      @omit_unless_selected = omit_unless_selected
      @options = options

      normalized_items = normalize_items(items)

      if include_blank
        normalized_items.unshift({
          value: nil,
          label: include_blank,
          object: nil
        })
      end

      @items = normalized_items
      @selected_value = selected
    end

    # Ids are "<method>_label"/"<method>_trigger" by default. Repeated rows (e.g. split rows) pass
    # scoped_ids so each row gets its own ids from the form scope and aria-labelledby resolves to
    # that row's label rather than the first one in the document.
    def label_id
      @scoped_ids ? form.field_id(method, :label) : "#{method}_label"
    end

    def trigger_id
      @scoped_ids ? form.field_id(method, :trigger) : "#{method}_trigger"
    end

    def listbox_id
      form.field_id(method, :listbox)
    end

    def selected_item
      items.find { |item| !item[:value].nil? && item[:value] == selected_value }
    end

    # Returns the color for a given item (used in :badge variant)
    def color_for(item)
      obj = item[:object]
      color = obj&.respond_to?(:color) ? obj.color : DEFAULT_COLOR

      return DEFAULT_COLOR unless color.is_a?(String)

      if color.match?(HEX_COLOR_REGEX) || color.match?(RGB_COLOR_REGEX)
        color
      else
        DEFAULT_COLOR
      end
    end

    # Returns the lucide_icon name for a given item (used in :badge variant)
    def icon_for(item)
      obj = item[:object]
      obj&.respond_to?(:lucide_icon) ? obj.lucide_icon : nil
    end

    # Returns true if the item has a logo (used in :logo variant)
    def logo_for(item)
      obj = item[:object]
      obj&.respond_to?(:logo_url) && obj.logo_url.present? ? Setting.transform_brand_fetch_url(obj.logo_url) : nil
    end

    # The logo (or lettermark) shown before an item's label in the :logo
    # variant, both in the menu and on the closed trigger. select_controller.js
    # copies the [data-select-logo] element onto the trigger when an option is
    # picked.
    def logo_markup(item)
      url = logo_for(item)
      content = if url
        helpers.image_tag(url, class: "w-6 h-6 rounded-full border border-secondary", loading: "lazy")
      else
        render(DS::FilledIcon.new(variant: :text, text: item[:label], size: "sm", rounded: true))
      end

      tag.span(content, class: "shrink-0", data: { select_logo: true })
    end

    # A disabled select shows its value like a disabled native <select>: the
    # trigger does not open and no field is submitted.
    def disabled?
      options[:disabled].present?
    end

    # Forms that use a select to change only part of a record need to tell an
    # untouched picker apart from an explicit blank choice. The hidden field
    # stays disabled (and therefore unsubmitted) until the user picks an option.
    def hidden_field_disabled?
      @omit_unless_selected && selected_value.blank?
    end

    def trigger_logo?
      variant == :logo && selected_item.present? && !selected_item[:value].nil?
    end

    # Returns true if the item represents a child/subcategory of another item
    # in the list (i.e. has a parent). Used to visually indent hierarchical
    # items such as categories with subcategories.
    def child?(item)
      obj = item[:object]
      obj&.respond_to?(:parent_id) && obj.parent_id.present?
    end

    # A child item carries both its own name and its full label; utils/child_row_names.js
    # shows the one that fits the rows around it.
    #
    # An item may give its label as markup too (`label_html`), e.g. to blur an
    # amount in privacy mode. `label` stays the plain text a search matches.
    def row_name(item)
      return tag.span(item[:label_html], class: "min-w-0", data: { select_label: true }) if item[:label_html]
      return item[:label] unless child?(item)

      safe_join([
        tag.span(item[:label], data: { full_name: true }),
        tag.span(item[:object].display_name, class: "hidden", data: { own_name: true })
      ])
    end

    private

      def normalize_menu_placement(value)
        normalized = value.to_s.downcase
        MENU_PLACEMENTS.include?(normalized) ? normalized : "auto"
      end

      def normalize_items(collection)
        collection.map do |item|
          case item
          when Hash
            {
              value: item[:value],
              label: item[:label],
              label_html: item[:label_html],
              object: item[:object]
            }
          else
            {
              value: item.id,
              label: item.name,
              object: item
            }
          end
        end
      end
  end
end
