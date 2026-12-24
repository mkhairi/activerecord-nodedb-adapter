require "spec_helper"

RSpec.describe NodeDB::FullTextSearch, :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:collection_name) { "test_posts_#{SecureRandom.hex(4)}" }

  before(:each) do
    conn.create_fts(collection_name, fulltext: [:body]) do |t|
      t.column :id, "TEXT PRIMARY KEY"
      t.text :title
      t.text :body
    end

    tname = collection_name
    model_class = Class.new(ActiveRecord::Base) do
      self.table_name = tname
      self.primary_key = "id"
      include NodeDB::FullTextSearch

      fts_column :body
    end
    stub_const("TestPost", model_class)

    conn.execute(
      "INSERT INTO #{collection_name} (id, title, body) VALUES " \
      "('p1', 'A', 'neural networks and deep learning'), " \
      "('p2', 'B', 'totally unrelated gardening content')"
    )
  end

  after(:each) { conn.drop_collection(collection_name, if_exists: true) }

  it "creates the collection and fulltext index" do
    expect(conn.collections).to include(collection_name)
  end

  it "fuzzy search finds a misspelled term" do
    hits = TestPost.fts_search("nural networks", limit: 10, fuzzy: true)
    expect(hits.map { |h| h["id"] }).to eq(["p1"])
  end

  it "text_match filters server-side — only the matching row comes back" do
    hits = TestPost.fts_search("neural networks", limit: 10)
    expect(hits.map { |h| h["id"] }).to eq(["p1"])
  end

  it "returns an empty array when nothing matches" do
    expect(TestPost.fts_search("nonexistent zzzzz", limit: 10)).to eq([])
  end

  it "keeps the columns of sibling classes apart" do
    other = "#{collection_name}_s"
    conn.create_fts(other, fulltext: [:title, :body]) do |t|
      t.column :id, "TEXT PRIMARY KEY"
      t.text :title
      t.text :body
    end
    conn.execute("INSERT INTO #{other} (id, title, body) VALUES ('p1', 'neural', 'gardening')")
    parent = Class.new(ActiveRecord::Base) do
      self.abstract_class = true
      include NodeDB::FullTextSearch
    end
    by_title, by_body = [:title, :body].map do |column|
      Class.new(parent) do
        self.table_name = other
        fts_column column
      end
    end

    expect([by_title, by_body].map { |m| m.fts_search("neural") }).to eq([[{"id" => "p1"}], []])
    expect([by_title, by_body].map { |m| m.fts_search("gardening") }).to eq([[], [{"id" => "p1"}]])
    expect(parent._fts_columns).to eq({})
  ensure
    conn.drop_collection(other, if_exists: true)
  end

  it "adds a column to the columns its parent declares" do
    parent = Class.new(ActiveRecord::Base) do
      self.abstract_class = true
      include NodeDB::FullTextSearch

      fts_column :title
    end
    child = Class.new(parent) { fts_column :body }

    expect(child._fts_columns.keys).to eq([:title, :body])
    expect(parent._fts_columns.keys).to eq([:title])
  end

  it "drop_fulltext_index is a no-op when the index is gone" do
    expect { conn.drop_fulltext_index("#{collection_name}_body_ft") }
      .not_to raise_error
    expect { conn.drop_fulltext_index("never_existed_#{SecureRandom.hex(2)}") }
      .not_to raise_error
  end

  it "drop_fulltext_index of a missing index leaves a transaction usable" do
    conn.transaction do
      conn.drop_fulltext_index("never_existed_#{SecureRandom.hex(2)}")
      conn.execute("INSERT INTO #{collection_name} (id, title, body) VALUES ('p3', 'C', 'after the drop')")
    end

    expect(conn.select_values("SELECT id FROM #{collection_name} WHERE id = 'p3'")).to eq(["p3"])
  end

  it "drop_fulltext_index removes the index" do
    index = "#{collection_name}_body_ft"
    names = -> { conn.show_indexes(collection_name).map { |r| r["index_name"] } }
    expect(names.call).to include(index)

    conn.drop_fulltext_index(index)

    expect(names.call).not_to include(index)
  end

  it "rejects engine: :fts, which NodeDB does not have" do
    other = "#{collection_name}_x"
    expect { conn.create_collection(other, engine: :fts) { |t| t.text :body } }
      .to raise_error(ActiveRecord::StatementInvalid, /unknown engine 'fts'/)
  ensure
    conn.drop_collection(other, if_exists: true)
  end
end
