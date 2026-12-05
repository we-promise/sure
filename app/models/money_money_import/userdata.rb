# Parses MoneyMoney's `userdata` blobs.
#
# Both `categories.userdata` and `accounts.userdata` use a length-prefixed
# serialisation, not plist or JSON:
#
#   "14:showInDiagrams,1:1,13:showInReports,1:0,"
#
# Every entry is "<length>:<key>," followed by "<length>:<value>,". Lengths are
# byte counts, so a 16-byte uuid arrives as 16 raw bytes and a budget arrives
# as the ASCII text "0.000000" rather than a packed double.
module MoneyMoneyImport::Userdata
  class Malformed < StandardError; end

  module_function

  def parse(blob)
    return {} if blob.nil?

    bytes = blob.to_s.b
    result = {}
    index = 0

    while index < bytes.bytesize
      key_length, index = read_length(bytes, index)
      key, index = read_field(bytes, index, key_length)
      value_length, index = read_length(bytes, index)
      value, index = read_field(bytes, index, value_length)
      result[key] = value
    end

    result
  rescue ArgumentError, TypeError
    raise Malformed, "userdata is not in MoneyMoney's length-prefixed format"
  end

  # The numeric fields are text, so "0.000000" has to be read as a float.
  def number(value)
    return nil if value.nil?

    text = value.to_s.strip
    return nil if text.empty?

    Float(text)
  rescue ArgumentError
    nil
  end

  # MoneyMoney stores the budget under "budget" and the period under
  # "budgetInterval". 0 is the only interval this database uses and it reads as
  # a monthly budget; other values are mapped where they are known and nil
  # everywhere else, so an unknown interval is never silently treated as
  # monthly.
  def budget(blob)
    data = parse(blob)
    amount = number(data["budget"])
    return nil if amount.nil? || amount.zero?

    { amount: amount, interval: number(data["budgetInterval"])&.to_i }
  end

  def read_length(bytes, index)
    colon = bytes.index(":", index)
    raise ArgumentError, "missing length prefix" if colon.nil?

    [ Integer(bytes[index...colon], 10), colon + 1 ]
  end

  def read_field(bytes, index, length)
    field = bytes[index, length].to_s.force_encoding(Encoding::UTF_8)
    # The serialiser terminates each field with a comma. getbyte, not [], which
    # returns a one-character String and would never equal the comma's ordinal.
    next_index = index + length
    next_index += 1 if bytes.getbyte(next_index) == ",".ord

    [ field, next_index ]
  end
end
