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

      it "raises for an as: that is not a bare identifier" do
        [nil, "body title", "a-b"].each do |as|
          expect { model.order_by_distance(lat: 1.5, lon: 3.1, as: as) }.to raise_error(ArgumentError, /\Aas:/)
        end
      end
    end
  end
end
