require "spec_helper"
require "securerandom"

# The class methods of the concerns read or delete rows, so they must stay
# inside the scope they are called on.
RSpec.describe "row helpers on a scope", :integration do
  # SQL that an action sends, without schema reads.
  def sql_of
    log = []
    callback = lambda { |*, payload| log << payload[:sql] unless payload[:name] == "SCHEMA" }
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    log
  end

  def ids(rows) = rows.map { |row| row["id"] }

  # `column = value OR column = value` in three forms. Rails puts a string
  # condition in parentheses, but not an Arel.sql one that has values, and not
  # a bare Or node. `a.or(b)` returns a node that already has them.
  def or_scopes(model, *pairs)
    sql = pairs.map { |column, _| "#{column} = ?" }.join(" OR ")
    values = pairs.map(&:last)
    node = Arel::Nodes::Or.new(pairs.map { |column, value| model.arel_table[column].eq(value) })
    [model.where(sql, *values), model.where(Arel.sql(sql, *values)), model.where(node)]
  end

  shared_examples "scoped row helpers" do
    let(:conn) { ActiveRecord::Base.connection }
    let(:suffix) { SecureRandom.hex(4) }

    describe "fts_search and search_vector" do
      let(:name) { "test_posts_#{suffix}" }
      let(:query) { [1.0, 0.0, 0.0] }
      let(:post) { stub_const("ScopePost", model) }
      let(:model) do
        tname = name
        Class.new(ActiveRecord::Base) do
          self.table_name = tname
          self.primary_key = "id"
          include NodeDB::FullTextSearch
          include NodeDB::Vector

          fts_column :body
          vector_column :embedding, dim: 3
        end
      end
      # "a" is the nearest row, and it is outside the tenant.
      let(:tenant_post) do
        parent = post
        Class.new(parent) do
          self.table_name = parent.table_name
          self.inheritance_column = nil
          default_scope { where(tenant: "t2") }
        end
      end

      before do
        conn.create_fts(name, fulltext: [:body]) do |t|
          t.text :id, primary_key: true
          t.text :type
          t.text :tenant
          t.text :body
          t.vector :embedding, dim: 3
        end
        conn.execute(
          "INSERT INTO #{name} (id, type, tenant, body, embedding) VALUES " \
          "('a', 'ScopePost', 't1', 'solar power', ARRAY[1.0, 0.0, 0.0]), " \
          "('b', 'ScopeNews', 't2', 'solar panel', ARRAY[0.9, 0.1, 0.0]), " \
          "('c', 'ScopePost', 't2', 'solar wind', ARRAY[0.0, 1.0, 0.0]), " \
          "('d', 'ScopePost', 't2', 'gardening', ARRAY[0.0, 0.0, 1.0])"
        )
      end

      after { conn.drop_collection(name, if_exists: true) }

      it "fts_search returns only the rows of a where" do
        expect(post.where(tenant: "t2").fts_search("solar").ids).to contain_exactly("b", "c")
        expect(post.where(tenant: "t1").or(post.where(id: "c")).fts_search("solar").ids).to contain_exactly("a", "c")
        expect(post.where(tenant: "t2").fts_search("solar", limit: 1).size).to eq(1)
      end

      it "fts_search applies a default_scope and none, and unscoped removes the scope" do
        expect(tenant_post.fts_search("solar").ids).to contain_exactly("b", "c")
        expect(post.none.fts_search("solar").to_a).to eq([])
        expect(tenant_post.unscoped { tenant_post.fts_search("solar") }.ids).to contain_exactly("a", "b", "c")
        expect(post.fts_search("solar").ids).to contain_exactly("a", "b", "c")
      end

      it "fts_search raises for an order of the scope" do
        expect { post.where(tenant: "t2").order(id: :desc).fts_search("solar") }
          .to raise_error(ArgumentError, /cannot apply the order of the scope/)
      end

      it "search_vector returns only the rows of a where, nearest first" do
        hits = post.where(tenant: "t2").search_vector(:embedding, query, limit: 2)

        expect(ids(hits)).to eq(%w[b c])
        expect(hits).to all(match("id" => a_kind_of(String), "surrogate" => a_kind_of(Integer).or(be_nil), "distance" => a_kind_of(Float)))
      end

      it "search_vector applies a default_scope and none, and unscoped removes the scope" do
        expect(ids(tenant_post.search_vector(:embedding, query, limit: 1))).to eq(["b"])
        expect(post.none.search_vector(:embedding, query)).to eq([])
        expect(ids(tenant_post.unscoped { tenant_post.search_vector(:embedding, query, limit: 1) })).to eq(["a"])
        expect(ids(post.search_vector(:embedding, query, limit: 1))).to eq(["a"])
      end

      it "search_vector joins filter: to the scope with AND" do
        hits = post.where(tenant: "t2").search_vector(:embedding, query, filter: "id = 'a' OR id = 'c'")
        expect(ids(hits)).to eq(["c"])
        expect(post.search_vector(:embedding, query, filter: "id = 'c'").first["surrogate"]).to be_a(Integer).or(be_nil)
      end

      it "keeps a literal OR in the scope apart from the search and from filter:" do
        or_scopes(post, [:id, "a"], [:tenant, "t2"]).each do |scope|
          expect(scope.fts_search("wind").ids).to eq(["c"])
          expect(ids(scope.search_vector(:embedding, query, filter: "id = 'c'"))).to eq(["c"])
          expect(ids(scope.search_vector(:embedding, query, filter: "id = 'b' OR id = 'c'"))).to eq(%w[b c])
        end
      end

      it "ignores a select in the scope" do
        scope = post.where(tenant: "t2").select(:body)

        expect(ids(scope.search_vector(:embedding, query, limit: 1))).to eq(["b"])
        expect(ids(post.select(:body).search_vector(:embedding, query, limit: 1))).to eq(["a"])
      end

      it "search_vector rejects a filter that ends in a comment, or an empty one" do
        ["id <> 'zz' --", ""].each do |filter|
          [post, post.where(tenant: "t2")].each do |scope|
            expect { scope.search_vector(:embedding, query, limit: 1, filter: filter) }
              .to raise_error(ActiveRecord::StatementInvalid)
          end
        end
      end

      it "search_vector checks the embedding on a scope" do
        [[nil, 0, 0], ["x", 0, 0], [Float::NAN, 0, 0], []].each do |bad|
          expect { post.where(tenant: "t2").search_vector(:embedding, bad) }.to raise_error(ArgumentError, /embedding/)
        end
      end

      it "search_vector ignores the order of the scope" do
        expect(ids(post.where(tenant: "t2").order(id: :desc).search_vector(:embedding, query, limit: 2))).to eq(%w[b c])
      end

      it "search_vector sends SEARCH only without conditions" do
        search = "SEARCH \"#{name}\" USING VECTOR(embedding, ARRAY[1.0, 0.0, 0.0], 3)"

        expect(sql_of { post.search_vector(:embedding, query, limit: 3) }).to eq([search])
        expect(sql_of { post.order(:id).search_vector(:embedding, query, limit: 3) }).to eq([search])
        expect(sql_of { post.where(tenant: "t2").search_vector(:embedding, query) }).to match([/\ASELECT .* WHERE /])
      end

      it "an STI subclass finds only its own rows" do
        news = stub_const("ScopeNews", Class.new(post))

        expect(news.fts_search("solar").map(&:id)).to eq(["b"])
        expect(ids(news.search_vector(:embedding, query))).to eq(["b"])
        expect(news.where(tenant: "t1").fts_search("solar").to_a).to eq([])
      end
    end

    describe "as_of, versions and history" do
      let(:name) { "bt_spec_#{suffix}" }
      let(:order) do
        tname = name
        Class.new(ActiveRecord::Base) do
          self.table_name = tname
          self.primary_key = "id"
          include NodeDB::Bitemporal
        end
      end
      let(:open_order) do
        parent = order
        Class.new(parent) do
          self.table_name = parent.table_name
          default_scope { where(status: "open") }
        end
      end

      def trail(rows) = rows.map { |row| row.values_at("id", "status") }

      before do
        conn.create_collection(name, engine: :document_strict, bitemporal: true, id: false) do |t|
          t.text :id, primary_key: true
          t.text :status
        end
        conn.execute("INSERT INTO #{name} (id, status) VALUES ('o1', 'open'), ('o2', 'paid')")
        conn.execute("UPDATE #{name} SET status = 'paid' WHERE id = 'o1'")
      end

      after { conn.drop_collection(name, if_exists: true) }

      it "as_of returns only the rows of the scope" do
        created = order.history("o1").first["_ts_system"].to_i

        expect(trail(order.where(status: "open").as_of(created))).to eq([%w[o1 open]])
        expect(trail(open_order.as_of(created))).to eq([%w[o1 open]])
        expect(open_order.as_of(Time.now + 60)).to eq([])
        expect(order.none.as_of(Time.now + 60)).to eq([])
        expect(trail(order.as_of(Time.now + 60))).to contain_exactly(%w[o1 paid], %w[o2 paid])
      end

      it "as_of keeps the order of the scope" do
        expect(ids(order.order(id: :desc).as_of(Time.now + 60))).to eq(%w[o2 o1])
      end

      it "versions returns only the versions that match the scope" do
        expect(trail(order.where(status: "open").versions)).to eq([%w[o1 open]])
        expect(trail(open_order.versions)).to eq([%w[o1 open]])
        expect(order.none.versions).to eq([])
        expect(trail(order.versions)).to contain_exactly(%w[o1 open], %w[o1 paid], %w[o2 paid])
      end

      it "as_of, versions and history keep a literal OR in the scope apart" do
        or_scopes(order, [:status, "open"], [:id, "o2"]).each do |conditions|
          scope = conditions.select(:status)

          expect(scope.as_of(Time.now + 60).map(&:attributes)).to eq([{"id" => nil, "status" => "paid"}])
          expect(trail(conditions.as_of(Time.now + 60))).to eq([%w[o2 paid]])
          expect(trail(scope.versions)).to contain_exactly(%w[o1 open], %w[o2 paid])
          expect(trail(scope.history("o1"))).to eq([%w[o1 open]])
          expect(trail(scope.history("o2"))).to eq([%w[o2 paid]])
        end
      end

      it "versions stays oldest first on an ordered scope" do
        times = order.order(status: :desc).versions.map { |row| row["_ts_system"].to_i }
        expect(times).to eq(times.sort)
      end

      it "history returns only the versions that match the scope" do
        expect(trail(order.where(status: "open").history("o1"))).to eq([%w[o1 open]])
        expect(order.where(status: "open").history("o2")).to eq([])
        expect(trail(open_order.history("o1"))).to eq([%w[o1 open]])
        expect(order.none.history("o1")).to eq([])
        expect(trail(order.history("o1"))).to eq([%w[o1 open], %w[o1 paid]])
      end
    end

    describe "the kv helpers" do
      let(:name) { "test_kv_#{suffix}" }
      let(:session) do
        tname = name
        Class.new(ActiveRecord::Base) do
          self.table_name = tname
          self.primary_key = "key"
          include NodeDB::KV
        end
      end
      let(:tenant_session) do
        parent = session
        Class.new(parent) do
          self.table_name = parent.table_name
          default_scope { where(tenant: "t1").order(:value) }
        end
      end
      # Each of these scopes excludes "b".
      let(:scopes) { [session.where(tenant: "t1"), tenant_session, session.none] }

      def stored = conn.select_rows("SELECT key, value FROM #{name}").sort

      before do
        conn.execute("CREATE COLLECTION #{name} (key TEXT PRIMARY KEY, value TEXT, tenant TEXT) WITH (engine='kv')")
        conn.execute("INSERT INTO #{name} (key, value, tenant) VALUES ('a', '1', 't1'), ('b', '2', 't2')")
      end

      after { conn.drop_collection(name, if_exists: true) }

      it "kv_get and kv_exists? do not see a key outside the scope" do
        expect(scopes.map { |s| s.kv_get("b") }).to eq([nil, nil, nil])
        expect(scopes.map { |s| s.kv_exists?("b") }).to eq([false, false, false])
        expect(scopes.map { |s| s.kv_get("a") }).to eq(["1", "1", nil])
        expect(scopes.map { |s| s.kv_exists?("a") }).to eq([true, true, false])
        expect([session.kv_get("b"), session.kv_exists?("b")]).to eq(["2", true])
      end

      it "kv_delete does not delete a key outside the scope" do
        expect(scopes.map { |s| s.kv_delete("b") }).to eq([0, 0, 0])
        expect(stored).to eq([%w[a 1], %w[b 2]])
      end

      it "keeps a literal OR in the scope apart from the key and ignores a select" do
        or_scopes(session, [:tenant, "t1"], [:tenant, "t3"]).each do |conditions|
          scope = conditions.select(:tenant)

          expect([scope.kv_get("b"), scope.kv_exists?("b"), scope.kv_delete("b")]).to eq([nil, false, 0])
          expect([scope.kv_get("a"), scope.kv_exists?("a")]).to eq(["1", true])
        end
        expect(stored).to eq([%w[a 1], %w[b 2]])
      end

      it "kv_delete returns the number of rows it deleted" do
        expect(tenant_session.kv_delete("a")).to eq(1)
        expect([session.kv_delete("b"), session.kv_delete("b")]).to eq([1, 0])
        expect(stored).to eq([])
      end

      it "kv_delete rejects a list of keys" do
        expect { session.kv_delete(%w[a b]) }.to raise_error(TypeError)
        expect(stored).to eq([%w[a 1], %w[b 2]])
      end

      it "kv_set raises on a scope with conditions and writes nothing" do
        scopes.each do |scope|
          sql = sql_of do
            expect { scope.kv_set("b", "stolen") }.to raise_error(ArgumentError, /kv_set.*unscoped.*create!/)
          end
          expect(sql).to eq([])
        end
        expect(stored).to eq([%w[a 1], %w[b 2]])
      end

      it "kv_set writes without conditions" do
        expect(session.kv_set("b", "3")).to eq("3")
        tenant_session.unscoped { tenant_session.kv_set("a", "4") }
        expect(stored).to eq([%w[a 4], %w[b 3]])
      end
    end
  end

  context "over pgwire" do
    before(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

    include_examples "scoped row helpers"

    describe "a scope that a helper cannot apply" do
      let(:name) { "test_kv_#{suffix}" }
      let(:suffix) { SecureRandom.hex(4) }
      let(:conn) { ActiveRecord::Base.connection }
      let(:model) do
        tname = name
        Class.new(ActiveRecord::Base) do
          self.table_name = tname
          self.primary_key = "key"
          include NodeDB::FullTextSearch
          include NodeDB::Vector
          include NodeDB::Bitemporal
          include NodeDB::KV

          fts_column :value
          belongs_to :owner, class_name: "Object"
        end
      end

      before { conn.create_collection(name, engine: :kv) }
      after { conn.drop_collection(name, if_exists: true) }

      calls = {
        fts_search: ->(s) { s.fts_search("x") },
        search_vector: ->(s) { s.search_vector(:v, [1.0]) },
        as_of: ->(s) { s.as_of(1) },
        versions: ->(s) { s.versions },
        history: ->(s) { s.history("a") },
        kv_get: ->(s) { s.kv_get("a") },
        kv_exists?: ->(s) { s.kv_exists?("a") },
        kv_delete: ->(s) { s.kv_delete("a") },
        kv_set: ->(s) { s.kv_set("a", "1") }
      }
      clauses = {
        "limit" => ->(m) { m.limit(1) },
        "offset" => ->(m) { m.offset(1) },
        "join" => ->(m) { m.joins("CROSS JOIN other") },
        "left join" => ->(m) { m.left_outer_joins(:owner) },
        "eager load" => ->(m) { m.eager_load(:owner) },
        "includes with references" => ->(m) { m.includes(:owner).references(:owner) },
        "group" => ->(m) { m.group(:value) },
        "having" => ->(m) { m.having("count(*) > 1") },
        "distinct" => ->(m) { m.distinct },
        "custom from" => ->(m) { m.from("other") },
        "lock" => ->(m) { m.lock },
        "CTE" => ->(m) { m.with(other: m.where(key: "a")) }
      }

      calls.each do |helper, call|
        it "#{helper} raises before it sends SQL" do
          clauses.each do |clause, build|
            scope = build.call(model)
            named = {"left join" => "join", "eager load" => "includes with references"}.fetch(clause, clause)
            sql = sql_of do
              expect { call.call(scope) }.to raise_error(ArgumentError, /\A#{Regexp.escape(helper.to_s)} .*#{named}/), clause
            end
            expect(sql).to eq([])
          end
        end
      end

      it "names the limit: argument where there is one" do
        expect { model.limit(1).fts_search("x") }.to raise_error(ArgumentError, /limit: argument/)
        expect { model.limit(1).search_vector(:v, [1.0]) }.to raise_error(ArgumentError, /limit: argument/)
        expect { model.limit(1).kv_get("a") }.to raise_error(ArgumentError) { |e| expect(e.message).not_to include("limit:") }
      end
    end
  end

  context "over native" do
    before(:all) do
      next unless NODEDB_AVAILABLE

      NodedbHelper.connect!
      config = ActiveRecord::Base.connection_db_config.configuration_hash
      ActiveRecord::Base.establish_connection(config.merge(transport: "native", port: NodedbHelper::NATIVE_PORT))
    end

    after(:all) { NodedbHelper.connect! if NODEDB_AVAILABLE }

    include_examples "scoped row helpers"
  end
end
