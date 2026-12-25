module NodeDB
  # Include in a model backed by a NodeDB spatial collection.
  #
  #   class Location < ApplicationRecord
  #     include NodeDB::Spatial
  #   end
  #
  #   Location.within_distance(lat: 40.75, lon: -73.98, meters: 1000)
  #   Location.order_by_distance(lat: 40.75, lon: -73.98)
  module Spatial
    extend ActiveSupport::Concern

    # Without a column, Rails puts the select list and its alias inside
    # COUNT, which NodeDB rejects. `count(:all)` leaves the list out. A
    # `reselect` removes the distance, and then Rails counts as usual.
    module CountRows # :nodoc:
      def count(column_name = nil)
        return super if block_given? || column_name || eager_loading? || select_values.none? { |v| v.to_s.start_with?("*, ST_Distance(") }

        super(:all)
      end
    end

    class_methods do
      def within_distance(lat:, lon:, meters:, column: :geom)
        lat = spatial_number!(:lat, lat)
        lon = spatial_number!(:lon, lon)
        meters = spatial_number!(:meters, meters)
        col = with_connection { |conn| conn.quote_column_name(column) }
        where(NodeDB::SQL::Spatial.within_distance(column: col, lat: lat, lon: lon, meters: meters))
      end

      def order_by_distance(lat:, lon:, column: :geom, as: :distance)
        lat = spatial_number!(:lat, lat)
        lon = spatial_number!(:lon, lon)
        # `as` goes into the SQL without quotes.
        unless /\A[A-Za-z_]\w*\z/.match?(as.to_s)
          raise ArgumentError, "as: must be a bare identifier, got #{as.inspect}"
        end
        col = with_connection { |conn| conn.quote_column_name(column) }
        expr = NodeDB::SQL::Spatial.distance_expr(column: col, lat: lat, lon: lon, as: as)
        # ORDER BY repeats the expression, because `pluck` and `count`
        # replace the select list.
        distance = Arel.sql(expr.delete_suffix(" AS #{as}"))
        select("*, #{expr}").order(distance.asc).extending(CountRows)
      end

      def within_bbox(min_lon:, min_lat:, max_lon:, max_lat:, column: :geom)
        min_lon = spatial_number!(:min_lon, min_lon)
        min_lat = spatial_number!(:min_lat, min_lat)
        max_lon = spatial_number!(:max_lon, max_lon)
        max_lat = spatial_number!(:max_lat, max_lat)
        col = with_connection { |conn| conn.quote_column_name(column) }
        where(NodeDB::SQL::Spatial.bbox_filter(
          column: col, min_lon: min_lon, min_lat: min_lat,
          max_lon: max_lon, max_lat: max_lat
        ))
      end

      private

      # A numeric String is a number here, because apps pass params.
      def spatial_number!(argument, value)
        number = Float(value, exception: false)
        return number if number&.finite?

        raise ArgumentError, "#{argument}: must be a finite number, got #{value.inspect}"
      end
    end
  end
end
