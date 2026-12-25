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

      it "raises for an as: that is not a bare identifier" do
        [nil, "body title", "a-b"].each do |as|
          expect { model.order_by_distance(lat: 1.5, lon: 3.1, as: as) }.to raise_error(ArgumentError, /\Aas:/)
        end
      end
    end
  end
end
