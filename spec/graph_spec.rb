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
