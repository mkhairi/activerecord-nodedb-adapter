module NodeDB
  # Include in a model backed by a BITEMPORAL NodeDB collection
  # (`create_collection ..., bitemporal: true`). NodeDB keeps every
  # committed version of each row; these helpers expose the system-time
  # read surface (`AS OF SYSTEM TIME <ms> | NULL`).
  #
  #   class AuditedOrder < ApplicationRecord
  #     include NodeDB::Bitemporal
  #   end
  #
  #   AuditedOrder.as_of(1.hour.ago)      # rows current at that instant
  #   AuditedOrder.versions               # full history, each row + _ts_system
  #   AuditedOrder.history(order.id)      # one record's version trail
  #
  # Rows come back as Array<Hash> (same convention as NodeDB::KV): the
  # temporal FROM-clause suffix doesn't compose with AR relations, and
  # history rows carry the extra `_ts_system` column.
  #
  # NodeDB records a delete as a tombstone version that repeats the old
  # values with `_ts_valid_until` at the minimum i64. `versions` and
  # `history` hide tombstones. Pass `include_tombstones: true` to see them.
  module Bitemporal
    extend ActiveSupport::Concern

    class_methods do
      # Rows current at the given system time. Accepts Time/DateTime or
      # a millisecond epoch Integer.
      def as_of(time)
        connection.select_all(
          "SELECT * FROM #{table_name} AS OF SYSTEM TIME #{NodeDB::Bitemporal.system_time_ms(time)}"
        ).to_a
      end

      # Every committed version of every row (audit-log semantics,
      # `AS OF SYSTEM TIME NULL`). Each row includes `_ts_system`, the
      # commit timestamp in ms. Sorted oldest-first client-side.
      def versions(include_tombstones: false)
        NodeDB::Bitemporal.version_rows(
          connection.select_all("SELECT #{version_select_list} FROM #{table_name} AS OF SYSTEM TIME NULL"),
          include_tombstones: include_tombstones
        )
      end

      # Version trail for a single record by primary key.
      def history(pk_value, include_tombstones: false)
        NodeDB::Bitemporal.version_rows(
          connection.select_all(
            "SELECT #{version_select_list} FROM #{table_name} AS OF SYSTEM TIME NULL " \
            "WHERE #{primary_key} = #{connection.quote(pk_value)}"
          ),
          include_tombstones: include_tombstones
        )
      end

      private

      # BUG-094 (#261): on 05905cb68, a native `SELECT * ... AS OF SYSTEM
      # TIME NULL` on a document_strict collection names only the declared
      # columns. It sends the three `_ts_*` values too, so they drop. A
      # named list keeps them on both transports. A schemaless collection
      # reads right with `SELECT *` and has no fixed column list, so it
      # keeps `*`. Revisit when upstream fixes it: go back to `SELECT *`.
      def version_select_list
        return "*" unless connection.send(:collection_storage, table_name) == "document_strict"

        # The schema cache list keeps ignored_columns, as `SELECT *` does.
        names = connection.schema_cache.columns(table_name).map(&:name) - NodeDB::Bitemporal::VERSION_COLUMNS
        (names.map { |c| connection.quote_column_name(c) } + NodeDB::Bitemporal::VERSION_COLUMNS).join(", ")
      end
    end

    VERSION_COLUMNS = %w[_ts_system _ts_valid_from _ts_valid_until].freeze
    TOMBSTONE_VALID_UNTIL = -(2**63)

    def self.version_rows(rows, include_tombstones:)
      rows = rows.to_a
      rows = rows.reject { |row| row["_ts_valid_until"].to_i == TOMBSTONE_VALID_UNTIL } unless include_tombstones
      rows.sort_by { |row| row["_ts_system"].to_i }
    end

    # Time-ish → millisecond epoch literal for AS OF SYSTEM TIME.
    def self.system_time_ms(time)
      case time
      when Integer then time
      else (time.to_time.to_f * 1000).round
      end
    end
  end
end
