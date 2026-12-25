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
  #   AuditedOrder.as_of(1.hour.ago)      # read-only relation at that instant
  #   AuditedOrder.versions               # full history, each row + _ts_system
  #   AuditedOrder.history(order.id)      # one record's version trail
  #
  # `versions` and `history` return Array<Hash> (same convention as NodeDB::KV).
  # Many versions share one primary key, and each carries `_ts_system`, so a
  # version is not a record.
  #
  # `as_of` returns a relation. Its bulk writes raise ArgumentError, because
  # Rails builds them without the AS OF clause and changes the current rows.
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
      # A read-only relation of the rows current at the given system time.
      # Accepts Time/DateTime or a millisecond epoch Integer.
      def as_of(time)
        NodeDB::RowScope.check(all, :as_of) # Only for its errors.
        relation = all.extending(NodeDB::RowScope::GroupedConditions, ReadOnlyRelation).readonly
        NodeDB::Bitemporal.at_system_time(relation, NodeDB::Bitemporal.system_time_ms(time))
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

    # Extends the relation of `as_of`. Chaining keeps it. docs/bitemporal.md
    # lists the calls that leave it.
    module ReadOnlyRelation # :nodoc:
      # The writers of ActiveRecord::Relation, and the counter methods of the
      # model, which a relation passes on.
      %i[
        update_all update update! delete_all delete delete_by destroy_all destroy destroy_by
        touch_all update_counters increment_counter decrement_counter reset_counters
        insert insert! insert_all insert_all! upsert upsert_all new build create create!
        first_or_create first_or_create! first_or_initialize find_or_create_by find_or_create_by!
        find_or_initialize_by create_or_find_by create_or_find_by!
      ].each do |writer|
        define_method(writer) do |*, **, &_block|
          raise ArgumentError, "as_of returns a read-only relation. It does not accept #{writer}"
        end
      end

      # `dup` copies no singleton module, so the copy has none of these checks.
      def dup = clone

      private

      # `unscope(:readonly)` and `readonly(false)` keep the records read-only.
      def exec_queries
        super do |record|
          record.readonly!
          record.extend(ReadOnlyRecord)
          yield record if block_given?
        end
      end
    end

    SUBQUERY_REFUSAL = "an as_of relation does not work as a subquery, " \
      "because NodeDB applies its time to the whole statement. Use pluck first"

    # NodeDB applies the AS OF of a subquery to the whole statement. The outer
    # query then reads old rows without an error, so `where(col: relation)`
    # raises for an `as_of` relation. Rails builds that condition here.
    module RefuseSubquery # :nodoc:
      def call(attribute, value)
        raise ArgumentError, SUBQUERY_REFUSAL if value.is_a?(ReadOnlyRelation)

        super
      end
    end
    ActiveRecord::PredicateBuilder::RelationHandler.prepend(RefuseSubquery)

    # The same for the values of a string condition, as in
    # `where("id IN (?)", relation)`. `where`, `where.not` and `having` build
    # those conditions here. Other conditions do not reach these methods.
    module RefuseBoundSubquery # :nodoc:
      private

      def build_bound_sql_literal(statement, values)
        raise ArgumentError, SUBQUERY_REFUSAL if values.any?(ReadOnlyRelation)

        super
      end

      def build_named_bound_sql_literal(statement, values)
        raise ArgumentError, SUBQUERY_REFUSAL if values.each_value.any?(ReadOnlyRelation)

        super
      end
    end
    # On Relation, not on QueryMethods: to name QueryMethods before Relation
    # exists raises NameError while this file loads.
    ActiveRecord::Relation.prepend(RefuseBoundSubquery)

    # Rails lets these three write from a read-only record.
    module ReadOnlyRecord # :nodoc:
      def delete = _raise_readonly_record_error

      def increment!(*, **) = _raise_readonly_record_error

      # `becomes` returns a new, writable object for the same row.
      def becomes(klass)
        super.tap do |record|
          record.readonly!
          record.extend(ReadOnlyRecord)
        end
      end
    end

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
