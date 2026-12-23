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
        with_connection do |conn|
          conn.select_all(
            "SELECT * FROM #{quoted_table_name} AS OF SYSTEM TIME #{NodeDB::Bitemporal.system_time_ms(time)}"
          ).to_a
        end
      end

      # Every committed version of every row (audit-log semantics,
      # `AS OF SYSTEM TIME NULL`). Each row includes `_ts_system`, the
      # commit timestamp in ms. Sorted oldest-first client-side.
      def versions(include_tombstones: false)
        NodeDB::Bitemporal.version_rows(
          with_connection { |conn| conn.select_all("SELECT * FROM #{quoted_table_name} AS OF SYSTEM TIME NULL") },
          include_tombstones: include_tombstones
        )
      end

      # Version trail for a single record by primary key.
      def history(pk_value, include_tombstones: false)
        NodeDB::Bitemporal.version_rows(
          with_connection do |conn|
            conn.select_all(
              "SELECT * FROM #{quoted_table_name} AS OF SYSTEM TIME NULL " \
              "WHERE #{primary_key} = #{conn.quote(pk_value)}"
            )
          end,
          include_tombstones: include_tombstones
        )
      end
    end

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
