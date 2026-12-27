module NodeDB
  # A result can hold the columns of two rows, as for `SELECT a.*, b.*`. Rails
  # keeps the last value of a name, so a record gets the id of the other row,
  # and a write goes to that row. Builds before `65122e5b6`, released 0.7.2
  # included, also return both sides for `"t".*` in a join of a collection to
  # itself.
  module DuplicateColumns # :nodoc:
    def _load_from_sql(result_set, &block)
      DuplicateColumns.check!(result_set, self) if adapter_class <= ActiveRecord::ConnectionAdapters::NodedbAdapter
      super
    end

    # A result raises for one of two reasons. Its column list comes twice, as
    # in a join of a collection to itself. There the values prove nothing,
    # because older builds return the other row on both sides. Or two columns of
    # one name differ in a row. Equal ones are harmless, as in `select(:id)`
    # after a ranked search.
    def self.check!(result, model)
      columns = result.columns
      return if columns.uniq.size == columns.size

      name = both_sides?(columns) ? columns.first : differing_name(result)
      return unless name

      raise ArgumentError, "the result for #{model.name} has the column #{name.inspect} twice, and a record can " \
        "hold only one of them. For a join of a collection to itself, use preload or select the columns by name. " \
        "For a computed or joined column, use another alias"
    end

    def self.both_sides?(columns)
      half = columns.size / 2
      columns.size.even? && columns.first(half) == columns.last(half)
    end
    private_class_method :both_sides?

    def self.differing_name(result)
      columns = result.columns
      positions = columns.each_index.group_by { |index| columns[index] }.select { |_, at| at.many? }
      positions.find { |_, at| result.rows.any? { |row| row.values_at(*at).uniq.size > 1 } }&.first
    end
    private_class_method :differing_name
  end
end
