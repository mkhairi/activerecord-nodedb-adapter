require "spec_helper"

RSpec.describe NodeDB::Timeseries, :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:collection_name) { "test_metrics_#{SecureRandom.hex(4)}" }

  before(:each) do
    conn.create_timeseries(collection_name) do |t|
      t.column :timestamp, "TIMESTAMP TIME_KEY"
      t.column :host, :text
      t.column :cpu, :float
    end

    tname = collection_name
    model_class = Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = nil
      include NodeDB::Timeseries
    end
    stub_const("TestMetric", model_class)

    # NodeDB rejects undeclared columns on a declared timeseries, and takes
    # epoch-ms integers for a TIMESTAMP TIME_KEY (what the
    # NodeDB::SQL::Timeseries clauses compare against).
    conn.execute("INSERT INTO #{collection_name} (timestamp, host, cpu) VALUES (#{Time.parse("2026-05-09 10:00:00 UTC").to_i * 1000}, 'web-01', 0.45)")
    conn.execute("INSERT INTO #{collection_name} (timestamp, host, cpu) VALUES (#{Time.parse("2026-05-09 10:05:00 UTC").to_i * 1000}, 'web-01', 0.55)")
    conn.execute("INSERT INTO #{collection_name} (timestamp, host, cpu) VALUES (#{Time.parse("2026-05-09 09:00:00 UTC").to_i * 1000}, 'db-01',  0.80)")
  end

  after(:each) { conn.drop_collection(collection_name, if_exists: true) }

  it "filters with since" do
    results = TestMetric.since(Time.parse("2026-05-09 09:30:00 UTC")).to_a
    expect(results.length).to eq(2)
  end

  it "returns the TIME_KEY as a Time" do
    expect(TestMetric.since(Time.parse("2026-05-09 09:30:00 UTC")).first.timestamp).to be_a(Time)
  end

  it "time_bucket produces valid SQL fragment" do
    bucket_expr = TestMetric.time_bucket("1 hour")
    expect(bucket_expr).to include("time_bucket('1 hour'")
    expect(bucket_expr).to include("timestamp")
  end

  %w[pg native].each do |transport|
    context "group_by_bucket over #{transport}" do
      before(:all) do
        next unless NODEDB_AVAILABLE

        NodedbHelper.connect!
        next if transport == "pg"

        config = ActiveRecord::Base.connection_db_config.configuration_hash
        ActiveRecord::Base.establish_connection(config.merge(transport: "native", port: NodedbHelper::NATIVE_PORT))
      end

      after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

      let(:nine) { Time.utc(2026, 5, 9, 9) }
      let(:ten) { Time.utc(2026, 5, 9, 10) }

      def with_model(name, ddl)
        conn.execute("CREATE COLLECTION #{name} #{ddl}")
        yield Class.new(ActiveRecord::Base) {
          self.table_name = name
          self.primary_key = nil
          def self.name = "TestBucket"
          include NodeDB::Timeseries
        }
      ensure
        conn.drop_collection(name, if_exists: true)
      end

      it "returns calculations with a Time key for each bucket" do
        bucketed = TestMetric.group_by_bucket("1 hour")
        expect(bucketed).to be_a(ActiveRecord::Relation)
        expect(bucketed.count).to eq(nine => 1, ten => 2)
        expect(bucketed.average(:cpu).transform_values { |v| v.round(6) }).to eq(nine => 0.8, ten => 0.5)
        expect(bucketed.sum(:cpu).transform_values { |v| v.round(6) }).to eq(nine => 0.8, ten => 1.0)
        expect(bucketed.minimum(:cpu)).to eq(nine => 0.8, ten => 0.45)
        expect(bucketed.maximum(:cpu)).to eq(nine => 0.8, ten => 0.55)
        expect(bucketed.count.keys).to all(be_a(Time))
      end

      it "chains with group, since and where" do
        expect(TestMetric.group_by_bucket("1h").group(:host).count)
          .to eq([nine, "db-01"] => 1, [ten, "web-01"] => 2)
        expect(TestMetric.group(:host).group_by_bucket("1h").count)
          .to eq(["db-01", nine] => 1, ["web-01", ten] => 2)
        expect(TestMetric.since(Time.utc(2026, 5, 9, 9, 30)).group_by_bucket(:"5m").count)
          .to eq(ten => 1, Time.utc(2026, 5, 9, 10, 5) => 1)
        expect(TestMetric.where(host: "nothing").group_by_bucket("1h").count).to eq({})
      end

      it "takes a BIGINT column of epoch milliseconds" do
        name = "test_metrics_big_#{SecureRandom.hex(4)}"
        with_model(name, "(ts BIGINT TIME_KEY, v FLOAT) WITH (engine='timeseries')") do |model|
          conn.execute("INSERT INTO #{name} (ts, v) VALUES (#{(ten.to_i + 300) * 1000}, 1.0)")
          expect(model.group_by_bucket("1h", column: "ts").count).to eq(ten => 1)
        end
      end

      it "gives a nil key to a NULL value of a document_strict column" do
        name = "test_metrics_null_#{SecureRandom.hex(4)}"
        with_model(name, "(id TEXT PRIMARY KEY, seen TIMESTAMP) WITH (engine='document_strict')") do |model|
          conn.execute("INSERT INTO #{name} (id, seen) VALUES ('a', #{ten.to_i * 1000})")
          conn.execute("INSERT INTO #{name} (id) VALUES ('b')")
          expect(model.group_by_bucket("1h", column: :seen).count).to eq(ten => 1, nil => 1)
        end
      end

      it "raises for an interval or a column that is not safe in SQL" do
        [nil, "", :"", "  ", "1 hour'", "1h') --"].each do |interval|
          expect { TestMetric.group_by_bucket(interval) }.to raise_error(ArgumentError, /\Ainterval:/)
        end
        [nil, "", :" ", "a b", "t.timestamp", "timestamp) --"].each do |column|
          expect { TestMetric.group_by_bucket("1h", column: column) }.to raise_error(ArgumentError, /\Acolumn:/)
        end
      end
    end
  end

  it "reads epoch milliseconds before 1970 in a bucket key" do
    expect(NodeDB::Timeseries::BucketKey.new.deserialize("-3600000")).to eq(Time.utc(1969, 12, 31, 23))
  end
end
