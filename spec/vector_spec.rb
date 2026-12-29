require "spec_helper"

RSpec.describe ActiveRecord::ConnectionAdapters::Nodedb::Type::Vector do
  it "casts both text renderings NodeDB returns" do
    type = described_class.new

    ["[0.5,1.5]", "{0.5,1.5}"].each do |text|
      expect(type.cast(text)).to eq([0.5, 1.5])
    end
  end

  {
    [1.0, nil] => /element nil/,
    [1.0, "x"] => /element "x"/,
    [1.0, Float::NAN] => /element NaN/,
    [1.0, Float::INFINITY] => /element Infinity/,
    "garbage" => /"garbage" is not a vector/,
    "5" => /"5" is not a vector/,
    5 => /cannot cast Integer/
  }.each do |input, message|
    it "rejects #{input.inspect} from the caller" do
      type = described_class.new

      expect { type.assert_valid_value(input) }.to raise_error(ArgumentError, message)
      expect { type.serialize(input) }.to raise_error(ArgumentError, message)
    end
  end

  it "casts numeric strings and treats blank text as nil" do
    type = described_class.new

    expect(type.cast(["0.5", 1])).to eq([0.5, 1.0])
    expect([type.cast(""), type.cast(" "), type.cast(nil)]).to eq([nil, nil, nil])
  end

  {
    "badly encoded text" => "[1,\xff]",
    "UTF-16 text" => "[1,2]".encode("UTF-16LE"),
    "long UTF-16 text" => "[#{"1," * 60}1]".encode("UTF-16LE"),
    "JSON null" => "null",
    "a null element in text" => "[1,null]"
  }.each do |label, input|
    it "rejects #{label} from the caller" do
      type = described_class.new

      expect { type.assert_valid_value(input) }.to raise_error(ArgumentError)
      expect { type.serialize(input) }.to raise_error(ArgumentError)
    end
  end

  it "reads a stored value that is not a vector as nil" do
    type = described_class.new

    ["garbage", "5", nil, 5, {"a" => 1}, "[1,\xff]"].each do |stored|
      expect(type.deserialize(stored)).to be_nil, "for #{stored.inspect}"
    end
  end

  # A change of the result must not change the value that Rails holds as stored.
  it "returns a copy of a serialized vector from cast and deserialize" do
    vector = described_class.new
    data = vector.serialize([1.0, 2.0])

    vector.cast(data) << 3.0
    vector.deserialize(data) << 4.0

    expect(data.values).to eq([1.0, 2.0])
  end

  # The native transport sends a stored array already decoded.
  it "reads a stored Array without the input checks" do
    expect(described_class.new.deserialize([1, nil])).to eq([1.0, 0.0])
  end

  # The vector engine takes only an array: an ARRAY[...] literal inline, or a
  # float8[] parameter. Document collections take both too.
  it "serializes to a value the adapter writes as an array" do
    data = described_class.new.serialize([0.5, 1.5])
    conn = ActiveRecord::Base.connection

    expect(data.to_s).to eq("[0.5, 1.5]")
    expect(conn.quote(data)).to eq("ARRAY[0.5, 1.5]")
    expect(conn.type_cast(data)).to eq(value: "{0.5,1.5}", type: 1022, format: 0)
  end
end

RSpec.describe "AR writes to a VECTOR column", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_vecw_#{SecureRandom.hex(4)}" }
  let(:model) do
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      def self.name = "TestVectorWrite"
    end
  end

  after { conn.drop_collection(name, if_exists: true) }

  {
    "document_strict" => "WITH (engine='document_strict')",
    "vector engine" => "WITH (engine='vector', vector_field='embedding', dim=3)"
  }.each do |label, with|
    it "create!, insert_all and update! write on a #{label} collection" do
      conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, embedding VECTOR(3), label TEXT) #{with}")

      record = model.create!(id: "a", embedding: [1.0, 2.0, 3.0], label: "x")
      created = record.embedding
      model.insert_all([{id: "b", embedding: [3.0, 2.0, 1.0], label: "y"}])
      model.transaction { model.insert_all([{id: "c", embedding: [1.0, 1.0, 1.0], label: "z"}]) }
      record.update!(embedding: [9.0, 9.0, 9.0])

      expect([created, record.embedding]).to eq([[1.0, 2.0, 3.0], [9.0, 9.0, 9.0]])
      expect(model.order(:id).map { |r| [r.id, r.embedding] })
        .to eq([["a", [9.0, 9.0, 9.0]], ["b", [3.0, 2.0, 1.0]], ["c", [1.0, 1.0, 1.0]]])
    end
  end

  it "keeps the stored vector when an update gets a bad value" do
    conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, embedding VECTOR(3)) WITH (engine='document_strict')")
    record = model.create!(id: "a", embedding: [1.0, 2.0, 3.0])

    expect { record.update!(embedding: [1.0, nil, 3.0]) }.to raise_error(ArgumentError)
    expect { model.insert_all([{id: "b", embedding: "garbage"}]) }.to raise_error(ArgumentError)
    expect(model.pluck(:id, :embedding)).to eq([["a", [1.0, 2.0, 3.0]]])
  end

  it "create! writes a vector that search_vector finds on a schemaless collection" do
    conn.create_collection(name)
    conn.create_vector_index("idx_#{name}_emb", on: name, column: :embedding, metric: :cosine, dim: 3)
    model.include(NodeDB::Vector)
    model.attribute :embedding, :vector

    model.create!(id: "a", embedding: [0.1, 0.2, 0.3])
    model.create!(id: "b", embedding: [0.9, 0.1, 0.0])

    expect(model.search_vector(:embedding, [0.1, 0.2, 0.3], limit: 2).size).to eq(2)
    expect(model.find("a").embedding).to eq([0.1, 0.2, 0.3])
  end
end

RSpec.describe "AR reads a VECTOR attribute over native", :integration do
  after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

  # Native sends a stored number as an Integer, not as text.
  it "reads a stored number as nil and lets an update repair it" do
    NodedbHelper.connect!
    config = ActiveRecord::Base.connection_db_config.configuration_hash
    ActiveRecord::Base.establish_connection(config.merge(transport: "native", port: NodedbHelper::NATIVE_PORT))
    conn = ActiveRecord::Base.connection
    name = "test_vecn_#{SecureRandom.hex(4)}"
    conn.create_collection(name)
    conn.execute("INSERT INTO #{name} (id, embedding) VALUES ('a', 5)")
    model = Class.new(ActiveRecord::Base) do
      self.table_name = name
      def self.name = "TestVectorNative"
      attribute :embedding, :vector
    end

    record = model.find("a")
    expect(record.embedding).to be_nil
    expect(model.pluck(:embedding)).to eq([nil])
    record.update!(embedding: [1.0, 2.0, 3.0])
    expect(record.reload.embedding).to eq([1.0, 2.0, 3.0])
  ensure
    conn&.drop_collection(name, if_exists: true)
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
    expect(results.first).to include("surrogate" => a_kind_of(Integer).or(be_nil), "distance" => a_kind_of(Float))
  end

  # NodeDB 38d9d9f91 returns these rows, also for a key that does not match.
  it "leaves out a row without a vector" do
    conn.execute("INSERT INTO #{collection_name} (id, title) VALUES ('none', 'No vector')")
    search = ->(**options) { TestArticle.search_vector(:embedding, [0.1, 0.2, 0.3], **options).map { |row| row["id"] } }

    expect(search.call).to eq(%w[a1 a2])
    expect(search.call(filter: "title <> 'x'")).to eq(%w[a1 a2])
    expect(search.call(filter: "id = 'a2'")).to eq(%w[a2])
    expect(search.call(filter: "id = 'missing'")).to eq([])
  end

  it "returns the squared L2 distance of a filtered search without an index" do
    conn.execute("DROP VECTOR INDEX idx_#{collection_name}_emb")
    results = TestArticle.search_vector(:embedding, [0.1, 0.2, 0.3], limit: 2, filter: "id <> 'zz'")
    expect(results.map { |r| [r["id"], r["surrogate"]] }).to eq([["a1", nil], ["a2", nil]])
    expect(results.map { |r| r["distance"] }).to match([be_within(1e-6).of(0.0), be_within(1e-6).of(0.27)])
  end

  it "drop_vector_index of a missing index leaves a transaction usable" do
    conn.transaction do
      conn.drop_vector_index("never_existed_#{SecureRandom.hex(2)}")
      conn.execute("INSERT INTO #{collection_name} (id, title) VALUES ('a3', 'After the drop')")
    end

    expect(conn.select_values("SELECT id FROM #{collection_name} WHERE id = 'a3'")).to eq(["a3"])
  end

  it "drop_vector_index removes the index" do
    index = "idx_#{collection_name}_emb"
    names = -> { conn.show_indexes(collection_name).map { |r| r["index_name"] } }
    expect(names.call).to include(index)

    conn.drop_vector_index(index)

    expect(names.call).not_to include(index)
  end

  it "keeps the columns of sibling classes apart" do
    parent = Class.new(ActiveRecord::Base) do
      self.abstract_class = true
      include NodeDB::Vector
    end
    title, body = [:title_vec, :body_vec].map { |column| Class.new(parent) { vector_column column, dim: 3 } }

    expect(title._vector_columns).to eq(title_vec: {dim: 3, metric: :cosine})
    expect(body._vector_columns).to eq(body_vec: {dim: 3, metric: :cosine})
    expect(parent._vector_columns).to eq({})
  end

  it "adds a column to the columns its parent declares" do
    parent = Class.new(ActiveRecord::Base) do
      self.abstract_class = true
      include NodeDB::Vector

      vector_column :title_vec, dim: 3
    end
    child = Class.new(parent) { vector_column :body_vec, dim: 3 }

    expect(child._vector_columns.keys).to eq([:title_vec, :body_vec])
    expect(parent._vector_columns.keys).to eq([:title_vec])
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

RSpec.describe "In-place changes of a VECTOR column", :integration do
  let(:conn) { ActiveRecord::Base.connection }
  let(:name) { "test_adapter_vec_#{SecureRandom.hex(4)}" }
  let(:model) do
    tname = name
    Class.new(ActiveRecord::Base) do
      self.table_name = tname
      def self.name = "TestVectorInPlace"
    end
  end

  before { conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, embedding VECTOR(3)) WITH (engine='document_strict')") }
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

      it "saves an element changed on a loaded record" do
        model.create!(id: "a", embedding: [0.1, 1e-7, 1])
        record = model.find("a")
        expect([record.embedding.size, record.changed?]).to eq([3, false])

        record.embedding[0] = 9.0
        record.save!

        expect(model.find("a").embedding[0]).to eq(9.0)
      end

      it "saves an element changed after create!" do
        record = model.create!(id: "a", embedding: [0.1, 1e-7, 1])
        expect([record.embedding.size, record.changed?]).to eq([3, false])

        record.embedding[0] = 9.0
        record.save!
        expect(model.find("a").embedding[0]).to eq(9.0)

        record.embedding[0] = 7.0
        record.save!
        expect(model.find("a").embedding[0]).to eq(7.0)
      end

      it "rejects a search_vector column that is not a plain name" do
        searcher = model.tap { |m| m.include(NodeDB::Vector) }

        ["body title", "a-b"].each do |column|
          expect { searcher.search_vector(column, [1.0, 2.0, 3.0]) }.to raise_error(ArgumentError, /plain column name/)
        end
      end

      it "rejects a search_vector limit that is not a positive Integer" do
        searcher = model.tap { |m| m.include(NodeDB::Vector) }

        [nil, "5", 0].each do |limit|
          expect { searcher.search_vector(:embedding, [1.0, 2.0, 3.0], limit: limit) }
            .to raise_error(ArgumentError, /limit:/)
        end
      end
    end
  end
end
