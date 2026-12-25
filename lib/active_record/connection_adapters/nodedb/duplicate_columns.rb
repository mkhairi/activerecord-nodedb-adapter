module NodeDB
  # NodeDB returns the columns of both sides for `"t".*` in a join of a
  # collection to itself. Rails keeps the last value of a name, so a record
  # gets the id of the other row, and a write goes to that row.
  module DuplicateColumns # :nodoc:
    def _load_from_sql(result_set, &block)
      DuplicateColumns.check!(result_set, self) if adapter_class <= ActiveRecord::ConnectionAdapters::NodedbAdapter
      super
    end

    # Two columns of one name with the same value in each row are harmless,
    # as in `select(:id)` after a ranked search.
    def self.check!(result, model)
      columns = result.columns
      return if columns.uniq.size == columns.size

      positions = columns.each_index.group_by { |index| columns[index] }.values.select(&:many?)
      twice = positions.find { |at| result.rows.any? { |row| row.values_at(*at).uniq.size > 1 } }
      return unless twice

      raise ArgumentError, "the result for #{model.name} has the column #{columns[twice.first].inspect} twice, " \
        "with different values, so a record takes the value of the last one. NodeDB returns both sides " \
        "of a join of a collection to itself. Select the columns by name, or use preload"
    end
  end
end
