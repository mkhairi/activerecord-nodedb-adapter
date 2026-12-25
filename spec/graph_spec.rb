require "spec_helper"

RSpec.describe NodeDB::Graph, :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:collection_name) { "test_social_#{SecureRandom.hex(4)}" }

  before(:each) do
    conn.create_collection(collection_name)

    tname = collection_name
    model_class = Class.new(ActiveRecord::Base) do
      self.table_name = tname
      include NodeDB::Graph
    end
    stub_const("TestSocial", model_class)

    conn.execute(
      "INSERT INTO #{collection_name} (id, name) VALUES ('alice', 'Alice'), ('bob', 'Bob'), ('carol', 'Carol')"
    )
    TestSocial.graph_insert_edge(from: "alice", to: "bob", type: "knows", properties: {since: 2020})
    TestSocial.graph_insert_edge(from: "bob", to: "carol", type: "knows", properties: {since: 2022})
  end

  after(:each) { conn.drop_collection(collection_name, if_exists: true) }

  it "traverses from a node at depth 1" do
    result = TestSocial.graph_traverse(from: "alice", depth: 1)
    expect(result).to include("bob")
  end

  it "traverses at depth 2" do
    result = TestSocial.graph_traverse(from: "alice", depth: 2)
    expect(result).to include("carol")
  end

  it "follows the edge direction" do
    # Unique ids, so edges left on a reused id cannot reach this example.
    a, b, c = %w[a b c].map { |p| "#{p}_#{SecureRandom.hex(4)}" }
    conn.execute("INSERT INTO #{collection_name} (id, name) VALUES ('#{a}', 'A'), ('#{b}', 'B'), ('#{c}', 'C')")
    TestSocial.graph_insert_edge(from: a, to: b, type: "knows")
    TestSocial.graph_insert_edge(from: b, to: c, type: "knows")

    expect(TestSocial.graph_traverse(from: b, direction: :outbound)).to contain_exactly(c)
    expect(TestSocial.graph_traverse(from: b, direction: :in)).to contain_exactly(a)
    expect(TestSocial.graph_traverse(from: b)).to contain_exactly(a, c)
  end

  it "rejects an unknown direction before querying" do
    expect { TestSocial.graph_traverse(from: "bob", direction: :sideways) }
      .to raise_error(ArgumentError, /direction/)
  end

  it "runs pagerank" do
    result = TestSocial.graph_algo(:pagerank, damping: 0.85, iterations: 10, tolerance: 1e-4)
    expect(result.length).to be > 0
  end

  # docs/graph.md lists these names.
  it "runs every documented algorithm" do
    %i[
      pagerank wcc label_propagation community lcc betweenness closeness
      harmonic degree louvain triangles diameter kcore
    ].each do |algo|
      expect(TestSocial.graph_algo(algo).to_a).not_to be_empty, "#{algo} returned no rows"
    end

    distances = TestSocial.graph_algo(:sssp, from: "alice").to_h { |r| [r["node_id"], r["distance"].to_i] }
    expect(distances).to eq("alice" => 0, "bob" => 1, "carol" => 2)
  end

  it "raises for an algorithm the server does not know" do
    expect { TestSocial.graph_algo(:bfs) }
      .to raise_error(ActiveRecord::StatementInvalid, /unknown graph algorithm/)
  end

  it "reports persistent edge-store counters via #graph_stats" do
    rows = TestSocial.graph_stats

    expect(rows.length).to eq(1)
    row = rows.first
    expect(row["edge_count"].to_i).to eq(2)
    expect(row["distinct_label_count"].to_i).to eq(1)
    expect(row["labels"].to_s).to include("knows")
  end

  it "deletes an edge (IN-clause form current upstream requires)" do
    # GRAPH TRAVERSE reads only the collection in its IN clause. The new
    # ids keep the two edges from the setup out of the traverse. Deletion
    # is asserted through the scoped stats counter plus the traverse.
    x = "x_#{SecureRandom.hex(4)}"
    y = "y_#{SecureRandom.hex(4)}"
    conn.execute("INSERT INTO #{collection_name} (id, name) VALUES ('#{x}', 'X'), ('#{y}', 'Y')")
    TestSocial.graph_insert_edge(from: x, to: y, type: "temp")
    expect(TestSocial.graph_traverse(from: x, depth: 1)).to include(y)

    TestSocial.graph_delete_edge(from: x, to: y, type: "temp")

    expect(TestSocial.graph_stats.first["edge_count"].to_i).to eq(2)
    expect(TestSocial.graph_traverse(from: x, depth: 1)).not_to include(y)
  end

  it "exposes the per-label breakdown via #graph_stats verbose form" do
    rows = TestSocial.graph_stats(verbose: true)

    knows = rows.find { |r| r["label"].to_s == "knows" }
    expect(knows).not_to be_nil
    expect(knows["edge_count"].to_i).to eq(2)
  end
end

RSpec.describe "NodeDB::Graph input checks", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_social_#{SecureRandom.hex(4)}" }
  let(:model) do
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      def self.name = "TestSocialInput"
      include NodeDB::Graph
    end
  end

  before { conn.create_collection(name) }
  after { conn.drop_collection(name, if_exists: true) }

  def path(from, to)
    sql = "GRAPH PATH IN #{name} FROM '#{from}' TO '#{to}' MAX_DEPTH 5"
    result = NodeDB::Graph.silence_libpq_noise { conn.select_all(sql) }
    JSON.parse(result.first.fetch("result"))
  end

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

      it "raises for a nil or blank node id or type" do
        [nil, "", "  ", :" "].each do |bad|
          %i[graph_insert_edge graph_delete_edge].each do |helper|
            %i[from to type].each do |argument|
              args = {from: "a", to: "b", type: "l"}.merge(argument => bad)
              expect { model.public_send(helper, **args) }.to raise_error(ArgumentError, /\A#{argument}:/)
            end
          end
          expect { model.graph_traverse(from: bad) }.to raise_error(ArgumentError, /\Afrom:/)
        end
        expect(model.graph_stats.sum { |row| row["edge_count"].to_i }).to eq(0)
      end

      def edges(*pairs, type: "knows")
        pairs.each { |from, to| model.graph_insert_edge(from: from, to: to, type: type) }
      end

      def edge_count
        model.graph_stats.sum { |row| row["edge_count"].to_i }
      end

      def diamond
        edges(%w[a b], %w[b d])
        edges(%w[a c], %w[c d], type: "likes")
        edges(%w[a x], type: "blocks")
      end

      it "filters graph_traverse by edge type" do
        diamond
        walk = ->(type) { model.graph_traverse(from: "a", depth: 2, direction: :out, type: type) }

        expect(walk.call(nil)).to contain_exactly("b", "c", "d", "x")
        expect(walk.call("knows")).to contain_exactly("b", "d")
        expect(walk.call(:likes)).to contain_exactly("c", "d")
        expect(walk.call(["knows", :likes])).to contain_exactly("b", "c", "d")
        expect(walk.call(Set["knows", "blocks"])).to contain_exactly("b", "d", "x")
      end

      it "quotes an edge type" do
        edges(%w[a b], type: "o'k")

        expect(model.graph_traverse(from: "a", type: "o'k")).to eq(["b"])
        expect(model.graph_path(from: "a", to: "b", type: ["o'k"])).to eq(%w[a b])
      end

      it "returns the path as node ids, or [] when no path fits" do
        diamond

        expect(model.graph_path(from: "a", to: "d", type: "knows")).to eq(%w[a b d])
        expect(model.graph_path(from: "a", to: "d", type: :likes)).to eq(%w[a c d])
        expect(model.graph_path(from: "a", to: "d", type: Set["knows", "likes"]).length).to eq(3)
        expect(model.graph_path(from: "a", to: "x")).to eq(%w[a x])
        expect(model.graph_path(from: "a", to: "x", type: "knows")).to eq([])
        expect(model.graph_path(from: "d", to: "a")).to eq([])
        expect(model.graph_path(from: "a", to: "d", max_depth: 1)).to eq([])
        expect(model.graph_path(from: "a", to: "d", max_depth: 0)).to eq([])
        expect(model.graph_path(from: "a", to: "a", max_depth: 0)).to eq(["a"])
      end

      it "returns [] for a path end with no edge in the collection" do
        edges(%w[a b])
        lone = "lone_#{SecureRandom.hex(4)}"

        expect(model.graph_path(from: lone, to: "b")).to eq([])
        expect(model.graph_path(from: "a", to: lone)).to eq([])
      end

      it "raises for a nil or blank node id of graph_path" do
        [nil, "", " "].each do |bad|
          expect { model.graph_path(from: bad, to: "b") }.to raise_error(ArgumentError, /\Afrom:/)
          expect { model.graph_path(from: "a", to: bad) }.to raise_error(ArgumentError, /\Ato:/)
        end
      end

      it "raises for a max_depth that is not a non-negative Integer" do
        [nil, "5", 1.5, -1].each do |bad|
          expect { model.graph_path(from: "a", to: "b", max_depth: bad) }.to raise_error(ArgumentError, /\Amax_depth:/)
        end
      end

      it "raises for a type: that names no edge type" do
        [[], Set[], [nil], ["knows", ""], "", :" ", 1, false, {knows: 1}, ["knows", ["likes"]]].each do |bad|
          expect { model.graph_traverse(from: "a", type: bad) }.to raise_error(ArgumentError, /\Atype:/)
          expect { model.graph_path(from: "a", to: "b", type: bad) }.to raise_error(ArgumentError, /\Atype:/)
        end
      end

      it "takes records as node ids" do
        a, b = %w[a b].map { |id| model.new(id: id) }

        model.graph_insert_edge(from: a, to: b, type: "knows")
        expect(model.graph_traverse(from: a)).to eq(["b"])
        expect(model.graph_path(from: a, to: b)).to eq(%w[a b])

        model.graph_delete_edge(from: a, to: b, type: "knows")
        expect(model.graph_traverse(from: a)).to eq([])
      end

      it "takes records of a subclass and of the parent" do
        sub = Class.new(model) { def self.name = "TestSocialSub" }

        model.graph_insert_edge(from: sub.new(id: "a"), to: model.new(id: "b"), type: "knows")

        expect(sub.graph_path(from: model.new(id: "a"), to: sub.new(id: "b"))).to eq(%w[a b])
      end

      it "raises for a record that cannot name a node of this collection" do
        tname = name
        composite = Class.new(ActiveRecord::Base) do
          self.table_name = tname
          self.primary_key = ["id", "name"]
          def self.name = "TestSocialComposite"
          attribute :name, :string
        end
        foreign = Class.new(ActiveRecord::Base) do
          self.table_name = "#{tname}_other"
          self.primary_key = "id"
          def self.name = "TestSocialForeign"
        end
        conn.create_collection(foreign.table_name)
        bad = {
          /a record of "test_social_\h+", got a record of "\S+_other"/ => foreign.new(id: "a"),
          /composite primary key/ => composite.new(id: ["a", "n"]),
          /nil or blank/ => model.new
        }

        bad.each do |message, record|
          {from: {from: record, to: "b"}, to: {from: "a", to: record}}.each do |argument, ids|
            match = /\A#{argument}:.*(?:#{message.source})/
            expect { model.graph_insert_edge(**ids, type: "l") }.to raise_error(ArgumentError, match)
            expect { model.graph_delete_edge(**ids, type: "l") }.to raise_error(ArgumentError, match)
            expect { model.graph_path(**ids) }.to raise_error(ArgumentError, match)
          end
          expect { model.graph_traverse(from: record) }.to raise_error(ArgumentError, /\Afrom:.*(?:#{message.source})/)
        end
        expect(edge_count).to eq(0)
      ensure
        conn.drop_collection("#{name}_other", if_exists: true)
      end

      it "takes Integer node ids" do
        model.graph_insert_edge(from: 1, to: 2, type: "l")

        expect(model.graph_traverse(from: 1)).to eq(["2"])
        expect(model.graph_path(from: 1, to: 2)).to eq(%w[1 2])

        model.graph_delete_edge(from: 1, to: 2, type: "l")
        expect(model.graph_traverse(from: 1)).to eq([])
      end

      it "raises for a depth that is not a non-negative Integer" do
        [nil, "abc", "2", 1.5, -1].each do |depth|
          expect { model.graph_traverse(from: "a", depth: depth) }.to raise_error(ArgumentError, /depth:/)
        end
        expect(model.graph_traverse(from: "a", depth: 0)).to eq([])
      end

      # NodeDB reads a text weight as 1.0. The direct edge costs 1.5 and the
      # two hops cost 1.2, so one misread weight gives the direct path.
      {"BigDecimal" => ->(text) { BigDecimal(text) }, "Rational" => ->(text) { Rational(text) }}.each do |label, number|
        it "sends a #{label} weight as a number for a String key and a Symbol key" do
          direct = {"weight" => number.call("1.5")}
          hop = {weight: number.call("0.6")}
          model.graph_insert_edge(from: "a", to: "c", type: "l", properties: direct)
          model.graph_insert_edge(from: "a", to: "b", type: "l", properties: hop)
          model.graph_insert_edge(from: "b", to: "c", type: :l, properties: hop)

          expect(path("a", "c")).to eq(%w[a b c])
          expect([direct, hop]).to eq([{"weight" => number.call("1.5")}, {weight: number.call("0.6")}])
        end
      end

      it "raises for a weight that is not a finite Float" do
        [BigDecimal("NaN"), BigDecimal("Infinity"), BigDecimal("-Infinity"), BigDecimal("1e400"), Rational(10**400)]
          .each do |weight|
            expect { model.graph_insert_edge(from: "a", to: "b", type: "l", properties: {weight: weight}) }
              .to raise_error(ArgumentError, /\Aweight must be finite, got /)
          end
        expect(model.graph_stats.sum { |row| row["edge_count"].to_i }).to eq(0)
      end

      it "raises for an edge type that is not a String or a Symbol" do
        [1, 1.5, true, ["l"], :"", :" "].each do |type|
          %i[graph_insert_edge graph_delete_edge].each do |helper|
            expect { model.public_send(helper, from: "a", to: "b", type: type) }
              .to raise_error(ArgumentError, /\Atype:/)
          end
        end
        expect(model.graph_stats.sum { |row| row["edge_count"].to_i }).to eq(0)
      end

      it "leaves a BigDecimal property other than weight as it is" do
        model.graph_insert_edge(from: "a", to: "b", type: "l", properties: {cost: BigDecimal("2.5")})
        sql = "GRAPH TRAVERSE IN #{name} FROM 'a' DEPTH 1 DIRECTION out"
        payload = NodeDB::Graph.silence_libpq_noise { conn.select_all(sql) }.first.fetch("result")
        payload = JSON.parse(payload) if payload.is_a?(String)

        expect(payload["edges"].first["properties"]).to eq("cost" => "2.5")
      end
    end
  end
end

RSpec.describe "NodeDB::Graph results without a payload" do
  let(:model) do
    Class.new(ActiveRecord::Base) do
      self.table_name = "social"
      include NodeDB::Graph
    end
  end

  it "returns [] for no row and for a NULL cell" do
    [[], [{"result" => nil}]].each do |rows|
      connection = double(select_all: rows, quote: "'a'")
      allow(model).to receive(:with_connection).and_yield(connection)

      expect(model.graph_path(from: "a", to: "b")).to eq([])
      expect(model.graph_traverse(from: "a")).to eq([])
    end
  end
end
