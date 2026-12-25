require "spec_helper"
require "securerandom"
require_relative "support/ranked_search"

RSpec.describe NodeDB::HybridSearch do
  shared_examples "hybrid search" do
    include_context "ranked collection"

    let(:query) { "it's solar $1 power?" }
    let(:raw_score) do
      "rrf_score(vector_distance(embedding, ARRAY[1.0, 0.0, 0.0]), bm25_score(body, 'it''s solar $1 power?'), 60, 60)"
    end

    def search(scope, limit: 10) = scope.hybrid_search(query, embedding: [1, 0, 0], limit: limit)

    it_behaves_like "a ranked search"

    it "uses both signals" do
      by_text = doc.hybrid_search("gardening", embedding: [0, 1, 0], limit: 5, k: [1000, 1]).first
      by_vector = doc.hybrid_search("gardening", embedding: [0, 1, 0], limit: 5, k: [1, 1000]).first

      expect([by_text.id, by_vector.id]).to eq(%w[d c])
    end

    it "passes k, vector first" do
      score = "rrf_score(vector_distance(embedding, ARRAY[0.0, 1.0, 0.0]), bm25_score(body, 'solar'), 10, 90)"
      rows = conn.select_all("SELECT id, #{score} AS s FROM #{name} ORDER BY #{score} DESC LIMIT 5")

      expect(hits(doc.hybrid_search("solar", text: :body, vector: "embedding", embedding: [0, 1, 0], limit: 5, k: [10, 90])))
        .to eq(rows.map { |row| [row["id"], row["s"].to_f] })
    end

    # NodeDB takes max(20, 3 * LIMIT) candidates by each signal. With LIMIT 1
    # no row is in both lists. With LIMIT 10 some are, and one of them is best.
    it "first, take and pick give the best row of the relation, not of a LIMIT 1 query" do
      angle = ->(degrees) { [Math.cos(degrees * Math::PI / 180), Math.sin(degrees * Math::PI / 180), 0.0] }
      doc.transaction do
        1.upto(20) do |i|
          doc.create!(id: "v#{i}", tenant: "big", body: "gardening", embedding: angle.call(i))
          doc.create!(id: "t#{i}", tenant: "big", body: "solar" + " x" * i, embedding: angle.call(90 - i))
        end
      end
      relation = ->(limit) { doc.where(tenant: "big").hybrid_search("solar", embedding: [1, 0, 0], limit: limit) }
      best = relation.call(10).to_a.first.id

      expect(relation.call(1).to_a.first.id).not_to eq(best)
      expect([relation.call(10).first.id, relation.call(10).take.id, relation.call(10).pick(:id)]).to all(eq(best))
      expect(relation.call(10).pick(Arel.sql("upper(id)"))).to eq(best.upcase)
    end

    it "raises for a bad argument" do
      call = ->(q = "solar", **options) { doc.hybrid_search(q, embedding: [1, 0, 0], limit: 5, **options) }

      ["", "  ", nil].each { |q| expect { call.call(q) }.to raise_error(ArgumentError, /text query is empty/) }
      expect { call.call(text: :tenant) }.to raise_error(ArgumentError, /not declared with fts_column/)
      expect { call.call(vector: :terms) }.to raise_error(ArgumentError, /not declared with vector_column/)
      [60, [60], [60, 0], [60, -1], [60, 1.5], [60, "60"], [1, 2, 3], nil].each do |k|
        expect { call.call(k: k) }.to raise_error(ArgumentError, /k: must be two positive Integers/), k.inspect
      end
      [nil, [], ["x"], [Float::NAN, 0, 0], [1, nil, 0]].each do |embedding|
        expect { call.call(embedding: embedding) }.to raise_error(ArgumentError, /embedding/), embedding.inspect
      end
      expect { call.call(embedding: [1, 0]).to_a }.to raise_error(ActiveRecord::StatementInvalid, /dimension/)
    end

    it "asks for text: or vector: when the model declares none or two" do
      two = Class.new(doc) { fts_column :tenant }
      two.table_name = name
      expect { two.hybrid_search("solar", embedding: [1, 0, 0], limit: 5) }.to raise_error(ArgumentError, /text: is required.*2 columns/)

      bare = stub_const("BareDoc", Class.new(ActiveRecord::Base) { include NodeDB::HybridSearch })
      expect { bare.hybrid_search("solar", embedding: [1], limit: 5) }.to raise_error(ArgumentError, /text: is required.*0 columns/)
    end

    it "reads the declared attributes of a schemaless collection" do
      other = "#{name}_s"
      conn.create_collection(other)
      conn.create_fulltext_index("#{other}_f", on: other, column: :body)
      conn.create_vector_index("#{other}_v", on: other, column: :embedding, dim: 3)
      model = Class.new(ActiveRecord::Base) do
        self.table_name = other
        def self.name = "SchemalessRanked"
        include NodeDB::Vector
        include NodeDB::FullTextSearch
        include NodeDB::HybridSearch

        vector_column :embedding, dim: 3
        fts_column :body
        attribute :body, :string
        attribute :tenant, :string
        attribute :embedding, :vector
      end
      model.create!(id: "a", body: "solar power", tenant: "t1", embedding: [1, 0, 0])
      model.create!(id: "b", body: "wind", tenant: "t1", embedding: [0, 1, 0])
      model.create!(id: "c", body: "solar power", tenant: "t2", embedding: [1, 0, 0])

      hits = model.where(tenant: "t1").hybrid_search("solar", embedding: [1, 0, 0], limit: 5).to_a
      expect(hits.map { |hit| [hit.id, hit.body, hit.tenant, hit.embedding] })
        .to eq([["a", "solar power", "t1", [1.0, 0.0, 0.0]], ["b", "wind", "t1", [0.0, 1.0, 0.0]]])
      expect(hits.map(&:search_score)).to all(be_a(Float))
    ensure
      conn.drop_collection(other, if_exists: true)
    end
  end

  context "over pgwire", :integration do
    include_examples "hybrid search"
  end

  context "over native", :integration do
    include_context "native transport"
    include_examples "hybrid search"
  end
end
