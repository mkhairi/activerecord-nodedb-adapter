# The rules that nearest_sparse and hybrid_search share. The including group
# defines:
#
#   search(scope, limit: 10)  the helper under test
#   raw_score                 the SQL expression it ranks by
RSpec.shared_context "ranked collection" do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_articles_#{SecureRandom.hex(4)}" }
  let(:doc) do
    tname = name
    stub_const("RankedDoc", Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = "id"
      include NodeDB::Vector
      include NodeDB::FullTextSearch
      include NodeDB::SparseVector
      include NodeDB::HybridSearch

      vector_column :embedding, dim: 3
      fts_column :body
      sparse_vector_column :terms
    end)
  end

  before do
    conn.create_fts(name, fulltext: [:body]) do |t|
      t.text :id, primary_key: true
      t.text :tenant
      t.text :body
      t.timestamp :seen_at
      t.vector :embedding, dim: 3
      t.sparse_vector :terms
    end
    # "z" shares no dimension with a query on 1 and 2.
    [
      ["a", "t1", "solar power", [1.0, 0.0, 0.0], {1 => 3.0, 2 => 0.5}],
      ["b", "t2", "solar panel", [0.9, 0.1, 0.0], {1 => 1.0}],
      ["c", "t2", "solar wind", [0.0, 1.0, 0.0], {2 => 1.0}],
      ["d", "t2", "it's gardening", [0.1, 0.1, 0.9], {1 => 0.1}],
      ["z", "t1", "it's wind", [0.0, 0.0, 1.0], {9 => 1.0}]
    ].each { |id, tenant, body, embedding, terms| doc.create!(id:, tenant:, body:, embedding:, terms:) }
  end

  after { conn.drop_collection(name, if_exists: true) }

  def raw(where = nil, limit: 10)
    sql = "SELECT id, #{raw_score} AS s FROM #{name} #{"WHERE #{where}" if where} ORDER BY #{raw_score} DESC LIMIT #{limit}"
    conn.select_all(sql).map { |row| [row["id"], row["s"].to_f] }
  end

  def hits(relation) = relation.map { |record| [record.id, record.search_score] }

  # `column = value OR column = value` in three forms. Rails puts parentheses
  # around the first one only.
  def or_conditions(*ids)
    node = Arel::Nodes::Or.new(ids.map { |id| doc.arel_table[:id].eq(id) })
    [["id = ? OR id = ?", *ids], [Arel.sql("id = ? OR id = ?", *ids)], [node]]
  end
end

RSpec.shared_examples "a ranked search" do
  it "returns the rows and scores of the raw SQL, best first, for each scope and limit" do
    or_node = doc.where(Arel.sql("tenant = ? OR id = ?", "t2", "a"))
    {
      nil => doc.all,
      "tenant = 't2'" => doc.where(tenant: "t2"),
      "id IN ('b', 'd')" => doc.where(id: %w[b d]),
      "id != 'a'" => doc.where.not(id: "a"),
      "tenant = 't1' OR id = 'c'" => doc.where(tenant: "t1").or(doc.where(id: "c")),
      "id >= 'b' AND id <= 'd'" => doc.where(id: "b".."d"),
      "body LIKE 'solar%'" => doc.where("body LIKE ?", "solar%"),
      "(tenant = 't2' OR id = 'a') AND id IN ('a', 'b', 'z')" => or_node.where(id: %w[a b z]),
      "tenant IS NULL" => doc.where(tenant: nil)
    }.each do |where, scope|
      [1, 2, 10].each do |limit|
        expected = raw(where, limit: limit)
        expect(hits(search(scope, limit: limit))).to eq(expected), "#{where.inspect} limit #{limit}"
        expect(conn.unprepared_statement { hits(search(scope, limit: limit)) }).to eq(expected)
        expect(search(scope, limit: limit).pluck(:id)).to eq(expected.map(&:first))
      end
    end
    expect(raw.size).to be > 2
  end

  it "applies a default_scope and none, and unscoped removes the scope" do
    scoped = Class.new(doc) do
      self.inheritance_column = nil
      default_scope { where(tenant: "t2") }
    end
    scoped.table_name = name

    expect(hits(search(scoped))).to eq(raw("tenant = 't2'"))
    expect(hits(scoped.unscoped { search(scoped) })).to eq(raw)
    expect(search(doc.none).to_a).to eq([])
    expect(search(doc.none).count).to eq(0)
    expect(search(doc.none)).not_to exist
  end

  it "a condition added later stays inside the scope, in each form of OR" do
    or_conditions("a", "b").each do |condition|
      relation = search(doc.where(tenant: "t2"))
      expect(relation.where(*condition).map(&:id)).to eq(["b"])
      expect(relation.merge(doc.where(*condition)).map(&:id)).to eq(["b"])
      expect(relation.where(*condition).pluck(:id)).to eq(["b"])
      expect(relation.where(*condition).count(:all)).to eq(1)
      expect(relation.exists?(["id = ? OR id = ?", "a", "z"])).to be(false)
      # The condition of the scope itself.
      expect(search(doc.where(*condition)).where(tenant: "t2").map(&:id)).to eq(["b"])
    end
  end

  it "a later where filters before the ranking" do
    expect(hits(search(doc.all, limit: 1).where(tenant: "t2"))).to eq(raw("tenant = 't2'", limit: 1))
  end

  it "first, second, take, ids, count and exists? agree with the records" do
    relation = -> { search(doc.where(id: %w[a b d z]), limit: 3) }
    ids = relation.call.map(&:id)

    expect(relation.call.first.id).to eq(ids[0])
    expect(relation.call.second&.id).to eq(ids[1])
    expect(relation.call.first(2).map(&:id)).to eq(ids.first(2))
    expect(relation.call.take.id).to eq(ids[0])
    expect(relation.call.last.id).to eq(ids.last)
    expect(relation.call.pick(:id)).to eq(ids[0])
    expect(relation.call.ids).to eq(ids)
    expect([relation.call.count, relation.call.count(:all), relation.call.size]).to all(eq(ids.size))
    expect(relation.call.exists?("b")).to be(true)
    expect(relation.call.exists?("c")).to be(false)
    expect(relation.call.exists?(tenant: "t1")).to be(true)
    expect(relation.call.exists?(false)).to be(false)
  end

  it "reads a row written in the same transaction, and not after a rollback" do
    doc.transaction do
      doc.create!(id: "n", tenant: "t3", body: "solar power", embedding: [1.0, 0.0, 0.0], terms: {1 => 9.0})
      expect(search(doc.where(tenant: "t3")).map(&:id)).to eq(["n"])
      raise ActiveRecord::Rollback
    end
    expect(search(doc.where(tenant: "t3")).map(&:id)).to eq([])
  end

  it "keeps the select of the scope and adds the score" do
    record = search(doc.select(:id)).first

    expect(record.attributes.keys).to eq(%w[id nodedb_search_score])
    expect(record.search_score).to be_a(Float)
  end

  it "loads after a later select(:id), which repeats the id column" do
    expect(search(doc.all).select(:id).map(&:id)).to eq(search(doc.all).map(&:id))
  end

  it "returns records with all columns, which can be saved" do
    record = search(doc.where(id: "b")).first
    expect(record.attributes.keys).to include(*doc.column_names)
    record.update!(body: "changed")
    expect(doc.find("b").body).to eq("changed")
  end

  it "deletes and updates only the records it returns" do
    best = search(doc.where(tenant: "t2"), limit: 1).ids
    expect(search(doc.where(tenant: "t2"), limit: 1).update_all(body: "changed")).to eq(1)
    expect(doc.where(body: "changed").ids).to eq(best)
    best = search(doc.where(tenant: "t2"), limit: 1).ids
    expect(search(doc.where(tenant: "t2"), limit: 1).delete_all).to eq(1)
    expect(doc.ids).to match_array(%w[a b c d z] - best)
  end

  it "gives exactly its rows as a subquery, to delete_all too" do
    relation = -> { search(doc.where(tenant: "t2"), limit: 2) }
    ids = relation.call.ids

    expect { doc.where(id: relation.call).to_a }.to raise_error(ActiveRecord::StatementInvalid, /1 column/)
    expect(doc.where(id: relation.call.reselect(:id)).ids).to match_array(ids)
    expect(doc.where(id: relation.call.reselect(:id)).delete_all).to eq(2)
    expect(doc.ids).to match_array(%w[a b c d z] - ids)
  end

  it "search_score raises on a record that no search returned" do
    expect { doc.find("a").search_score }.to raise_error(ActiveModel::MissingAttributeError, /no search score/)
    expect { doc.new.search_score }.to raise_error(ActiveModel::MissingAttributeError)
  end

  it "leaves a search_score column of the model alone" do
    conn.execute("ALTER TABLE #{name} ADD COLUMN search_score TEXT")
    doc.reset_column_information
    doc.find("a").update!(search_score: "mine")

    expect(doc.find("a").search_score).to eq("mine")
    hit = search(doc.where(id: "a")).first
    expect(hit.search_score).to eq("mine")
    expect(hit[:nodedb_search_score].to_f).to eq(raw("id = 'a'").dig(0, 1))
    expect { doc.select(:id).first.search_score }.to raise_error(ActiveModel::MissingAttributeError, /search_score/)
  end

  it "raises for a scope it cannot apply, an order included" do
    {
      "limit" => doc.limit(1), "offset" => doc.offset(1), "order" => doc.order(:id), "group" => doc.group(:id),
      "distinct" => doc.distinct, "join" => doc.joins("CROSS JOIN other"), "custom from" => doc.from("other"), "lock" => doc.lock
    }.each do |clause, scope|
      expect { search(scope) }.to raise_error(ArgumentError, /cannot apply the #{clause} of the scope/), clause
    end
  end

  it "raises for an aggregate, a group, unscope(:order) and a distinct pluck" do
    relation = search(doc.all, limit: 2)

    expect { relation.maximum(:id) }.to raise_error(ArgumentError, /compute maximum/)
    expect { relation.sum(:tenant) }.to raise_error(ArgumentError, /compute sum/)
    expect { relation.group(:tenant) }.to raise_error(ArgumentError, /cannot group/)
    expect { relation.unscope(:order).to_a }.to raise_error(ArgumentError, /order/)
    expect { relation.except(:order).update_all(body: "x") }.to raise_error(ArgumentError, /order/)
    expect { relation.distinct.pluck(:tenant) }.to raise_error(ActiveRecord::StatementInvalid, /wrap the search in a subquery/)
    expect { relation.distinct.pick(:tenant) }.to raise_error(ActiveRecord::StatementInvalid, /wrap the search in a subquery/)
    expect { relation.distinct.count(:tenant) }.to raise_error(ActiveRecord::StatementInvalid, /wrap the search in a subquery/)
    expect(relation.count(:body)).to eq(2)
  end

  it "raises for a later offset, a new order and batches" do
    expect { search(doc.all).offset(1) }.to raise_error(ArgumentError, /offset/)
    expect { search(doc.all).reorder(:id) }.to raise_error(ArgumentError, /order/)
    expect { search(doc.all).find_each { nil } }.to raise_error(ArgumentError, /batches/)
  end

  # Rails before 8.1.4 raises on loaded records when only some have a timestamp.
  it "cache_version and cache_key give the size and the newest timestamp of its rows" do
    doc.collection_cache_versioning = true
    versions = lambda do |scope|
      [search(scope, limit: 3).cache_version(:seen_at), search(scope, limit: 3).cache_version("seen_at"),
        search(scope, limit: 3).load.cache_version(:seen_at)].uniq
    end
    # The records of the second scope have no timestamp attribute.
    scopes = [doc.all, doc.select(:id)]
    ids = search(doc.all, limit: 3).ids

    expect(scopes.map(&versions)).to all(eq(["3"]))
    conn.execute("UPDATE #{name} SET seen_at = '2025-01-02 03:04:05' WHERE id = '#{ids[0]}'")
    conn.execute("UPDATE #{name} SET seen_at = '2026-01-02 03:04:05.123456' WHERE id = '#{ids[1]}'")
    # Newer, and outside the limit.
    others = (%w[a b c d z] - ids).map { |id| "'#{id}'" }.join(", ")
    conn.execute("UPDATE #{name} SET seen_at = '2027-01-02 03:04:05' WHERE id IN (#{others})")
    expect(scopes.map(&versions)).to all(eq(["3-20260102030405123456"]))
    expect(versions.call(doc.where(id: "nothing"))).to eq(["0"])
    expect(versions.call(doc.none)).to eq(["0"])

    doc.collection_cache_versioning = false
    expect(search(doc.all, limit: 3).cache_key(:seen_at)).to match(%r{\Aranked_docs/query-\h+-3-20260102030405123456\z})
  end

  # Rails calls except(:order) on the scope of an association.
  it "is the scope of a has_many, which preload reads too" do
    find = method(:search)
    doc.has_many :peers, -> { find.call(self) }, class_name: "RankedDoc", primary_key: :tenant, foreign_key: :tenant
    expected = {"a" => search(doc.where(tenant: "t1")).ids, "b" => search(doc.where(tenant: "t2")).ids}

    expect(expected.values).to all(be_any)
    expected.each do |id, ids|
      expect(doc.find(id).peers.map(&:id)).to eq(ids)
      expect(doc.find(id).peers.count).to eq(ids.size)
    end
    # RefuseRankedPreload patches a private Rails class. This fails if Rails
    # renames the method.
    [:preload, :includes].each do |loader|
      expect { doc.where(id: %w[a b]).public_send(loader, :peers).to_a }.to raise_error(ArgumentError, /cannot preload 2 keys/)
      expected.each do |id, ids|
        expect(doc.where(id: id).public_send(loader, :peers).first.peers.map(&:id)).to eq(ids)
      end
    end
  end

  # The owner has its own table. NodeDB gets an eager_load of a table with
  # itself wrong.
  it "returns every row of the owner to eager_load and joins, as docs/sparse_vector.md says" do
    owners = "#{name}_o"
    conn.create_collection(owners, engine: :document_strict, id: false) { |t| t.text :id, primary_key: true }
    conn.execute("INSERT INTO #{owners} (id) VALUES ('t2')")
    table = owners
    owner = stub_const("RankedOwner", Class.new(ActiveRecord::Base) do
      self.table_name = table
      self.primary_key = "id"
    end)
    doc
    find = method(:search)
    owner.has_many :docs, -> { find.call(self, limit: 1) }, class_name: "RankedDoc", foreign_key: "tenant"

    expect(owner.find("t2").docs.to_a.size).to eq(1)
    expect(owner.eager_load(:docs).to_a.first.docs.map(&:id)).to match_array(%w[b c d])
    expect(owner.joins(:docs).to_a.size).to eq(3)
  ensure
    conn.drop_collection(owners, if_exists: true)
  end

  it "raises for a write without the order, with or without a limit, and writes nothing" do
    relation = -> { search(doc.all, limit: 2) }

    expect { relation.call.unscope(:order, :limit).update_all(body: "x") }.to raise_error(ArgumentError, /change its order/)
    expect { relation.call.only(:where).delete_all }.to raise_error(ArgumentError, /change its order/)
    expect(doc.where(body: "x").count).to eq(0)
    expect(doc.count).to eq(5)
  end

  it "keeps its checks on a dup" do
    relation = search(doc.all, limit: 2)

    expect { relation.dup.only(:where, :limit).update_all(body: "x") }.to raise_error(ArgumentError, /change its order/)
    expect { relation.dup.maximum(:id) }.to raise_error(ArgumentError, /compute maximum/)
    expect(doc.where(body: "x").count).to eq(0)
  end

  it "raises for only(:where, :limit) and a merge into an ordered or offset relation, and writes nothing" do
    relation = -> { search(doc.all, limit: 2) }

    {
      relation.call.only(:where, :limit) => /change its order/,
      doc.order(:id).merge(relation.call) => /change its order/,
      doc.offset(1).merge(relation.call) => /apply an offset/
    }.each do |other, message|
      expect { other.to_a }.to raise_error(ArgumentError, message)
      expect { other.update_all(body: "x") }.to raise_error(ArgumentError, message)
    end
    expect(doc.where(body: "x").count).to eq(0)
  end

  it "raises for a limit that is not a positive Integer" do
    [0, -1, nil, "3", 1.5].each { |limit| expect { search(doc.all, limit: limit) }.to raise_error(ArgumentError, /limit:/) }
  end
end

# Connects the group over the native transport.
RSpec.shared_context "native transport" do
  before(:all) do
    next unless NODEDB_AVAILABLE

    NodedbHelper.connect!
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    ActiveRecord::Base.establish_connection(config.merge(transport: "native", port: NodedbHelper::NATIVE_PORT))
  end

  after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }
end
