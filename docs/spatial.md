# Spatial Engine

NodeDB spatial uses R*-tree indexing, geohash, H3, and OGC predicates
compatible with PostGIS function names.

> **Status on NodeDB 0.7.2 (`afd208b`):** geometry writes, the read
> accessors (`ST_AsText`, `ST_X`, `ST_Y`) and the three helpers below work
> over pgwire and native. Some relation methods raise on the two filters. See
> [Limits](#limits).

## Setup

```ruby
# Migration
create_collection :places, engine: :spatial do |t|
  t.column :id,   "INT PRIMARY KEY"
  t.column :geom, "GEOMETRY"
  t.text   :label
end

# Model
class Place < ApplicationRecord
  include NodeDB::Spatial
end
```

## Geometry writes

```ruby
conn = ActiveRecord::Base.connection
conn.execute(<<~SQL)
  INSERT INTO places (id, geom, label)
  VALUES (1, ST_MakePoint(101.6869, 3.1390), 'KL')
SQL

conn.select_all("SELECT id, geom, label FROM places").to_a
# => [{ "id" => 1,
#       "geom" => "{\"coordinates\":[101.6869,3.139],\"type\":\"Point\"}",
#       "label" => "KL" }]
```

`ST_GeomFromText('POINT(101.6869 3.1390)')` also writes a geometry.

A model attribute takes WKT, GeoJSON text or a GeoJSON Hash:
`Place.create!(id: 2, geom: {type: "Point", coordinates: [101.6869, 3.139]})`.
Coordinates must be Integers or Floats. A parameters object is not a Hash, so
permit a request parameter first and call `to_h` on it.

## Predicate helpers

Each helper returns a relation. `column:` names the geometry column and
defaults to `:geom`.

The coordinates, `meters:` and the box values must be finite numbers. A
numeric String such as `"3.1"` works. `as:` must be a bare identifier. Any
other value raises `ArgumentError`.

```ruby
Place.within_distance(lat: 40.75, lon: -73.98, meters: 1000)
Place.order_by_distance(lat: 40.75, lon: -73.98).limit(10)
Place.within_bbox(min_lon: -74.0, min_lat: 40.7, max_lon: -73.9, max_lat: 40.8)
```

They send this SQL, shown without quoting, the table prefix and the `WHERE`
parentheses:

```sql
SELECT * FROM places WHERE ST_DWithin(geom, ST_Point(-73.98, 40.75), 1000.0)
SELECT *, ST_Distance(geom, ST_Point(-73.98, 40.75)) AS distance FROM places ORDER BY ST_Distance(geom, ST_Point(-73.98, 40.75)) ASC LIMIT 10
SELECT * FROM places WHERE ST_Intersects(geom, ST_MakeEnvelope(-74.0, 40.7, -73.9, 40.8))
```

`order_by_distance` adds a `distance` attribute in meters. `as:` renames it.
It is a Float on NodeDB `38d9d9f91` and newer, and a String on older builds, so
call `to_f` on it. It is `nil` for a row with no geometry,
and that row sorts last.

`count` counts the rows, and that includes a row with no geometry. `ids`,
`pluck`, `last`, `reverse_order`, `update_all` and `delete_all` work too.
With `limit` or `offset`, the two writes change only the rows that the
relation selects.

### Limits

Measured over pgwire and native, on spatial, document_strict and columnar
collections. The filter column is from `6dc90172e`. The `order_by_distance`
column is from released 0.7.2 and `9d7f4d910`.

| Call | `within_bbox`, `within_distance` | `order_by_distance` without a filter |
|------|----------------------------------|---------------------|
| load, `limit`, `exists?`, `size` on a loaded relation | works | works |
| `count` | raises | works |
| `count(:id)`, `size` on an unloaded relation | raises | works |
| `distinct` | raises | works |
| `pluck(:id)` | works | works |

The calls that raise give `ActiveRecord::StatementInvalid`. To count rows,
use a call that works:

```ruby
Place.within_bbox(min_lon: -74.0, min_lat: 40.7, max_lon: -73.9, max_lat: 40.8).pluck(:id).size
Place.within_distance(lat: 40.75, lon: -73.98, meters: 1000).pluck(:id).size
```

A filter and `order_by_distance` together load, and `first` and `exists?`
work. `count` without a `limit` raises on that combination. Builds before `38d9d9f91`, released 0.7.2 included,
raise for `ids`, `pluck`, `update_all` and `delete_all` too. To read the keys in
distance order there, load the records:

```ruby
Place.within_distance(lat: 40.75, lon: -73.98, meters: 1000)
  .order_by_distance(lat: 40.75, lon: -73.98)
  .map(&:id)
```

A `group` on an `order_by_distance` relation raises.

With `joins`, `left_joins`, `eager_load` or a `has_many :through`, `ids`,
`count`, `exists?`, `update_all` and `delete_all` work, but loading records
raises `ArgumentError`. The `*` in the
select list takes the joined columns too, and a joined `id` replaces the id of
the record. Use `preload`, or `includes` without `references`:

```ruby
Place.order_by_distance(lat: 40.75, lon: -73.98).preload(:owner)
```

The check reads `joins`, `left_joins` and `eager_load` only. A join that is
written inside `from(...)` still loads, and the joined `id` replaces the id.

The distance expression names the geometry column without its table. When the
joined table has a column of the same name, `ids` and `pluck` raise.

`within_bbox`:

- A point on the edge of the box matches. A NULL geometry never matches.
- A line or polygon matches by its real shape, not by its bounding box.
- A box with zero width or zero height raises.
- The box does not cross the antimeridian. A `min_lon` greater than
  `max_lon` gives the same box as the two values swapped. So `170` to `-170`
  covers the 340 degrees through longitude 0. Use two boxes:

```ruby
Place.within_bbox(min_lon: 170, min_lat: -10, max_lon: 180, max_lat: 10)
  .or(Place.within_bbox(min_lon: -180, min_lat: -10, max_lon: -170, max_lat: 10))
```

`within_distance` finds points on both sides of the antimeridian.

The two-box query reads every row and uses no spatial index. NodeDB
uses the index only for one `ST_DWithin` or `ST_Intersects` call, alone or
under `AND`.

## Without a geometry column: document_strict + Ruby haversine

For plain lat/lon columns, compute the distance in Ruby. `near` loads every
row, so use it for small collections:

```ruby
create_document_strict :locations do |t|
  t.text  :id, primary_key: true
  t.text  :name
  t.float :lat
  t.float :lon
end

class Location < ApplicationRecord
  RADIUS_KM = 6371.0

  def self.near(lat, lon, km)
    all.select { |l| haversine(lat, lon, l.lat, l.lon) <= km }
  end

  def self.haversine(lat1, lon1, lat2, lon2)
    d_lat = (lat2 - lat1) * Math::PI / 180
    d_lon = (lon2 - lon1) * Math::PI / 180
    a = Math.sin(d_lat / 2)**2 +
        Math.cos(lat1 * Math::PI / 180) * Math.cos(lat2 * Math::PI / 180) *
        Math.sin(d_lon / 2)**2
    RADIUS_KM * 2 * Math.atan2(Math.sqrt(a), Math.sqrt(1 - a))
  end
end
```
