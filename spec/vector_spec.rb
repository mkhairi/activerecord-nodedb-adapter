require "spec_helper"

RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::Type::Vector do
  it "casts all three text renderings NodeDB returns" do
    type = described_class.new

    ["[0.5,1.5]", '["0.5","1.5"]', "{0.5,1.5}"].each do |text|
      expect(type.cast(text)).to eq([0.5, 1.5])
    end
  end
end

RSpec.describe NodeDB::Vector, :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:collection_name) { "test_articles_#{SecureRandom.hex(4)}" }

  before(:each) do
    conn.create_collection(collection_name)
    conn.create_vector_index(
      "idx_#{collection_name}_emb",
      on: collection_name,
      column: :embedding,
      metric: :cosine,
      dim: 3
    )

    tname = collection_name
    model_class = Class.new(ActiveRecord::Base) do
      self.table_name = tname
      include NodeDB::Vector

      vector_column :embedding, dim: 3
    end
    stub_const("TestArticle", model_class)

    conn.execute(
      "INSERT INTO #{collection_name} (id, title, embedding) VALUES " \
      "('a1', 'Intro to AI', ARRAY[0.1, 0.2, 0.3]), " \
      "('a2', 'Deep Learning', ARRAY[0.4, 0.5, 0.6])"
    )
  end

  after(:each) { conn.drop_collection(collection_name, if_exists: true) }

  it "finds nearest neighbours" do
    results = TestArticle.search_vector(:embedding, [0.1, 0.2, 0.3], limit: 1)
    expect(results.length).to eq(1)
    expect(results.first).to include("id", "surrogate", "distance")
    expect(results.first["distance"]).to be_within(0.01).of(0.0)
  end

  it "respects the limit" do
    results = TestArticle.search_vector(:embedding, [0.1, 0.2, 0.3], limit: 2)
    expect(results.length).to eq(2)
    distances = results.map { |r| r["distance"] }
    expect(distances).to eq(distances.sort)
  end

  it "returns only rows that match the filter" do
    results = TestArticle.search_vector(:embedding, [0.1, 0.2, 0.3], limit: 1,
      filter: "title = 'Deep Learning'")
    expect(results.map { |r| r["id"] }).to eq(["a2"])
    expect(results.first).to include("surrogate" => a_kind_of(Integer), "distance" => a_kind_of(Float))
  end

  it "binds the index to the named column, not a default field" do
    other = "test_articles_#{SecureRandom.hex(4)}"
    conn.create_collection(other)
    conn.create_vector_index(
      "idx_#{other}_myvec",
      on: other,
      column: :myvec,
      metric: :cosine,
      dim: 3
    )
    conn.execute(
      "INSERT INTO #{other} (id, myvec) VALUES ('m1', ARRAY[0.1, 0.2, 0.3])"
    )

    tname = other
    model_class = Class.new(ActiveRecord::Base) do
      self.table_name = tname
      include NodeDB::Vector

      vector_column :myvec, dim: 3
    end
    stub_const("TestNote", model_class)

    results = TestNote.search_vector(:myvec, [0.1, 0.2, 0.3], limit: 1)
    expect(results.length).to eq(1)
    expect(results.first["distance"]).to be_within(0.01).of(0.0)
  ensure
    conn.drop_collection(other, if_exists: true)
  end
end
