module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module Type
        # Cast for NodeDB GEOMETRY columns.
        #
        # Currently a thin string passthrough. NodeDB parses the string on
        # write: WKT ("POINT(lon lat)") or GeoJSON, with no ST_GeomFromText.
        # A read returns GeoJSON. An undeclared field of a schemaless
        # collection is not parsed, and reads back as it was written. Replace
        # with rgeo-feature parsing when the caller side is ready for typed
        # geometry objects.
        class Geometry < ActiveModel::Type::Value
          def initialize(sql_type: nil)
            super()
          end

          def type = :geometry
          def cast(v) = v&.to_s
          def serialize(v) = cast(v)
        end
      end
    end
  end
end
