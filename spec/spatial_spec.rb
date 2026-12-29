require "spec_helper"

RSpec.describe NodeDB::Spatial, :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_adapter_geo_#{SecureRandom.hex(4)}" }
  let(:model) do
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      def self.name = "TestPlace"
      include NodeDB::Spatial
    end
  end

  before do
    conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, geom GEOMETRY) WITH (engine='spatial')")
    conn.execute("INSERT INTO #{name} (id, geom) VALUES ('near', ST_MakePoint(3.1, 1.5))")
  end
  after { conn.drop_collection(name, if_exists: true) }

  %w[pg native].each do |transport|
    context "over #{transport}" do
      before(:all) do
        next unless NODEDB_AVAILABLE

        NodedbHelper.connect!
        next if transport == "pg"

        config = ActiveRecord::Base.connection_db_config.configuration_hash
        ActiveRecord::Base.establish_connection(config.merge(transport: "native", port: NodedbHelper::NATIVE_PORT))
      end

      after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

      let(:box) { {min_lon: "3.0", min_lat: "1.0", max_lon: "4.0", max_lat: "2.0"} }

      it "takes numeric Strings" do
        expect(model.within_distance(lat: "1.5", lon: "3.1", meters: "1000").map(&:id)).to eq(["near"])
        expect(model.order_by_distance(lat: "1.5", lon: "3.1", as: "far_m").map { |r| r["far_m"].to_f }).to eq([0.0])
        expect(model.within_bbox(**box).map(&:id)).to eq(["near"])
      end

      it "raises for a value that is not a finite number" do
        [nil, "abc", "", Float::NAN, Float::INFINITY].each do |bad|
          %i[lat lon meters].each do |argument|
            args = {lat: 1.5, lon: 3.1, meters: 1000}.merge(argument => bad)
            expect { model.within_distance(**args) }.to raise_error(ArgumentError, /\A#{argument}:/)
          end
          %i[lat lon].each do |argument|
            args = {lat: 1.5, lon: 3.1}.merge(argument => bad)
            expect { model.order_by_distance(**args) }.to raise_error(ArgumentError, /\A#{argument}:/)
          end
          %i[min_lon min_lat max_lon max_lat].each do |argument|
            expect { model.within_bbox(**box.merge(argument => bad)) }
              .to raise_error(ArgumentError, /\A#{argument}:/)
          end
        end
      end

      describe "writes of a geometry" do
        def stored(id) = JSON.parse(model.find(id).geom)

        {
          "Symbol keys" => {type: "Point", coordinates: [7.25, 2.5]},
          "String keys" => {"type" => "Point", "coordinates" => [7.25, 2.5]}
        }.each do |label, point|
          it "stores a Hash with #{label} as GeoJSON" do
            place = model.create!(id: "hash", geom: point)
            expect(JSON.parse(place.geom)).to eq("type" => "Point", "coordinates" => [7.25, 2.5])
            expect(place.reload.geom).to be_a(String)
            expect(stored("hash")).to eq("type" => "Point", "coordinates" => [7.25, 2.5])
            expect(model.within_distance(lat: 2.5, lon: 7.25, meters: 1000).map(&:id)).to eq(["hash"])
          end

          it "updates to a Hash with #{label}" do
            place = model.find("near")
            place.geom = point
            expect(place.geom).to eq('{"type":"Point","coordinates":[7.25,2.5]}')
            place.save!
            expect(stored("near")).to eq("type" => "Point", "coordinates" => [7.25, 2.5])
            place.update!(geom: point.merge(point.keys.last => [8.5, 4.25]))
            expect(stored("near")).to eq("type" => "Point", "coordinates" => [8.5, 4.25])
            expect(model.within_distance(lat: 4.25, lon: 8.5, meters: 1000).map(&:id)).to eq(["near"])
          end
        end

        it "takes WKT, GeoJSON text and nil" do
          ["POINT(7.25 2.5)", '{"type":"Point","coordinates":[7.25,2.5]}'].each_with_index do |text, i|
            place = model.create!(id: "text#{i}", geom: text)
            expect(place.geom).to eq(text)
            expect(stored("text#{i}")).to eq("type" => "Point", "coordinates" => [7.25, 2.5])
          end
          expect(model.create!(id: "nil", geom: nil).reload.geom).to be_nil
        end
      end

      describe "order_by_distance" do
        let(:ordered) { model.order_by_distance(lat: 1.5, lon: 3.1) }

        before do
          conn.execute("INSERT INTO #{name} (id, geom) VALUES ('far', ST_MakePoint(5.0, 5.0))")
          conn.execute("INSERT INTO #{name} (id) VALUES ('none')")
        end

        it "returns every column and the distance, nearest first" do
          expect(ordered.map { |r| r.attributes.keys }).to all(eq(%w[id geom distance]))
          expect(ordered.map(&:id)).to eq(%w[near far none])
          expect(ordered.map { |r| r["distance"]&.to_f }).to match([0.0, be > 0, nil])
        end

        it "counts the rows, with and without a column" do
          expect(ordered.count).to eq(3)
          expect(ordered.size).to eq(3)
          expect(ordered.count(:id)).to eq(3)
          expect(ordered.limit(2).count).to eq(2)
          expect(ordered.distinct.count).to eq(3)
          expect(ordered.select(:id).count).to eq(3)
          expect(ordered.where(id: %w[near far]).count).to eq(2)
          expect(ordered.where(id: "nothing").count).to eq(0)
          expect(ordered.none.count).to eq(0)
          expect(ordered.count { |r| r.id == "far" }).to eq(1)
          # The row 'none' has no geometry.
          expect(ordered.reselect(:geom).count).to eq(2)
        end

        it "reads the keys in distance order" do
          expect(ordered.ids).to eq(%w[near far none])
          expect(ordered.pluck(:id)).to eq(%w[near far none])
          expect(ordered.limit(2).pluck(:id)).to eq(%w[near far])
        end

        it "works with the other relation methods" do
          expect(ordered.first.id).to eq("near")
          expect(ordered.last.id).to eq("none")
          expect(ordered.exists?).to be(true)
          expect(ordered.where(id: %w[far none]).map(&:id)).to eq(%w[far none])
          expect(ordered.select(:id).map { |r| r.attributes.keys }).to all(eq(%w[id geom distance]))
          expect(ordered.reselect(:id).map(&:id)).to eq(%w[near far none])
        end

        it "works with reverse_order and distinct" do
          expect(ordered.reverse_order.map(&:id)).to eq(%w[none far near])
          expect(ordered.distinct.map(&:id)).to eq(%w[near far none])
          expect(ordered.distinct.pluck(:id)).to eq(%w[near far none])
        end

        # Rails counts the primary key of an eager_load itself.
        it "leaves the count of an eager_load to Rails" do
          twins = "#{name}_t"
          conn.execute("CREATE COLLECTION #{twins} (id TEXT PRIMARY KEY, title TEXT) WITH (engine='document_strict')")
          stub_const("TestTwin", Class.new(ActiveRecord::Base) { self.table_name = twins })
          model.has_one :twin, class_name: "TestTwin", foreign_key: :id, primary_key: :id
          statements = []
          log = ->(*, payload) { statements << payload[:sql] }
          count = ActiveSupport::Notifications.subscribed(log, "sql.active_record") do
            ordered.eager_load(:twin).count
          end
          expect(count).to eq(3)
          expect(statements.last).to include(%(COUNT(DISTINCT "#{name}"."id")))
        ensure
          conn.drop_collection(twins, if_exists: true)
        end

        it "keeps the select of the scope before it" do
          relation = model.select(:id).order_by_distance(lat: 1.5, lon: 3.1)
          expect(relation.map { |r| r.attributes.keys }).to all(eq(%w[id geom distance]))
          expect(relation.map(&:id)).to eq(%w[near far none])
          expect(relation.count).to eq(3)
        end

        it "loads and tests rows after a spatial filter" do
          [
            model.within_distance(lat: 1.5, lon: 3.1, meters: 1000),
            model.within_bbox(**box)
          ].each do |filtered|
            relation = filtered.order_by_distance(lat: 1.5, lon: 3.1)
            expect(relation.map(&:id)).to eq(["near"])
            expect(relation.first.id).to eq("near")
            expect(relation.exists?).to be(true)
          end
        end
      end

      describe "order_by_distance with another table" do
        let(:places) { "#{name}_p" }
        let(:owners) { "#{name}_o" }
        let(:place) do
          stub_const("TestOwner", Class.new(ActiveRecord::Base))
          TestOwner.table_name = owners
          tname = places
          Class.new(ActiveRecord::Base) do
            self.table_name = tname
            def self.name = "TestOwnedPlace"
            include NodeDB::Spatial

            belongs_to :owner, class_name: "TestOwner"
          end
        end
        let(:ordered) { place.order_by_distance(lat: 1.5, lon: 3.1) }

        before do
          conn.execute("CREATE COLLECTION #{places} (id TEXT PRIMARY KEY, geom GEOMETRY, owner_id TEXT) WITH (engine='spatial')")
          conn.execute("CREATE COLLECTION #{owners} (id TEXT PRIMARY KEY, title TEXT) WITH (engine='document_strict')")
          conn.execute("INSERT INTO #{owners} (id, title) VALUES ('o1', 'first')")
          conn.execute("INSERT INTO #{places} (id, geom, owner_id) VALUES ('near', ST_MakePoint(3.1, 1.5), 'o1')")
          conn.execute("INSERT INTO #{places} (id, geom, owner_id) VALUES ('far', ST_MakePoint(5.0, 5.0), 'o1')")
        end

        after do
          conn.drop_collection(places, if_exists: true)
          conn.drop_collection(owners, if_exists: true)
        end

        def rows = conn.select_rows("SELECT id, owner_id FROM #{places}").sort

        # The joined `id` replaced the id of the place, so a write on such a
        # record went to another row.
        it "raises instead of loading records with the ids of the joined table" do
          [
            ordered.eager_load(:owner),
            ordered.includes(:owner).references(:owner),
            ordered.joins(:owner),
            ordered.left_joins(:owner),
            ordered.where.associated(:owner)
          ].each do |relation|
            expect { relation.to_a }.to raise_error(ArgumentError, /preload/)
            expect { relation.first }.to raise_error(ArgumentError, /preload/)
            expect { relation.destroy_all }.to raise_error(ArgumentError, /preload/)
          end
          expect(rows).to eq([["far", "o1"], ["near", "o1"]])
        end

        it "raises on a dup too" do
          expect { ordered.joins(:owner).dup.to_a }.to raise_error(ArgumentError, /preload/)
        end

        it "reads the ids of the model through a join" do
          [ordered.eager_load(:owner), ordered.joins(:owner), ordered.left_joins(:owner)].each do |relation|
            expect(relation.ids).to eq(%w[near far])
            expect(relation.count).to eq(2)
            expect(relation.exists?).to be(true)
          end
          expect(ordered.joins(:owner).reselect(:id).map(&:id)).to eq(%w[near far])
        end

        it "returns [] for none, with a join" do
          expect(ordered.joins(:owner).none.to_a).to eq([])
        end

        it "raises for a has_many :through, which joins" do
          stub_const("TestOwnedPlace", place)
          TestOwner.has_many :places, class_name: "TestOwnedPlace", foreign_key: :owner_id
          place.has_many :neighbours, through: :owner, source: :places
          neighbours = place.find("near").neighbours.order_by_distance(lat: 1.5, lon: 3.1)

          expect { neighbours.to_a }.to raise_error(ArgumentError, /preload/)
          expect(neighbours.ids).to eq(%w[near far])
        end

        it "writes through a join only the rows that the join matches" do
          conn.execute("INSERT INTO #{places} (id, geom, owner_id) VALUES ('lone', ST_MakePoint(3.2, 1.6), 'gone')")
          owned = -> { conn.select_rows("SELECT id, title FROM #{owners}") }

          expect(ordered.joins(:owner).update_all(owner_id: "o1")).to eq(2)
          expect(rows).to eq([["far", "o1"], ["lone", "gone"], ["near", "o1"]])
          expect(ordered.joins(:owner).delete_all).to eq(2)
          expect(rows).to eq([["lone", "gone"]])
          expect(owned.call).to eq([["o1", "first"]])
        end

        it "preloads the owner, and a write changes only that record" do
          records = ordered.preload(:owner).to_a
          expect(records.map(&:id)).to eq(%w[near far])
          expect(records.map { |r| r.owner.title }).to eq(%w[first first])
          expect(records.map { |r| r["distance"].to_f }).to match([0.0, be > 0])
          expect(ordered.includes(:owner).map(&:id)).to eq(%w[near far])

          records.first.update!(owner_id: "o2")
          expect(rows).to eq([["far", "o1"], ["near", "o2"]])
        end
      end

      # Rails puts the order, the limit and the offset into a subquery of
      # update_all and delete_all.
      %w[spatial document_strict].each do |engine|
        describe "bulk writes after order_by_distance on a #{engine} collection" do
          let(:written) { "#{name}_w" }
          let(:writable) do
            tname = written
            Class.new(ActiveRecord::Base) do
              self.table_name = tname
              def self.name = "TestWrittenPlace"
              include NodeDB::Spatial
            end
          end
          let(:ordered) { writable.order_by_distance(lat: 0, lon: 0) }

          before do
            conn.execute("CREATE COLLECTION #{written} (id TEXT PRIMARY KEY, geom GEOMETRY, label TEXT) WITH (engine='#{engine}')")
            # The number is the distance rank. It differs from the id order and
            # from the insert order: b, d, a, e, c is nearest first.
            {"a" => 3, "c" => 5, "e" => 4, "b" => 1, "d" => 2}.each do |id, lon|
              conn.execute("INSERT INTO #{written} (id, geom, label) VALUES ('#{id}', ST_Point(#{lon}, 0), 'n')")
            end
          end
          after { conn.drop_collection(written, if_exists: true) }

          def labels = conn.select_rows("SELECT id, label FROM #{written}").sort.to_h

          let(:unchanged) { %w[a b c d e].to_h { |id| [id, "n"] } }

          it "writes only the nearest rows under a limit" do
            expect(ordered.limit(2).update_all(label: "z")).to eq(2)
            expect(labels).to eq(unchanged.merge("b" => "z", "d" => "z"))
            expect(ordered.limit(2).delete_all).to eq(2)
            expect(labels.keys).to eq(%w[a c e])
          end

          it "applies an offset and a condition" do
            expect(ordered.offset(1).limit(2).update_all(label: "z")).to eq(2)
            expect(labels).to eq(unchanged.merge("a" => "z", "d" => "z"))
            expect(ordered.where(label: "n").limit(2).delete_all).to eq(2)
            expect(labels.keys).to eq(%w[a c d])
            expect(ordered.offset(2).delete_all).to eq(1)
            expect(labels.keys).to eq(%w[a d])
          end

          it "writes every row of the scope without a limit" do
            expect(ordered.update_all(label: "z")).to eq(5)
            expect(labels.values).to all(eq("z"))
            expect(ordered.where(id: %w[a c]).delete_all).to eq(2)
            expect(labels.keys).to eq(%w[b d e])
            expect(ordered.delete_all).to eq(3)
            expect(labels).to eq({})
          end

          let(:filtered) { writable.within_distance(lat: 0, lon: 0, meters: 350_000).order_by_distance(lat: 0, lon: 0) }

          # Builds before 38d9d9f91, released 0.7.2 included, raise.
          it "after a spatial filter writes the right rows, or raises and changes no row" do
            {filtered => %w[a b d], filtered.limit(2) => %w[b d], filtered.offset(1) => %w[a d]}.each do |relation, ids|
              conn.execute("UPDATE #{written} SET label = 'n' WHERE id <> ''")
              relation.update_all(label: "z")
              expect(labels).to eq(unchanged.merge(ids.to_h { |id| [id, "z"] }))
            rescue ActiveRecord::StatementInvalid
              expect(labels).to eq(unchanged)
            end
          end

          it "after a spatial filter deletes the right rows, or raises and deletes none" do
            filtered.limit(2).delete_all
            expect(labels).to eq(unchanged.except("b", "d"))
          rescue ActiveRecord::StatementInvalid
            expect(labels).to eq(unchanged)
          end

          it "writes the nearest rows after a spatial filter", :needs_unreleased_server do
            expect(filtered.limit(2).update_all(label: "z")).to eq(2)
            expect(filtered.offset(2).delete_all).to eq(1)
            expect(labels).to eq("b" => "z", "c" => "n", "d" => "z", "e" => "n")
          end
        end
      end

      it "raises for an as: that is not a bare identifier" do
        [nil, "body title", "a-b"].each do |as|
          expect { model.order_by_distance(lat: 1.5, lon: 3.1, as: as) }.to raise_error(ArgumentError, /\Aas:/)
        end
      end
    end
  end
end
