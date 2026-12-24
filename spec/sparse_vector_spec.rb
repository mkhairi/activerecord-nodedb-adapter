require "spec_helper"
require "securerandom"
require "stringio"
require_relative "support/ranked_search"

RSpec.describe NodeDB::SparseVector do
  describe ActiveRecord::ConnectionAdapters::Nodedb::Type::SparseVector do
    subject(:type) { described_class.new }

    it "casts a Hash and a literal to a Hash sorted by dimension" do
      expect(type.cast({7 => 1, "3" => "0.5"})).to eq(3 => 0.5, 7 => 1.0)
      expect(type.cast({7 => 1, 3 => 0.5}).keys).to eq([3, 7])
      expect(type.cast("{ 7: 1.0, 3 : 5e-1 }").to_a).to eq([[3, 0.5], [7, 1.0]])
      expect(type.cast(2**32 - 1 => 1.0)).to eq(4294967295 => 1.0)
      expect(type.cast({})).to eq({})
      expect(type.cast("{}")).to eq({})
      expect([type.cast(nil), type.cast(" ")]).to eq([nil, nil])
    end

    it "serializes to the literal that NodeDB reads" do
      expect(type.serialize({7 => 0.5, 3 => 1})).to eq("{3: 1.0, 7: 0.5}")
      expect(type.serialize({1 => 0.00001, 2 => -2, 3 => 0})).to eq("{1: 1.0e-05, 2: -2.0, 3: 0.0}")
      expect(type.serialize({})).to eq("{}")
      expect(type.serialize(nil)).to be_nil
    end

    {
      "a negative dimension" => {-1 => 1.0},
      "a Float dimension" => {1.5 => 1.0},
      "a word as dimension" => {"rust" => 1.0},
      "a nil dimension" => {nil => 1.0},
      "a dimension over 2**32 - 1" => {2**32 => 1.0},
      "a duplicate dimension" => {1 => 1.0, "1" => 2.0},
      "a duplicate dimension in a literal" => "{1: 1.0, 1: 2.0}",
      "NaN" => {1 => Float::NAN},
      "Infinity" => {1 => Float::INFINITY},
      "a weight over the 32-bit range" => {1 => 1e60},
      "a nil weight" => {1 => nil},
      "a weight that is not a number" => {1 => "x"},
      "text" => "junk",
      "a Ruby hash as text" => "{1 => 0.5}",
      "JSON" => '{"1": 0.5}',
      "a trailing comma" => "{1: 1.0,}",
      "an Array" => [1.0, 2.0]
    }.each do |label, value|
      it "raises for #{label}" do
        expect { type.cast(value) }.to raise_error(ArgumentError, /sparse vector/)
        expect { type.assert_valid_value(value) }.to raise_error(ArgumentError)
      end
    end

    it "reads stored text that is not a sparse vector as nil" do
      expect(type.deserialize("{1 => 0.5}")).to be_nil
      expect(type.deserialize('{"1":1.0}')).to be_nil
      expect(type.deserialize("{1: 1.0, 1: 2.0}")).to eq(1 => 2.0)
    end

    it "compares values, so the spacing of stored text is not a change" do
      expect(type.changed_in_place?("{ 7:1, 3: 0.5 }", {3 => 0.5, 7 => 1.0})).to be(false)
      expect(type.changed_in_place?("{3: 0.5}", {3 => 0.6})).to be(true)
    end

    it "is registered as :sparse_vector, for attributes and generators" do
      expect(ActiveRecord::Type.lookup(:sparse_vector, adapter: :nodedb)).to be_a(described_class)
      expect(ActiveRecord::ConnectionAdapters::NodedbAdapter.valid_type?(:sparse_vector)).to be(true)
    end
  end

  shared_examples "sparse search" do
    include_context "ranked collection"

    def search(scope, limit: 10) = scope.nearest_sparse(:terms, {2 => 0.5, 1 => 1}, limit: limit)
    let(:raw_score) { "sparse_score(terms, '{1: 1.0, 2: 0.5}')" }

    it_behaves_like "a ranked search"

    it "finds a row written with a Hash, after create, update and insert_all" do
      find = ->(dimension) { doc.nearest_sparse(:terms, {dimension => 2}, limit: 5).map { |hit| [hit.id, hit.search_score] } }

      record = doc.create!(id: "n", terms: {20 => 0.5})
      expect(record.terms).to eq(20 => 0.5)
      expect(find.call(20)).to eq([["n", 1.0]])
      record.update!(terms: {21 => 1.0})
      expect([find.call(20), find.call(21)]).to eq([[], [["n", 2.0]]])
      expect(record.reload.terms).to eq(21 => 1.0)
      record.update!(terms: nil)
      expect([find.call(21), doc.find("n").terms]).to eq([[], nil])
      doc.insert_all([{id: "m", terms: {22 => 1.0}}])
      expect(find.call(22)).to eq([["m", 2.0]])
    end

    # Ruby writes these weights as 1.0e-05 and 1.0e+20.
    it "stores and queries a very small and a very large weight" do
      {40 => 0.00001, 41 => 1e20}.each do |dimension, weight|
        doc.create!(id: "e#{dimension}", terms: {dimension => weight})
        expect(doc.find("e#{dimension}").terms).to eq(dimension => weight)

        hit = doc.nearest_sparse(:terms, {dimension => 2}, limit: 5).sole
        expect([hit.id, hit.search_score / (2 * weight)]).to match(["e#{dimension}", be_within(1e-6).of(1)])
      end
      doc.create!(id: "e42", terms: {42 => 1})
      [0.00001, 1e20].each do |weight|
        hit = doc.nearest_sparse(:terms, {42 => weight}, limit: 5).sole
        expect(hit.search_score / weight).to be_within(1e-6).of(1)
      end
    end

    it "saves an in-place change of the Hash" do
      record = doc.find("b")
      expect(record.changed?).to be(false)
      record.terms[30] = 1.0
      expect(record.changed).to eq(["terms"])
      record.save!
      expect(doc.nearest_sparse(:terms, {30 => 1}, limit: 5).ids).to eq(["b"])
      expect(record.changed?).to be(false)
    end

    it "raises at assignment for a value that is not a sparse vector" do
      expect { doc.new(terms: {-1 => 1.0}) }.to raise_error(ArgumentError)
    end

    it "count and exists? leave out rows that share no dimension with the query" do
      relation = doc.where(id: "z").nearest_sparse(:terms, {1 => 1.0}, limit: 5)

      expect([relation.to_a, relation.count, relation.size]).to eq([[], 0, 0])
      expect([relation.exists?, relation.any?, relation.empty?, relation.exists?("z")]).to eq([false, false, true, false])
    end

    it "takes the query as a literal, and ranks by negative weights" do
      expect(hits(doc.nearest_sparse(:terms, "{1: 1.0}", limit: 1))).to eq([["a", 3.0]])
      expect(doc.nearest_sparse(:terms, {1 => -1}, limit: 5).ids).to eq(%w[d b a])
    end

    it "raises for an empty query, a bad query and an undeclared column" do
      [{}, "{}", nil, "", {1 => 0.0}].each do |query|
        expect { doc.nearest_sparse(:terms, query, limit: 5) }.to raise_error(ArgumentError, /no weight/), query.inspect
      end
      expect { doc.nearest_sparse(:terms, "junk'", limit: 5) }.to raise_error(ArgumentError, /not a sparse vector/)
      expect { doc.nearest_sparse(:body, {1 => 1}, limit: 5) }.to raise_error(ArgumentError, /not declared with sparse_vector_column/)
    end

    # NodeDB returns no rows and no error for each of these.
    it "raises for a column that has no sparse index" do
      other = "#{name}_o"
      model = Class.new(ActiveRecord::Base) do
        self.table_name = other
        def self.name = "OtherDoc"
        include NodeDB::SparseVector

        sparse_vector_column :terms
      end
      {
        "a TEXT column" => ->(t) { t.text :terms },
        "no declared column" => ->(t) {}
      }.each do |label, columns|
        conn.create_document_strict(other) do |t|
          t.text :id, primary_key: true
          columns.call(t)
        end
        model.reset_column_information
        expect { model.nearest_sparse(:terms, {1 => 1}, limit: 5) }.to raise_error(ArgumentError, /SPARSEVECTOR/), label
        conn.drop_collection(other)
      end
      conn.create_collection(other) do |t|
        t.text :id, primary_key: true
        t.sparse_vector :terms
      end
      model.reset_column_information
      expect { model.nearest_sparse(:terms, {1 => 1}, limit: 5) }.to raise_error(ArgumentError, /document_strict/)
    ensure
      conn.drop_collection(other, if_exists: true)
    end

    it "add_column and t.column take :sparse_vector, and the added column is indexed for each later write" do
      other = "test_articles_#{SecureRandom.hex(4)}"
      conn.create_document_strict(other) do |t|
        t.text :id, primary_key: true
        t.column :first, :sparse_vector
      end
      conn.execute("INSERT INTO #{other} (id) VALUES ('old')")
      conn.add_column(other, :terms, :sparse_vector)
      model = Class.new(ActiveRecord::Base) do
        self.table_name = other
        def self.name = "AddedColumnDoc"
        include NodeDB::SparseVector

        sparse_vector_column :first
        sparse_vector_column :terms
      end

      expect(conn.columns(other).to_h { |c| [c.name, c.sql_type] }).to include("first" => "SPARSEVECTOR", "terms" => "SPARSEVECTOR")
      model.find("old").update!(terms: {1 => 1})
      model.create!(id: "new", first: {1 => 1}, terms: {1 => 2})
      expect(model.nearest_sparse(:terms, {1 => 1}, limit: 5).ids).to eq(%w[new old])
      expect(model.nearest_sparse(:first, {1 => 1}, limit: 5).ids).to eq(%w[new])
    ensure
      conn.drop_collection(other, if_exists: true)
    end

    it "a schema dump creates the column again" do
      out = StringIO.new
      dumped = "ranked_dump_#{SecureRandom.hex(4)}"
      conn.create_document_strict(dumped) do |t|
        t.text :id, primary_key: true
        t.sparse_vector :terms
      end
      ActiveRecord::SchemaDumper.dump(ActiveRecord::Base.connection_pool, out)
      section = out.string[/^  create_document_strict "#{dumped}".*?^  end$/m]
      expect(section).to include(%(t.column :terms, "SPARSEVECTOR"))

      conn.drop_collection(dumped)
      conn.instance_eval(section)
      conn.schema_cache.clear!
      expect(conn.columns(dumped).find { |c| c.name == "terms" }.sql_type).to eq("SPARSEVECTOR")
    ensure
      conn.drop_collection(dumped, if_exists: true)
    end
  end

  context "over pgwire", :integration do
    include_examples "sparse search"
  end

  context "over native", :integration do
    include_context "native transport"
    include_examples "sparse search"
  end
end
