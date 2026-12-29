require "spec_helper"

RSpec.describe "Model concerns and the connection lease", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_adapter_lease_#{SecureRandom.hex(4)}" }

  after { conn.drop_collection(name, if_exists: true) }

  def model(concern, primary_key: "id")
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = primary_key
      include concern
    end
  end

  # The suite's own thread holds a permanent lease, and `connection` never
  # raises on such a thread. A new thread starts with no lease.
  def without_lease
    was = ActiveRecord.permanent_connection_checkout
    ActiveRecord.permanent_connection_checkout = :disallowed
    thread = Thread.new do
      result = yield
      expect(ActiveRecord::Base.connection_pool.active_connection?).to be_falsy
      result
    end
    thread.report_on_exception = false
    thread.value
  ensure
    ActiveRecord.permanent_connection_checkout = was
  end

  it "FullTextSearch releases the connection" do
    conn.create_fts(name, fulltext: [:body]) do |t|
      t.column :id, "TEXT PRIMARY KEY"
      t.text :body
    end
    conn.execute("INSERT INTO #{name} (id, body) VALUES ('p1', 'neural networks'), ('p2', 'gardening')")
    posts = model(NodeDB::FullTextSearch).tap { |m| m.fts_column :body }

    expect(without_lease { posts.fts_search("neural").map(&:id) }).to eq(["p1"])
  end

  it "Vector releases the connection" do
    conn.create_collection(name)
    conn.create_vector_index("idx_#{name}_emb", on: name, column: :embedding, metric: :cosine, dim: 3)
    conn.execute("INSERT INTO #{name} (id, embedding) VALUES ('a1', ARRAY[0.1, 0.2, 0.3])")
    articles = model(NodeDB::Vector)

    articles.vector_column :embedding, dim: 3
    expect(without_lease { articles.nearest_vector([0.1, 0.2, 0.3], limit: 1).map(&:id) }).to eq(["a1"])
    hits = without_lease { articles.search_vector(:embedding, [0.1, 0.2, 0.3], limit: 1) }
    expect(hits).to match([{"id" => "a1", "surrogate" => a_kind_of(Integer).or(be_nil), "distance" => be_within(0.01).of(0.0)}])
  end

  it "Graph releases the connection" do
    a, b = %w[a b].map { |p| "#{p}_#{SecureRandom.hex(4)}" }
    conn.create_collection(name)
    conn.execute("INSERT INTO #{name} (id, name) VALUES ('#{a}', 'A'), ('#{b}', 'B')")
    nodes = model(NodeDB::Graph)

    without_lease { nodes.graph_insert_edge(from: a, to: b, type: "knows") }
    expect(without_lease { nodes.graph_traverse(from: a) }).to eq([b])
    expect(without_lease { nodes.graph_algo(:pagerank) }).to be_a(ActiveRecord::Result).and(be_any)
    expect(without_lease { nodes.graph_stats }.first["edge_count"].to_i).to eq(1)
    without_lease { nodes.graph_delete_edge(from: a, to: b, type: "knows") }
    expect(without_lease { nodes.graph_traverse(from: a) }).to eq([])
  end

  it "Spatial releases the connection" do
    conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, geom GEOMETRY) WITH (engine='spatial')")
    conn.execute("INSERT INTO #{name} (id, geom) VALUES " \
      "('near', ST_MakePoint(101.0, 3.0)), ('far', ST_MakePoint(110.0, 3.0))")
    places = model(NodeDB::Spatial)

    near = without_lease { places.within_distance(lat: 3.0, lon: 101.0, meters: 1000) }
    ordered = without_lease { places.order_by_distance(lat: 3.0, lon: 101.0) }
    box = without_lease { places.within_bbox(min_lon: 100.0, min_lat: 2.0, max_lon: 102.0, max_lat: 4.0) }

    expect([near, ordered, box]).to all(be_a(ActiveRecord::Relation))
    expect(near.map(&:id)).to eq(["near"])
    expect(ordered.map(&:id)).to eq(%w[near far])
    expect(box.map(&:id)).to eq(["near"])
  end

  %w[pg native].each do |transport|
    context "over #{transport}" do
      before(:all) do
        next unless NODEDB_AVAILABLE

        uri = URI.parse(NodedbHelper::NODEDB_URL)
        ActiveRecord::Base.establish_connection(
          adapter: "nodedb", host: uri.host,
          port: (transport == "native") ? NodedbHelper::NATIVE_PORT : (uri.port || 6432),
          database: NodedbHelper::NODEDB_DATABASE, username: uri.user, password: uri.password, transport: transport
        )
      end

      after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

      # Needs a server newer than 0.7.2: ST_DWithin matches across the antimeridian.
      it "Spatial within_distance finds a point across the antimeridian", :needs_unreleased_server do
        conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, geom GEOMETRY) WITH (engine='spatial')")
        conn.execute("INSERT INTO #{name} (id, geom) VALUES " \
          "('across', ST_MakePoint(-179.0, 0.0)), ('same', ST_MakePoint(178.0, 0.0)), " \
          "('far', ST_MakePoint(0.0, 0.0))")
        places = model(NodeDB::Spatial)

        expect(places.within_distance(lat: 0.0, lon: 179.0, meters: 300_000).map(&:id).sort).to eq(%w[across same])
      end
    end
  end

  it "Bitemporal releases the connection" do
    conn.create_collection(name, engine: :document_strict, bitemporal: true, id: false) do |t|
      t.text :id, primary_key: true
      t.text :status
    end
    conn.execute("INSERT INTO #{name} (id, status) VALUES ('o1', 'placed')")
    orders = model(NodeDB::Bitemporal)

    expect(without_lease { orders.as_of(Time.now + 60).map(&:attributes) }).to match([a_hash_including("status" => "placed")])
    expect(without_lease { orders.versions }).to match([a_hash_including("status" => "placed")])
    expect(without_lease { orders.history("o1") }).to match([a_hash_including("status" => "placed")])
  end

  context "KV" do
    let(:entries) { model(NodeDB::KV, primary_key: "key") }

    before { conn.create_collection(name, engine: :kv) }

    it "releases the connection" do
      expect(without_lease { entries.kv_set("k1", "v1") }).to eq("v1")
      expect(without_lease { entries.kv_get("k1") }).to eq("v1")
      expect(without_lease { entries.kv_exists?("k1") }).to be(true)
      without_lease { entries.kv_delete("k1") }
      expect(without_lease { entries.kv_exists?("k1") }).to be(false)
    end

    it "uses the connection of the open transaction" do
      seen = nil
      without_lease do
        entries.transaction do
          entries.kv_set("k1", "v1")
          other_thread = Thread.new { entries.kv_get("k1") }.value
          seen = [entries.kv_get("k1"), other_thread]
          raise ActiveRecord::Rollback
        end
      end

      expect(seen).to eq(["v1", nil])
      expect(entries.kv_get("k1")).to be_nil
    end
  end
end
