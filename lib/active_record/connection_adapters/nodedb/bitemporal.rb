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
  # Rows come back as Array<Hash> (same convention as NodeDB::KV), because
  # history rows carry the extra `_ts_system` column.
  #
  # The helpers apply the conditions of the scope they are called on. In
  # `versions` and `history` each version is checked on its own values, so a
  # version that does not match is left out. `as_of` keeps the order of the
  # scope. `versions` and `history` ignore it.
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
        relation = NodeDB::Bitemporal.at_system_time(
          NodeDB::RowScope.check(all, :as_of), NodeDB::Bitemporal.system_time_ms(time)
        )
        NodeDB::RowScope.select_all(relation, "*").to_a
      end

      # Every committed version of every row (audit-log semantics,
      # `AS OF SYSTEM TIME NULL`). Each row includes `_ts_system`, the
      # commit timestamp in ms. Sorted oldest-first client-side.
      def versions(include_tombstones: false)
        relation = NodeDB::Bitemporal.at_system_time(NodeDB::RowScope.check(all, :versions).unscope(:order), "NULL")
        NodeDB::Bitemporal.version_rows(
          NodeDB::RowScope.select_all(relation, "*"),
          include_tombstones: include_tombstones
        )
      end

      # Version trail for a single record by primary key.
      def history(pk_value, include_tombstones: false)
        record = NodeDB::RowScope.where_key(
          NodeDB::RowScope.check(all, :history).unscope(:order), primary_key, pk_value
        )
        relation = NodeDB::Bitemporal.at_system_time(record, "NULL")
        NodeDB::Bitemporal.version_rows(
          NodeDB::RowScope.select_all(relation, "*"),
          include_tombstones: include_tombstones
        )
      end
    end

    TOMBSTONE_VALID_UNTIL = -(2**63)

    # The relation at `system_time`: ms, or "NULL" for all versions.
    def self.at_system_time(relation, system_time)
      relation.from("#{relation.model.quoted_table_name} AS OF SYSTEM TIME #{system_time}")
    end

    # One row never has two versions with the same `_ts_system`: the server
    # keeps only the last write of a transaction.
    def self.version_rows(rows, include_tombstones:)
      rows = rows.to_a
      rows = rows.reject { |row| row["_ts_valid_until"].to_i == TOMBSTONE_VALID_UNTIL } unless include_tombstones
      rows.sort_by { |row| row["_ts_system"].to_i }
    end

    # Time-ish → millisecond epoch literal for AS OF SYSTEM TIME. Rounds down:
    # a later millisecond can hold a version that did not exist yet. The round
    # to microseconds comes first, because `Time.at(ms / 1000.0)` holds a Float
    # that is up to 0.12 microseconds too low.
    def self.system_time_ms(time)
      case time
      when Integer then time
      else (time.to_time.to_r.round(6) * 1000).floor
      end
    end
  end
end
