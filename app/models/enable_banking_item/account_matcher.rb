# Resolve the whole consent before writing any snapshots. A session UID is
# only an API address, never evidence of a product's persistent identity.
class EnableBankingItem::AccountMatcher
  def initialize(accounts, snapshots)
    @rows = Array(snapshots).grep(Hash).map { |row| row.transform_keys(&:to_s) }
    @keys = @rows.map { |row| hashes([ row["identification_hash"], *row["identification_hashes"] ]) }
    @stored = accounts.to_a.to_h { |account| [ account, hashes([ account.uid, *account.identification_hashes ]) ] }
  end

  def each
    return enum_for(:each) unless block_given?

    unique = @keys.flatten.group_by(&:itself).transform_values(&:size)
    matches = @keys.map do |keys|
      candidates = keys.select { |key| unique[key] == 1 }
      resolve(candidates, keys)
    end

    # Do not strand an old link by creating two replacements if its
    # snapshot lacks any clue as to which product it represented.
    unresolved = @stored.keys - matches.map(&:first).compact
    @rows.each_with_index do |row, index|
      account, uid = matches[index]
      next unless uid
      next if account && matches.count { |other, _| other == account } > 1

      next if !account && unresolved.any? { |old| old.uid == row["identification_hash"] && @stored[old].one? }

      yield row, account, uid
    end
  end

  private
    def hashes(values)
      values.compact.map(&:to_s).reject { |value| value.strip.empty? }.uniq
    end

    def resolve(keys, all_keys)
      return [] if keys.empty?

      # A formerly collapsed record may still own the shared primary UID.
      # Its saved alternatives can identify it even when its UID cannot.
      owners = keys.map { |key| @stored.select { |_, values| values.include?(key) }.keys }
      distinct = owners.select { |group| group.one? }.flatten.uniq
      if distinct.one?
        account = distinct.first
        # A partial consent can make a shared hash look unique. If both
        # products have other, conflicting keys, keep the old link intact.
        if (@stored.fetch(account) - all_keys).any? && (all_keys - @stored.fetch(account)).any?
          fresh = owners.index(&:empty?)
          return fresh ? [ nil, keys[fresh] ] : []
        end

        return [ account, account.uid ]
      end

      # Never guess between two previous links. A new row needs a hash
      # that is unique both in the response and in the stored accounts.
      return [] unless distinct.empty?

      index = owners.index(&:empty?)
      index ? [ nil, keys[index] ] : []
    end
end
