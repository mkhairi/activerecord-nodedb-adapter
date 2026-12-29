require "spec_helper"
require "securerandom"
require_relative "support/ranked_search"

# fts_search and nearest_vector return a ranked relation. The ids run against
# the ranking, so a lost ORDER BY shows.
RSpec.describe "fts_search and nearest_vector relations", :integration do
  shared_examples "ranked relations" do
    let(:conn) { ActiveRecord::Base.connection }
    let(:suffix) { SecureRandom.hex(4) }
    let(:name) { "test_articles_#{suffix}" }
    let(:kids_name) { "test_articles_k#{suffix}" }
    let(:query) { [1.0, 0.0, 0.0] }
    let(:kid) do
      table = kids_name
      stub_const("RankedKid", Class.new(ActiveRecord::Base) do
        self.table_name = table
        self.primary_key = "id"
      end)
    end
    let(:doc) do
      table = name
      kid_class = kid.name
      stub_const("RankedRow", Class.new(ActiveRecord::Base) do
        self.table_name = table
        self.primary_key = "id"
        self.inheritance_column = "kind"
        include NodeDB::FullTextSearch
        include NodeDB::Vector

        fts_column :body
        fts_column :title
        vector_column :embedding, dim: 3
        has_many :kids, class_name: kid_class, foreign_key: "doc_id"
      end)
    end
    # "n" has no vector.
    let(:rows) do
      [
        ["e", "t1", "solar", "gardening", [0.0, 0.0, 1.0]],
        ["d", "t2", "a", "solar aa bb cc dd ee", [0.1, 1.0, 0.0]],
        ["c", "t2", "b", "solar aa bb", [0.5, 0.5, 0.0]],
        ["b", "t1", "c", "solar aa", [0.9, 0.1, 0.0]],
        ["a", "t2", "d", "solar", [1.0, 0.0, 0.0]],
        ["n", "t1", "e", "moon", nil]
      ]
    end
    # Each search, with the ids it returns in order and the SQL that ranks.
    let(:searches) do
      {
        "fts_search" => [
          ->(scope, **options) { scope.fts_search("solar", **options) },
          %w[a b c d], "bm25_score(body, 'solar')", "DESC", :search_score
        ],
        "nearest_vector" => [
          ->(scope, limit: 20) { scope.nearest_vector(query, limit: limit) },
          %w[a b c d e], "vector_distance(embedding, ARRAY[1.0, 0.0, 0.0])", "ASC", :search_distance
        ]
      }
    end

    before do
      conn.create_fts(name, fulltext: [:body, :title]) do |t|
        t.text :id, primary_key: true
        t.text :kind
        t.text :tenant
        t.text :title
        t.text :body
        t.text :mark
        t.timestamp :seen_at
        t.vector :embedding, dim: 3
      end
      conn.create_collection(kids_name, engine: :document_strict, id: false) do |t|
        t.text :id, primary_key: true
        t.text :doc_id
      end
      seed
      # "a" has no kid, so a join drops the best row.
      %w[b b b c e].each_with_index { |doc_id, i| kid.create!(id: "k#{i}", doc_id: doc_id) }
    end

    after do
      conn.drop_collection(name, if_exists: true)
      conn.drop_collection(kids_name, if_exists: true)
    end

    def seed
      rows.each do |id, tenant, title, body, embedding|
        vector = embedding ? "ARRAY#{embedding}" : "NULL"
        conn.execute("INSERT INTO #{name} (id, tenant, title, body, embedding) VALUES ('#{id}', '#{tenant}', '#{title}', '#{body}', #{vector})")
      end
    end

    # Only for a collection with rows. On released 0.7.2 a DELETE that matches
    # no row fails at random.
    def reseed
      conn.execute("DELETE FROM #{name}")
      seed
    end

    def sql_of
      log = []
      callback = lambda { |*, payload| log << payload[:sql] unless payload[:name] == "SCHEMA" }
      ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
      log
    end

    def each_search
      searches.each { |label, (search, ids, sql, direction, reader)| yield label, search, ids, sql, direction, reader }
    end

    it "returns records best first, with the values of the raw SQL" do
      each_search do |label, search, ids, sql, direction, reader|
        where = (label == "fts_search") ? "text_match(body, 'solar')" : "embedding IS NOT NULL"
        raw = conn.select_all("SELECT id, #{sql} AS s FROM #{name} WHERE #{where} ORDER BY #{sql} #{direction} LIMIT 20")
        hits = search.call(doc.all).to_a

        expect(hits).to all(be_a(doc))
        expect(hits.map(&:id)).to eq(ids), label
        expect(hits.map { |hit| [hit.id, hit.public_send(reader)] }).to eq(raw.map { |row| [row["id"], row["s"].to_f] })
        expect(hits.map(&reader)).to all(be_a(Float))
        expect(hits.first.body).to eq("solar")
      end
    end

    # NodeDB reads DESC on a distance as ascending, so only the SQL shows it.
    it "sorts a distance ascending and a score descending" do
      each_search do |_, search, _, _, direction|
        sql = sql_of { search.call(doc.all).load }.last

        expect(sql).to match(/ORDER BY (bm25_score|vector_distance)\(.*\) #{direction} LIMIT/)
      end
    end

    it "applies where before and after the ranking, a literal OR, none and default_scope" do
      scoped = Class.new(doc) do
        self.inheritance_column = nil
        default_scope { where(tenant: "t2") }
      end
      scoped.table_name = name

      each_search do |label, search, ids|
        expect(search.call(doc.where(tenant: "t2")).ids).to eq(%w[a c d]), label
        expect(search.call(doc.all, limit: 1).where(tenant: "t1").ids).to eq(%w[b])
        ored = doc.where(Arel.sql("id = ? OR id = ?", "c", "d"))
        expect(search.call(ored).ids).to eq(%w[c d])
        expect(search.call(doc.where(tenant: "t2")).where(Arel.sql("id = ? OR id = ?", "b", "c")).ids).to eq(%w[c])
        expect(search.call(doc.none).to_a).to eq([])
        expect(search.call(doc.none).count).to eq(0)
        expect(search.call(scoped).ids).to eq(%w[a c d])
        expect(scoped.unscoped { search.call(scoped) }.ids).to eq(ids)
        expect(search.call(doc.all).merge(doc.where(tenant: "t1")).ids.first).to eq("b")
        expect(search.call(doc.where(tenant: "t1")).or(search.call(doc.where(tenant: "t2"))).ids).to eq(ids)
      end
    end

    it "counts, tests and reads the rows it returns" do
      each_search do |label, search, ids|
        relation = -> { search.call(doc.all, limit: 3) }
        top = ids.first(3)

        expect([relation.call.count, relation.call.size, relation.call.count("*")]).to eq([3, 3, 3]), label
        expect([relation.call.count(:body), relation.call.count(:mark), relation.call.calculate(:count, :id)]).to eq([3, 0, 3])
        expect(relation.call.ids).to eq(top)
        expect(relation.call.pluck(:id)).to eq(top)
        expect([relation.call.first.id, relation.call.second.id, relation.call.last.id]).to eq(top)
        expect([relation.call.exists?, relation.call.any?, relation.call.exists?("b"), relation.call.exists?("z")])
          .to eq([true, true, true, false])
        expect(search.call(doc.all).limit(2).ids).to eq(ids.first(2))
        expect(search.call(doc.all).order(:id).ids).to eq(ids)
        expect(search.call(doc.all).sum { |record| record.tenant.size }).to eq(ids.size * 2)
      end
    end

    it "raises for a call that reads or writes other rows" do
      each_search do |_, search|
        relation = search.call(doc.all, limit: 2)

        {
          /compute sum/ => -> { relation.sum(:title) },
          /compute maximum/ => -> { relation.maximum(:id) },
          /compute minimum/ => -> { relation.minimum(:id) },
          /compute average/ => -> { relation.average(:title) },
          /pluck distinct/ => -> { relation.distinct.pluck(:tenant) },
          /cannot pluck distinct/ => -> { relation.distinct.pick(:tenant) },
          /distinct values, because NodeDB/ => -> { relation.distinct.count(:mark) },
          /cannot group/ => -> { relation.group(:tenant) },
          /change its order/ => -> { relation.unscope(:order).to_a },
          /order or run in batches/ => -> { relation.except(:order).update_all(mark: "x") },
          /count distinct/ => -> { relation.count("DISTINCT tenant") },
          /in batches/ => -> { relation.find_each { nil } },
          /offset/ => -> { relation.offset(1) },
          /order of the scope/ => -> { search.call(doc.order(:id)) }
        }.each { |message, call| expect(&call).to raise_error(ArgumentError, message) }
        expect { relation.merge(doc.group(:tenant)) }.to raise_error(ArgumentError, /cannot group/)
        expect { relation.merge(doc.reorder(:id)) }.to raise_error(ArgumentError, /change its order/)
        expect { relation.reverse_order.load }.to raise_error(ActiveRecord::IrreversibleOrderError)
        expect { relation.or(doc.where(id: "e")) }.to raise_error(ArgumentError, /compatible/)
        expect(relation.unscope(where: :tenant).ids.size).to eq(2)
      end
    end

    it "raises for only(:where, :limit) and a merge into an ordered or offset relation, and writes nothing" do
      each_search do |_, search|
        relation = -> { search.call(doc.all, limit: 2) }

        {
          relation.call.only(:where, :limit) => /change its order/,
          doc.order(:id).merge(relation.call) => /change its order/,
          doc.offset(1).merge(relation.call) => /apply an offset/
        }.each do |other, message|
          expect { other.to_a }.to raise_error(ArgumentError, message)
          expect { other.update_all(mark: "x") }.to raise_error(ArgumentError, message)
        end
      end
      expect(doc.where(mark: "x").count).to eq(0)
    end

    it "raises for a write without the order, with or without a limit, and writes nothing" do
      each_search do |_, search|
        relation = -> { search.call(doc.all, limit: 2) }

        expect { relation.call.unscope(:order, :limit).update_all(mark: "x") }.to raise_error(ArgumentError, /change its order/)
        expect { relation.call.only(:where).delete_all }.to raise_error(ArgumentError, /change its order/)
      end
      expect(doc.where(mark: "x").count).to eq(0)
      expect(doc.count).to eq(rows.size)
    end

    it "keeps its checks on a dup, which is independent" do
      each_search do |_, search, ids|
        relation = search.call(doc.all, limit: 2)

        expect { relation.dup.only(:where, :limit).update_all(mark: "x") }.to raise_error(ArgumentError, /change its order/)
        expect { relation.dup.maximum(:id) }.to raise_error(ArgumentError, /compute maximum/)
        expect(relation.dup.where!(tenant: "t1").ids).to eq(search.call(doc.where(tenant: "t1"), limit: 2).ids)
        expect(relation.ids).to eq(ids.first(2))
      end
      expect(doc.where(mark: "x").count).to eq(0)
    end

    # Rails calls except(:order) on the scope of an association. "e" is in
    # tenant t1 and "a" in t2.
    it "is the scope of a has_many, which preload reads too" do
      searches.each_with_index do |(label, (search, _)), index|
        peers = :"peers#{index}"
        doc.has_many peers, -> { search.call(self) }, class_name: "RankedRow", primary_key: :tenant, foreign_key: :tenant
        expected = {"e" => search.call(doc.where(tenant: "t1")).ids, "a" => search.call(doc.where(tenant: "t2")).ids}

        expect(expected.values).to all(be_any)
        expected.each do |id, ids|
          expect(doc.find(id).public_send(peers).map(&:id)).to eq(ids), label
          expect(doc.find(id).public_send(peers).count).to eq(ids.size)
        end
        # RefuseRankedPreload patches a private Rails class. This fails if
        # Rails renames the method.
        [:preload, :includes].each do |loader|
          expect { doc.where(id: %w[e a]).public_send(loader, peers).to_a }.to raise_error(ArgumentError, /cannot preload 2 keys/)
          expected.each do |id, ids|
            expect(doc.where(id: id).public_send(loader, peers).first.public_send(peers).map(&:id)).to eq(ids)
          end
        end
      end
    end

    it "preloads a plain association with a limit, and the associations of the hits" do
      doc.has_many :titled, -> { order(:body).limit(2) }, class_name: "RankedRow", primary_key: :tenant, foreign_key: :tenant

      expect(doc.where(id: %w[e a]).preload(:titled).flat_map { |owner| owner.titled.to_a }.size).to eq(2)
      each_search do |_, search|
        expect(search.call(doc.all).preload(:kids).to_a.first(3).map { |hit| hit.kids.size }).to eq([0, 3, 1])
      end
    end

    # What docs/sparse_vector.md says about these. The owner has its own table,
    # because NodeDB gets an eager_load of a table with itself wrong. "e", "b"
    # and "n" are in tenant t1, "a", "c" and "d" in t2.
    it "eager_load, joins and has_many :through of the association drop limit:" do
      vector = query
      kid.create!(id: "o1", doc_id: "t1")
      kid.create!(id: "o2", doc_id: "t2")
      doc
      owned = {class_name: "RankedRow", primary_key: :doc_id, foreign_key: :tenant}
      kid.has_many :near, -> { nearest_vector(vector, limit: 1) }, **owned
      kid.has_many :near_kids, through: :near, source: :kids
      kid.has_many :texts, -> { fts_search("solar", limit: 1) }, **owned

      expect(kid.find("o2").near.map(&:id)).to eq(%w[a])
      expect(kid.where(id: "o2").eager_load(:near).to_a.first.near.map(&:id)).to match_array(%w[a c d])
      expect(kid.where(id: "o2").joins(:near).to_a.size).to eq(3)
      expect(kid.find("o1").near_kids.map(&:doc_id)).to eq(%w[b b b e])
      expect { kid.where(id: "o2").eager_load(:texts).to_a }.to raise_error(ActiveRecord::StatementInvalid, /no per-row value/)
      expect { kid.where(id: "o2").joins(:texts).to_a }.to raise_error(ActiveRecord::StatementInvalid, /no per-row value/)
    end

    it "a has_one with a ranked scope reads one owner and refuses to preload two" do
      vector = query
      doc.has_one :nearest, -> { nearest_vector(vector, limit: 1) }, class_name: "RankedRow", primary_key: :tenant, foreign_key: :tenant

      expect(doc.find("e").nearest.id).to eq("b")
      expect(doc.where(id: "e").preload(:nearest).first.nearest.id).to eq("b")
      expect { doc.where(id: %w[e a]).preload(:nearest).to_a }.to raise_error(ArgumentError, /cannot preload 2 keys/)
    end

    # eager_load with a limit ends in unscope(:order). NodeDB refuses a join with
    # fts_search, so only nearest_vector runs here.
    it "computes a cache_key after eager_load" do
      conn.execute("UPDATE #{name} SET seen_at = '2026-01-02 03:04:05' WHERE id = 'a'")
      key = doc.nearest_vector(query, limit: 3).eager_load(:kids).cache_key(:seen_at)

      expect(key).to match(%r{\Aranked_rows/query-\h+-3-20260102030405})
    end

    # Rails before 8.1.4 raises on loaded records when only some have a timestamp.
    it "cache_version and cache_key give the size and the newest timestamp of its rows" do
      relations = searches.values.map(&:first).map { |search| ->(scope) { search.call(scope, limit: 3) } }
      relations << ->(scope) { scope.nearest_vector(query, limit: 3).eager_load(:kids) }
      expect_versions = lambda do |version, scope = doc.all|
        relations.each do |relation|
          expect(relation.call(scope).cache_version(:seen_at)).to eq(version)
          expect(relation.call(scope).cache_version("seen_at")).to eq(version)
          expect(relation.call(scope).load.cache_version(:seen_at)).to eq(version)
        end
      end

      doc.collection_cache_versioning = true
      expect_versions.call("3")
      conn.execute("UPDATE #{name} SET seen_at = '2025-01-02 03:04:05' WHERE id = 'a'")
      conn.execute("UPDATE #{name} SET seen_at = '2026-01-02 03:04:05.123456' WHERE id = 'b'")
      # Newer, and outside the limit.
      conn.execute("UPDATE #{name} SET seen_at = '2027-01-02 03:04:05' WHERE id = 'd'")
      expect_versions.call("3-20260102030405123456")
      # These records have no timestamp attribute.
      expect_versions.call("3-20260102030405123456", doc.select(:id))
      expect_versions.call("0", doc.where(id: "nothing"))
      expect_versions.call("0", doc.none)

      doc.collection_cache_versioning = false
      relations.each do |relation|
        expect(relation.call(doc.all).cache_key(:seen_at)).to match(%r{\Aranked_rows/query-\h+-3-20260102030405123456\z})
      end
    end

    it "computes a cache_version after includes with a condition on the joined table" do
      doc.collection_cache_versioning = true
      conn.execute("UPDATE #{name} SET seen_at = '2026-01-02 03:04:05' WHERE id = 'b'")
      relation = -> { doc.nearest_vector(query, limit: 3).includes(:kids).references(:kids).where(kid.arel_table[:doc_id].eq("b")) }

      expect(relation.call.map(&:id)).to eq(%w[b])
      expect(relation.call.cache_version(:seen_at)).to eq("1-20260102030405000000")
      expect(relation.call.load.cache_version(:seen_at)).to eq("1-20260102030405000000")
    end

    it "pick reads a raw column of the best row, with the limit of the search" do
      each_search do |_, search|
        picked = nil
        sql = sql_of do
          conn.unprepared_statement { picked = search.call(doc.all, limit: 3).pick(Arel.sql("upper(title)")) }
        end.last

        expect(picked).to eq("D")
        expect(sql).to include("LIMIT 3")
      end
    end

    it "async_count counts the rows it returns" do
      each_search do |_, search|
        relation = -> { search.call(doc.all, limit: 3) }

        expect([relation.call.async_count.value, relation.call.async_count(:mark).value]).to eq([3, 0])
      end
    end

    it "NodeDB refuses distinct for fts_search" do
      expect { doc.fts_search("solar").distinct.to_a }.to raise_error(ActiveRecord::StatementInvalid, /DISTINCT/)
    end

    context "a distinct load" do
      let(:things_name) { "test_articles_d#{suffix}" }
      let(:thing) do
        table = things_name
        kid_class = kid.name
        stub_const("RankedThing", Class.new(ActiveRecord::Base) do
          self.table_name = table
          self.primary_key = "id"
          include NodeDB::Vector
          include NodeDB::SparseVector

          vector_column :embedding, dim: 3
          sparse_vector_column :terms
          has_many :kids, class_name: kid_class, foreign_key: "doc_id"
        end)
      end
      let(:near) do
        {
          "nearest_vector" => ->(scope) { scope.nearest_vector([0.0, 0.0, 0.0], limit: 5) },
          "nearest_sparse" => ->(scope) { scope.nearest_sparse(:terms, {1 => 1.0}, limit: 5) }
        }
      end
      # The adapter raises for the equal rows of builds before `65122e5b6`,
      # released 0.7.2 included. Newer builds refuse the statement.
      let(:refusal) { /cannot load these distinct records|DISTINCT with \w+\(\) is not supported/ }
      # NodeDB applies DISTINCT on every build when a condition holds a subquery.
      let(:filtered) { ->(scope) { near["nearest_vector"].call(scope.where(id: thing.select(:id))) } }
      # Three keys have two topics.
      let(:topics) { -> { filtered.call(thing.all).reselect(:topic).distinct } }

      # "a" and "b" differ in the id only.
      before do
        conn.create_collection(things_name, engine: :document_strict, id: false) do |t|
          t.text :id, primary_key: true
          t.text :topic
          t.vector :embedding, dim: 3
          t.sparse_vector :terms
        end
        [["a", "x", 1.0, 3.0], ["b", "x", 1.0, 3.0], ["c", "y", 2.0, 1.0]].each do |id, topic, distance, weight|
          conn.execute("INSERT INTO #{things_name} (id, topic, embedding, terms) " \
            "VALUES ('#{id}', '#{topic}', ARRAY[#{distance}, 0.0, 0.0], '{1: #{weight}}')")
        end
      end

      after { conn.drop_collection(things_name, if_exists: true) }

      it "raises for duplicate rows, on each call" do
        near.each do |label, search|
          relation = search.call(thing.all).reselect(:topic).distinct

          [:to_a, :load, :first, :to_a].each do |call|
            expect { relation.public_send(call) }.to raise_error(refusal), "#{label} #{call}"
          end
          expect(relation).not_to be_loaded
          expect { search.call(thing.all).reselect(:topic).distinct.load_async.to_a }.to raise_error(refusal)
          expect { search.call(thing.select(:topic)).distinct.to_a }.to raise_error(refusal), label
        end
      end

      it "raises for duplicate rows, on each count" do
        near.each do |label, search|
          relation = -> { search.call(thing.all).reselect(:topic).distinct }
          counts = {
            "count" => -> { relation.call.count },
            "count(:all)" => -> { relation.call.count(:all) },
            "count(\"*\")" => -> { relation.call.count("*") },
            "size" => -> { relation.call.size },
            "many?" => -> { relation.call.many? },
            "one?" => -> { relation.call.one? },
            "calculate" => -> { relation.call.calculate(:count, :all) },
            "async_count" => -> { relation.call.async_count.value },
            "DISTINCT in the select list" => -> { search.call(thing.all).reselect("DISTINCT topic").count }
          }

          counts.each do |call, count|
            expect { count.call }.to raise_error(refusal), "#{label} #{call}"
          end
        end
      end

      it "counts the records it loads" do
        expect([topics.call.to_a.size, topics.call.count, topics.call.size, topics.call.async_count.value]).to eq([2, 2, 2, 2])
      end

      it "count does not load the relation, and sends no query once it is loaded" do
        relation = topics.call

        expect(relation.count).to eq(2)
        expect(relation).not_to be_loaded
        relation.load
        expect(sql_of { expect([relation.count, relation.size]).to eq([2, 2]) }).to be_empty
      end

      # The model gets its own pool, which an async executor must exist for.
      def with_async_queries
        executor = ActiveRecord.async_query_executor
        ActiveRecord.async_query_executor = :global_thread_pool
        thing.establish_connection(ActiveRecord::Base.connection_db_config.configuration_hash)
        ActiveRecord::Base.asynchronous_queries_tracker.start_session
        yield
      ensure
        ActiveRecord::Base.asynchronous_queries_tracker.finalize_session(true)
        thing.remove_connection
        ActiveRecord.async_query_executor = executor
      end

      it "raises after an asynchronous load_async" do
        with_async_queries do
          near.each do |label, search|
            relation = search.call(thing.all).reselect(:topic).distinct.load_async

            expect(relation).to be_scheduled, label
            expect { relation.to_a }.to raise_error(refusal), label
          end
        end
      end

      # NodeDB returns no equal rows here, so the example repeats them.
      it "raises for equal rows on each call after an asynchronous load_async" do
        with_async_queries do
          relation = topics.call
          relation.define_singleton_method(:instantiate_records) { |rows, &block| super(rows, &block) * 2 }
          relation.load_async

          expect(relation).to be_scheduled
          2.times { expect { relation.to_a }.to raise_error(ArgumentError, /cannot load these distinct records/) }
          expect(relation).not_to be_loaded
        end
      end

      it "is refused by NodeDB, with the primary key selected too", :needs_unreleased_server do
        near.each do |label, search|
          [search.call(thing.all).distinct, search.call(thing.all).reselect(:topic).distinct].each do |relation|
            [:to_a, :count, :ids, :exists?].each do |call|
              expect { relation.public_send(call) }
                .to raise_error(ActiveRecord::StatementInvalid, /wrap the search in a subquery/), "#{label} #{call}"
            end
          end
        end
      end

      # The kids of the shared setup belong to "b", "c" and "e".
      it "is applied by NodeDB with a join" do
        joined = thing.nearest_vector([0.0, 0.0, 0.0], limit: 5).joins(:kids)

        expect(joined.map(&:id)).to eq(%w[b b b c])
        expect(joined.distinct.map(&:id)).to eq(%w[b c])
        expect(joined.reselect(:topic).distinct.map { |hit| [hit.id, hit.topic] }).to eq([[nil, "x"], [nil, "y"]])

        # Now three keys have two topics.
        kid.create!(id: "k5", doc_id: "a")
        topics = -> { joined.reselect(:topic).distinct }
        expect(joined.distinct.ids).to match_array(%w[a b c])
        expect([topics.call.to_a.size, topics.call.count, topics.call.size]).to eq([2, 2, 2])
      end

      it "raises for DISTINCT in the select list" do
        relation = thing.nearest_vector([0.0, 0.0, 0.0], limit: 5).reselect("DISTINCT topic")

        expect { relation.to_a }.to raise_error(refusal)
      end

      # A NULL in a key column does not make two rows equal.
      it "keeps the rows of a composite primary key, and needs it in the select list" do
        conn.execute("INSERT INTO #{things_name} (id, embedding, terms) VALUES ('d', ARRAY[3.0, 0.0, 0.0], '{1: 0.5}')")
        composite = Class.new(thing) { self.primary_key = ["topic", "id"] }

        expect(filtered.call(composite.all).distinct.to_a.size).to eq(4)
        near.each do |label, search|
          expect { search.call(composite.all).reselect(:topic).distinct.to_a }.to raise_error(refusal), label
        end
      end

      it "keeps a distinct that NodeDB applies, after a subquery" do
        others = "#{things_name}_o"
        conn.create_collection(others, engine: :document_strict, id: false) do |t|
          t.text :id, primary_key: true
          t.text :topic
        end
        conn.execute("INSERT INTO #{others} (id, topic) VALUES ('1', 'x'), ('2', 'y')")
        other = Class.new(ActiveRecord::Base) do
          self.table_name = others
          self.primary_key = "id"
          def self.name = "RankedOther"
        end
        relation = thing.where(topic: other.select(:topic)).nearest_vector([0.0, 0.0, 0.0], limit: 5)

        expect(relation.reselect(:topic).distinct.map(&:topic)).to eq(%w[x y])
        expect(relation.reselect(:topic).distinct.count).to eq(2)
        expect(relation.reselect(:topic).distinct.size).to eq(2)
      ensure
        conn.drop_collection(others, if_exists: true)
      end

      it "loads an association with a built record" do
        search = filtered
        thing.has_many :peers, -> { search.call(self).distinct },
          class_name: "RankedThing", primary_key: :topic, foreign_key: :topic
        owner = thing.find("a")
        built = Array.new(2) { owner.peers.build }
        owner.peers.load

        expect(owner.peers.to_a).to include(*built)
        expect(owner.peers.map(&:id)).to contain_exactly("a", "b", nil, nil)
      end

      it "counts an association and keeps its built records" do
        search = filtered
        thing.has_many :peers, -> { search.call(self).distinct },
          class_name: "RankedThing", primary_key: :topic, foreign_key: :topic
        owner = thing.find("a")
        built = owner.peers.build

        expect([owner.peers.count, owner.peers.many?]).to eq([2, true])
        expect(owner.association(:peers).target).to eq([built])
        expect(owner.association(:peers)).not_to be_loaded
      end
    end

    it "preloads the associations of the records" do
      each_search do |_, search|
        hits = search.call(doc.all).includes(:kids).to_a

        expect(hits.first(3).map { |hit| [hit.id, hit.kids.size] }).to eq([["a", 0], ["b", 3], ["c", 1]])
      end
    end

    it "nearest_vector keeps the ids of its records through a join" do
      relation = -> { doc.nearest_vector(query, limit: 3) }
      loaded = ->(scope) { scope.map { |hit| [hit.id, hit.kids.size] } }

      expect(loaded.call(relation.call.eager_load(:kids))).to eq([["a", 0], ["b", 3], ["c", 1]])
      expect(loaded.call(relation.call.includes(:kids).references(:kids))).to eq([["a", 0], ["b", 3], ["c", 1]])
      expect(relation.call.eager_load(:kids).ids).to eq(%w[a b c])
      expect(relation.call.eager_load(:kids).count).to eq(3)
      expect(doc.nearest_vector(query, limit: 1).joins(:kids).map(&:id)).to eq(%w[b])
    end

    it "fts_search raises for a join, as NodeDB does" do
      relation = doc.fts_search("solar")

      [relation.joins(:kids), relation.eager_load(:kids), relation.includes(:kids).references(:kids)].each do |joined|
        expect { joined.to_a }.to raise_error(ActiveRecord::StatementInvalid, /no per-row value/)
      end
    end

    it "updates, deletes and destroys only the records it returns" do
      each_search do |label, search|
        left = -> { rows.map(&:first) - doc.ids }

        reseed
        expect(search.call(doc.all).limit(2).update_all(mark: "x")).to eq(2), label
        expect(doc.where(mark: "x").ids).to match_array(%w[a b])
        expect(search.call(doc.all).limit(1).update_all(mark: "y")).to eq(1)
        expect(doc.where(mark: "y").ids).to eq(%w[a])
        expect(search.call(doc.where(tenant: "t2"), limit: 2).delete_all).to eq(2)
        expect(left.call).to match_array(%w[a c])
        reseed
        expect(search.call(doc.all, limit: 2).destroy_all.map(&:id)).to eq(%w[a b])
        expect(left.call).to match_array(%w[a b])
      end
      reseed
      expect(doc.nearest_vector(query, limit: 2).eager_load(:kids).delete_all).to eq(2)
      expect(doc.ids).to match_array(%w[c d e n])
    end

    it "gives its rows as a subquery of one column" do
      each_search do |_, search|
        expect(doc.where(id: search.call(doc.all, limit: 2).reselect(:id)).ids).to match_array(%w[a b])
        expect { doc.where(id: search.call(doc.all).select(:id)).to_a }
          .to raise_error(ActiveRecord::StatementInvalid, /1 column/)
      end
    end

    it "keeps the select of the scope and adds the value" do
      each_search do |_, search, _, _, _, reader|
        record = search.call(doc.select(:body)).first

        expect(record.attributes.keys).to contain_exactly("id", "body", "nodedb_search_#{reader.to_s.split("_").last}")
          .or contain_exactly("body", "nodedb_search_#{reader.to_s.split("_").last}")
        expect(record.public_send(reader)).to be_a(Float)
      end
    end

    it "loads after a later select(:id), which repeats the id column" do
      each_search do |label, search, ids|
        expect(search.call(doc.all).select(:id).map(&:id)).to eq(ids), label
      end
    end

    it "a subclass finds only its own rows" do
      stub_const("RankedNews", Class.new(doc))
      conn.execute("UPDATE #{name} SET kind = 'RankedNews' WHERE id = 'c'")

      each_search do |_, search|
        expect(search.call(RankedNews).map(&:id)).to eq(%w[c])
      end
    end

    it "reads each value only from its own search" do
      text = doc.fts_search("solar").first
      near = doc.nearest_vector(query, limit: 1).first

      expect { text.search_distance }.to raise_error(ActiveModel::MissingAttributeError, /no search distance/)
      expect { near.search_score }.to raise_error(ActiveModel::MissingAttributeError, /no search score/)
      expect { doc.new.search_distance }.to raise_error(ActiveModel::MissingAttributeError)
    end

    it "leaves a search_distance column of the model alone" do
      conn.execute("ALTER TABLE #{name} ADD COLUMN search_distance TEXT")
      doc.reset_column_information
      conn.execute("UPDATE #{name} SET search_distance = 'mine' WHERE id = 'a'")

      hit = doc.nearest_vector(query, limit: 1).first
      expect([hit.search_distance, hit[:nodedb_search_distance].to_f]).to eq(["mine", 0.0])
    end

    it "fts_search searches the first column, or the column: it gets" do
      expect(doc.fts_search("solar").ids).to eq(%w[a b c d])
      expect(doc.fts_search("solar", column: :title).ids).to eq(%w[e])
      expect(doc.fts_search("solar", column: "title").first.search_score).to be > 0
      [:tenant, :"", "", "body title", 5].each do |column|
        expect { doc.fts_search("solar", column: column) }.to raise_error(ArgumentError, /not declared with fts_column/)
      end
    end

    it "fts_search fuzzy: true scores a misspelled term above 0" do
      expect(doc.fts_search("solr").to_a).to eq([])
      hits = doc.fts_search("solr", fuzzy: true).to_a

      expect(hits.map(&:id)).to eq(%w[a b c d])
      expect(hits.map(&:search_score)).to all(be > 0)
      expect(doc.fts_search("").to_a).to eq([])
    end

    it "fts_search on a schemaless collection selects the declared attributes" do
      other = "#{name}_f"
      conn.create_collection(other)
      conn.create_fulltext_index("#{other}_body", on: other, column: :body)
      conn.execute("INSERT INTO #{other} (id, body, extra) VALUES ('a', 'solar', 'x')")
      model = Class.new(ActiveRecord::Base) do
        self.table_name = other
        def self.name = "SchemalessFts"
        include NodeDB::FullTextSearch

        fts_column :body
        attribute :body, :string
      end

      hit = model.fts_search("solar").first
      expect(hit.attributes.keys).to contain_exactly("id", "body", "nodedb_search_score")
      expect([hit.id, hit.body]).to eq(%w[a solar])
    ensure
      conn.drop_collection(other, if_exists: true)
    end

    it "nearest_vector takes a declared column, a vector and a positive limit:" do
      expect(doc.nearest_vector(:embedding, query, limit: 1).ids).to eq(%w[a])
      expect(doc.nearest_vector("embedding", query, limit: 1).ids).to eq(%w[a])
      [:body, :"", "", 5].each do |column|
        expect { doc.nearest_vector(column, query, limit: 1) }.to raise_error(ArgumentError, /not declared with vector_column/)
      end
      [nil, [], ["x"], [Float::NAN, 0, 0], [1, nil, 0], :embedding].each do |bad|
        expect { doc.nearest_vector(bad, limit: 1) }.to raise_error(ArgumentError, /embedding/), bad.inspect
      end
      [nil, "1", 0, -1, 1.5].each do |limit|
        expect { doc.nearest_vector(query, limit: limit) }.to raise_error(ArgumentError, /limit:/)
      end
      expect { doc.nearest_vector([1, 0], limit: 1).to_a }.to raise_error(ActiveRecord::StatementInvalid, /dimension/)

      two = Class.new(doc) { vector_column :other, dim: 3 }
      expect { two.nearest_vector(query, limit: 1) }.to raise_error(ArgumentError, /column is required.*2 columns/)
    end

    # NodeDB 38d9d9f91 adds "n" to a search that filters by primary key only.
    it "nearest_vector neither returns nor deletes a row without a vector" do
      nearest = doc.nearest_vector(query, limit: 20)

      expect(nearest.where(id: "b").ids).to eq(%w[b])
      expect(doc.where(id: %w[b missing]).nearest_vector(query, limit: 20).ids).to eq(%w[b])
      expect(nearest.where(id: "missing").delete_all).to eq(0)
      expect(nearest.where(id: "b").delete_all).to eq(1)
      expect(doc.pluck(:id)).to match_array(%w[a c d e n])
      expect(nearest.delete_all).to eq(4)
      expect(doc.pluck(:id)).to eq(%w[n])
    end

    # NodeDB 38d9d9f91 and newer give the column a type over pgwire.
    it "reads a vector column of a raw result without a warning" do
      value = nil
      expect { value = conn.select_all("SELECT embedding FROM #{name} WHERE id = 'c'").cast_values.first }
        .not_to output.to_stderr

      expect(value.to_s.scan(/[\d.]+/).map(&:to_f)).to eq([0.5, 0.5, 0.0])
    end

    it "nearest_vector raises when its condition on the vector is removed" do
      nearest = doc.where(id: "b").nearest_vector(query, limit: 20)

      [nearest.unscope(:where), nearest.except(:where), nearest.only(:order, :limit), nearest.unscope(where: :embedding)].each do |relation|
        expect { relation.where(id: "b").delete_all }.to raise_error(ArgumentError, /needs its condition/)
        expect { relation.to_a }.to raise_error(ArgumentError, /needs its condition/)
      end
      expect(doc.count).to eq(6)
      expect(nearest.unscope(where: :id).ids).to eq(%w[a b c d e])
      expect(nearest.or(doc.where(id: "a").nearest_vector(query, limit: 20)).ids).to eq(%w[a b])
    end

    %w[kv columnar].each do |engine|
      it "nearest_vector on #{engine} leaves out a row without a vector" do
        other = "#{name}_#{engine}"
        conn.execute("CREATE COLLECTION #{other} (id TEXT PRIMARY KEY, embedding VECTOR(3)) WITH (engine='#{engine}')")
        conn.execute("INSERT INTO #{other} (id, embedding) VALUES ('a', ARRAY[1.0, 0.0, 0.0]), ('b', ARRAY[0.0, 1.0, 0.0])")
        conn.execute("INSERT INTO #{other} (id) VALUES ('n')")
        model = Class.new(ActiveRecord::Base) do
          self.table_name = other
          self.primary_key = "id"
          include NodeDB::Vector

          vector_column :embedding, dim: 3
        end

        expect(model.nearest_vector(query, limit: 5).ids).to eq(%w[a b])
        expect(model.where(id: "b").nearest_vector(query, limit: 5).ids).to eq(%w[b])
      ensure
        conn.drop_collection(other, if_exists: true)
      end
    end

    it "search_distance is nil for NaN" do
      record = doc.select("id, 'NaN' AS nodedb_search_distance").first

      expect(record.search_distance).to be_nil
    end

    it "nearest_vector finds the rows of the vector engine" do
      other = "#{name}_ve"
      conn.execute("CREATE COLLECTION #{other} (id TEXT PRIMARY KEY, embedding VECTOR(3), t TEXT) WITH (engine='vector', vector_field='embedding', dim=3)")
      conn.execute("INSERT INTO #{other} (id, embedding, t) VALUES ('a', ARRAY[1.0, 0.0, 0.0], 'x'), ('b', ARRAY[0.0, 1.0, 0.0], 'y')")
      model = Class.new(ActiveRecord::Base) do
        self.table_name = other
        def self.name = "VectorEngineNearest"
        include NodeDB::Vector

        vector_column :embedding, dim: 3
      end

      expect(model.nearest_vector(query, limit: 5).ids).to eq(%w[a b])
      expect(model.where(t: "y").nearest_vector(query, limit: 5).ids).to eq(%w[b])
      expect(model.search_vector(:embedding, query, filter: "id = 'b'").map { |row| row["id"] }).to eq(%w[b])
    ensure
      conn.drop_collection(other, if_exists: true)
    end

    it "nearest_vector uses the metric of the index, and L2 squared without one" do
      other = "#{name}_s"
      conn.create_collection(other)
      conn.execute("INSERT INTO #{other} (id, embedding) VALUES ('c', ARRAY[0.0, 0.5, 0.0]), ('b', ARRAY[1.0, 1.0, 0.0]), ('a', ARRAY[2.0, 0.0, 0.0])")
      conn.execute("INSERT INTO #{other} (id) VALUES ('n')")
      model = Class.new(ActiveRecord::Base) do
        self.table_name = other
        def self.name = "SchemalessNearest"
        include NodeDB::Vector

        vector_column :embedding, dim: 3
      end
      hits = -> { model.nearest_vector(query, limit: 10).map { |hit| [hit.id, hit.search_distance&.round(4)] } }

      plain = hits.call
      expect(plain.first(2)).to contain_exactly(["a", 1.0], ["b", 1.0])
      expect(plain.drop(2)).to eq([["c", 1.25]])
      conn.create_vector_index("#{other}_v", on: other, column: :embedding, metric: :cosine, dim: 3)
      expect(hits.call).to eq([["a", 0.0], ["b", 0.2929], ["c", 1.0]])

      conn.create_vector_index("#{name}_v", on: name, column: :embedding, metric: :cosine, dim: 3)
      strict = doc.nearest_vector(query, limit: 10).map { |hit| [hit.id, hit.search_distance.round(4)] }
      expect(strict.map(&:first)).to eq(%w[a b c d e])
      expect(strict.map(&:last)).to eq([0.0, 0.0061, 0.2929, 0.9005, 1.0])
    ensure
      conn.drop_collection(other, if_exists: true)
    end
  end

  context "over pgwire" do
    include_examples "ranked relations"
  end

  context "over native" do
    include_context "native transport"
    include_examples "ranked relations"
  end

  it "casts a vector column of a raw result to an Array", :needs_unreleased_server do
    raw = "raw_vec_#{SecureRandom.hex(4)}"
    conn = ActiveRecord::Base.connection
    conn.execute("CREATE COLLECTION #{raw} (id TEXT PRIMARY KEY, embedding VECTOR(3)) WITH (engine='document_strict')")
    conn.execute("INSERT INTO #{raw} (id, embedding) VALUES ('c', ARRAY[0.5, 0.5, 0.0])")

    expect(conn.select_all("SELECT embedding FROM #{raw}").cast_values).to eq([[0.5, 0.5, 0.0]])
  ensure
    conn.drop_collection(raw, if_exists: true)
  end

  it "refuses a row lock", :needs_unreleased_server do
    locked = "locked_#{SecureRandom.hex(4)}"
    conn = ActiveRecord::Base.connection
    conn.create_collection(locked)
    model = Class.new(ActiveRecord::Base) { self.table_name = locked }

    expect { model.lock.to_a }.to raise_error(ActiveRecord::StatementInvalid, /FOR UPDATE/)
  ensure
    conn.drop_collection(locked, if_exists: true)
  end

  it "nearest_vector keeps a key filter on a schemaless collection with a vector index" do
    indexed = "keyed_#{SecureRandom.hex(4)}"
    conn = ActiveRecord::Base.connection
    conn.create_collection(indexed)
    conn.create_vector_index("idx_#{indexed}", on: indexed, column: :embedding, metric: :l2, dim: 3)
    conn.execute("INSERT INTO #{indexed} (id, embedding) VALUES ('a', ARRAY[1.0, 0.0, 0.0]), ('b', ARRAY[0.0, 1.0, 0.0])")
    conn.execute("INSERT INTO #{indexed} (id, t) VALUES ('n', 'x')")
    model = Class.new(ActiveRecord::Base) do
      self.table_name = indexed
      include NodeDB::Vector

      vector_column :embedding, dim: 3
    end

    expect(model.where(id: "b").nearest_vector([1.0, 0.0, 0.0], limit: 5).ids).to eq(%w[b])
    expect(model.where(id: "b").nearest_vector([1.0, 0.0, 0.0], limit: 5).delete_all).to eq(1)
    expect(model.pluck(:id)).to match_array(%w[a n])
  ensure
    conn.drop_collection(indexed, if_exists: true)
  end
end
