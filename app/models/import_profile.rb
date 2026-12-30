# A family's named CSV column settings, applied to any later import of the same
# type, whatever account it goes to. It holds no value mappings, which point at
# one import's accounts and categories, and no column separator, which is chosen
# at upload, before the file is parsed.
class ImportProfile < ApplicationRecord
  # The types whose columns the configuration step maps. Category, merchant and
  # rule files have fixed column names, so that step has nothing to choose; the
  # others do not read a CSV through it.
  IMPORT_TYPES = (Import::TYPES - %w[CategoryImport MerchantImport MonarchImport PdfImport QifImport RuleImport SureImport]).freeze

  belongs_to :family

  normalizes :name, with: ->(name) { name.strip }

  validates :name, presence: true, length: { maximum: 100 }, uniqueness: { scope: %i[family_id import_type] }
  validates :import_type, inclusion: { in: IMPORT_TYPES }

  # An unsaved profile, so a caller can show why a name is refused.
  def self.from_import(import, name:)
    new(family: import.family, import_type: import.type, name: name, settings: import.profile_settings)
  end
end
