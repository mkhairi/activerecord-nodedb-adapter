require "spec_helper"
require "securerandom"

# NodeDB folds an unquoted name to lower case, and ActiveRecord quotes the
# name in its own queries. The concerns must find the same collection.
RSpec.describe "concerns on a collection with upper-case letters in its name", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "TestMixed#{SecureRandom.hex(4)}" }
  let(:quoted) { conn.quote_table_name(name) }

  after { conn.execute("DROP COLLECTION IF EXISTS #{quoted} PURGE") }

  def model(concern)
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = "id"
      include concern
    end
  end

  it "search_vector and nearest_vector find it" do
    conn.execute("CREATE COLLECTION #{quoted}")
    conn.execute("INSERT INTO #{quoted} (id, embedding) VALUES ('a', ARRAY[1.0, 0.0]), ('b', ARRAY[0.0, 1.0])")
    conn.execute("CREATE VECTOR INDEX idx_#{name.downcase} ON #{quoted} (embedding) METRIC l2 DIM 2")
    articles = model(NodeDB::Vector)

    articles.vector_column :embedding, dim: 2
    expect(articles.nearest_vector([1.0, 0.0], limit: 2).map(&:id)).to eq(%w[a b])
    expect(articles.search_vector(:embedding, [1.0, 0.0], limit: 2).map { |r| r["id"] }).to eq(%w[a b])
    expect(articles.search_vector(:embedding, [1.0, 0.0], limit: 2, filter: "id <> 'a'").map { |r| r["id"] }).to eq(%w[b])
  end

  it "fts_search finds it" do
    conn.execute("CREATE COLLECTION #{quoted} (id TEXT PRIMARY KEY, body TEXT) WITH (engine='document_strict')")
    conn.execute("CREATE FULLTEXT INDEX idx_#{name.downcase} ON #{quoted} (body)")
    conn.execute("INSERT INTO #{quoted} (id, body) VALUES ('a', 'machine learning'), ('b', 'gardening')")

    posts = model(NodeDB::FullTextSearch).tap { |m| m.fts_column :body }
    expect(posts.fts_search("machine").map(&:id)).to eq(["a"])
  end

  it "the kv helpers find it" do
    conn.execute("CREATE COLLECTION #{quoted} (key TEXT PRIMARY KEY, value TEXT) WITH (engine='kv')")
    sessions = model(NodeDB::KV)

    sessions.kv_set("k", "v")
    expect([sessions.kv_get("k"), sessions.kv_exists?("k")]).to eq(["v", true])
    sessions.kv_delete("k")
    expect(sessions.kv_exists?("k")).to be(false)
  end

  it "as_of, versions and history find it" do
    conn.execute("CREATE COLLECTION #{quoted} (id TEXT PRIMARY KEY, n INT) WITH (engine='document_strict', bitemporal=true)")
    conn.execute("INSERT INTO #{quoted} (id, n) VALUES ('a', 1)")
    orders = model(NodeDB::Bitemporal)

    expect(orders.as_of(Time.now + 5).map(&:id)).to eq(%w[a])
    expect([orders.versions, orders.history("a")].map { |rows| rows.map { |r| r["id"] } }).to eq([%w[a], %w[a]])
  end
end
