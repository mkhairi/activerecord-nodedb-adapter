module NodeDB
  # Include in a model backed by a NodeDB timeseries collection.
  #
  #   class Metric < ApplicationRecord
  #     include NodeDB::Timeseries
  #     self.primary_key = nil  # timeseries collections have no surrogate PK
  #   end
  #
  #   Metric.since(1.hour.ago).order(:timestamp)
  #   Metric.select(Metric.time_bucket("5 minutes")).group("bucket")
  #   Metric.group_by_bucket("5 minutes").average(:cpu)
  module Timeseries
    extend ActiveSupport::Concern

    # The type of a bucket key. NodeDB returns a timestamp for a TIMESTAMP
    # column, and epoch milliseconds for a BIGINT column.
    class BucketKey < ActiveRecord::Type::DateTime # :nodoc:
      def deserialize(value)
        return super unless /\A-?\d+\z/.match?(value.to_s)

        Time.at(Rational(value.to_i, 1000)).utc
      end
    end

    # The group of `group_by_bucket`. Rails reads `type_caster` to cast the keys.
    class Bucket < Arel::Nodes::NamedFunction # :nodoc:
      def type_caster = BucketKey.new
    end

    class_methods do
      def since(time)
        where(NodeDB::SQL::Timeseries.since_clause(time))
      end

      def until_time(time)
        where(NodeDB::SQL::Timeseries.until_clause(time))
      end

      def time_bucket(interval, as: :bucket)
        NodeDB::SQL::Timeseries.time_bucket(interval, as: as)
      end

      # Groups by time_bucket(interval, column). Call a calculation on the
      # result. The keys are Times.
      def group_by_bucket(interval, column: :timestamp)
        unless NodeDB::SQL::Timeseries::INTERVAL_RE.match?(interval.to_s)
          raise ArgumentError, "interval: must contain only digits, letters and spaces, got #{interval.inspect}"
        end
        # `column` goes into the SQL without quotes.
        unless NodeDB::SQL::Timeseries::ALIAS_RE.match?(column.to_s)
          raise ArgumentError, "column: must be a bare identifier, got #{column.inspect}"
        end

        group(Bucket.new("time_bucket", [Arel::Nodes.build_quoted(interval.to_s), Arel.sql(column.to_s)]))
      end
    end
  end
end
