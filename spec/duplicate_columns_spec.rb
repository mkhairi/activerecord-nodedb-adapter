require "spec_helper"
require "securerandom"
require_relative "support/ranked_search"

# A result with the columns of two rows gives a record the id of the other row.
# Builds before `65122e5b6`, released 0.7.2 included, return both sides for
# `"t".*` too when a collection joins itself.
RSpec.describe NodeDB::DuplicateColumns do
  shared_examples "a join of a collection to itself" do
    let(:conn) { ActiveRecord::Base.connection }
    let(:name) { "test_articles_#{SecureRandom.hex(4)}" }
    let(:node) { stub_const("DupNode", node_class(name)) }
    let(:seed) { [["a", nil, "ta"], ["b", "a", "tb"], ["c", "a", "tc"], ["d", "b", "td"]] }

    before do
      conn.execute("CREATE COLLECTION #{name} (id TEXT PRIMARY KEY, parent_id TEXT, title TEXT) WITH (engine='document_strict')")
      seed.each { |id, parent_id, title| node.create!(id:, parent_id:, title:) }
    end

    after { conn.drop_collection(name, if_exists: true) }

    def node_class(table)
      Class.new(ActiveRecord::Base) do
        self.table_name = table
        belongs_to :parent, class_name: "DupNode", optional: true
      end
    end

    def stored = conn.select_rows("SELECT id, parent_id, title FROM #{name}").sort

    # Older builds can return the other row on both sides, so equal values raise
    # too.
    it "raises for a load of both sides, and changes no row" do
      both = node.joins(:parent).select("*")
      {
        "find_by_sql" => -> { node.find_by_sql("SELECT a.*, b.* FROM #{name} a JOIN #{name} b ON b.id = a.parent_id") },
        "select" => -> { both.to_a },
        "first" => -> { both.first.update!(title: "x") },
        "find_each" => -> { both.find_each { |record| record.update!(title: "x") } },
        "destroy_all" => -> { both.destroy_all }
      }.each do |label, load|
        expect { load.call }.to raise_error(ArgumentError, /DupNode has the column "id" twice/), label
      end
      expect(stored).to eq(seed)
    end

    it "loads the rows of the child", :needs_unreleased_server do
      rows = ->(relation) { relation.map { |r| [r.id, r.parent_id, r.title] } }

      expect(rows.call(node.joins(:parent))).to match_array(seed.drop(1))
      expect(rows.call(node.joins("INNER JOIN #{name} p ON p.id = #{name}.parent_id"))).to match_array(seed.drop(1))
      expect(rows.call(node.left_joins(:parent))).to match_array(seed)
      expect(node.joins(:parent).select("#{name}.*, upper(#{name}.title) AS up").map { |r| [r.id, r["up"]] })
        .to match_array([%w[b TB], %w[c TC], %w[d TD]])
      node.create!(id: "s", parent_id: "s", title: "ts")
      expect(rows.call(node.joins(:parent).where(id: "s"))).to eq([%w[s s ts]])
    end

    it "writes to the child only", :needs_unreleased_server do
      node.joins(:parent).first.update!(title: "x")
      expect(stored).to eq([["a", nil, "ta"], %w[b a x], %w[c a tc], %w[d b td]])
      node.joins(:parent).find_each { |record| record.update!(title: "y") }
      expect(stored).to eq([["a", nil, "ta"], %w[b a y], %w[c a y], %w[d b y]])
      node.joins(:parent).destroy_all
      expect(stored).to eq([["a", nil, "ta"]])
    end

    it "preload gives each child and its parent" do
      expect(node.preload(:parent).map { |r| [r.id, r.parent&.id] }).to match_array(seed.map { |row| row.first(2) })
    end

    it "eager_load and columns by name give the ids of the child", :needs_unreleased_server do
      children = [%w[b a], %w[c a], %w[d b]]
      listed = stub_const("DupNode", node_class(name))
      listed.enumerate_columns_in_select_statements = true

      expect(node.eager_load(:parent).map { |r| [r.id, r.parent&.id] }).to match_array(seed.map { |row| row.first(2) })
      expect(node.joins(:parent).select(:id, :parent_id).map { |r| [r.id, r.parent_id] }).to match_array(children)
      expect(listed.joins(:parent).map { |r| [r.id, r.parent_id] }).to match_array(children)
    end

    it "preload gives a row that is its own parent" do
      conn.execute("DELETE FROM #{name}")
      node.create!(id: "s", parent_id: "s", title: "ts")

      expect(node.preload(:parent).map { |r| [r.id, r.parent.id] }).to eq([%w[s s]])
    end

    it "raises for a computed or joined column under the name of a real column" do
      ["*, upper(title) AS title", "*, 'x' AS title"].each do |columns|
        expect { node.select(columns).to_a }.to raise_error(ArgumentError, /"title" twice.*use another alias/)
      end
      expect(node.select("*, upper(title) AS up").find("a").up).to eq("TA")
    end

    it "bulk writes change only the rows that the join matches", :needs_unreleased_server do
      expect(node.joins(:parent).order(:id).limit(1).update_all(title: "x")).to eq(1)
      expect(stored).to eq([["a", nil, "ta"], %w[b a x], %w[c a tc], %w[d b td]])
      expect(node.joins(:parent).where(title: "td").delete_all).to eq(1)
      expect(stored.map(&:first)).to eq(%w[a b c])
      expect(node.joins(:parent).delete_all).to eq(2)
      expect(stored).to eq([["a", nil, "ta"]])
    end

    it "loads a join with another collection, distinct and an expression included", :needs_unreleased_server do
      other = "#{name}_o"
      conn.execute("CREATE COLLECTION #{other} (id TEXT PRIMARY KEY, title TEXT) WITH (engine='document_strict')")
      conn.execute("INSERT INTO #{other} (id, title) VALUES ('a', 'other')")
      joined = node.joins("INNER JOIN #{other} o ON o.id = #{name}.parent_id")

      expect(joined.map(&:id)).to match_array(%w[b c])
      expect(joined.distinct.map(&:id)).to match_array(%w[b c])
      expect(joined.select("#{name}.*, upper(#{name}.title) AS up").map { |r| [r.id, r["up"]] }).to match_array([%w[b TB], %w[c TC]])
    ensure
      conn.drop_collection(other, if_exists: true)
    end

    it "loads a schemaless collection, alone and in a join" do
      loose = "#{name}_l"
      conn.create_collection(loose)
      seed.each { |id, _, title| conn.execute("INSERT INTO #{loose} (id, extra) VALUES ('#{id}', '#{title}')") }
      model = Class.new(ActiveRecord::Base) do
        self.table_name = loose
        def self.name = "DupLoose"
      end

      expect(model.all.map { |r| [r.id, r[:extra]] }).to match_array(seed.map { |row| row.values_at(0, 2) })
      expect(model.joins("INNER JOIN #{name} n ON n.id = #{loose}.id").map { |r| [r.id, r[:extra]] })
        .to match_array(seed.map { |row| row.values_at(0, 2) })
    ensure
      conn.drop_collection(loose, if_exists: true)
    end

    # NodeDB gives such a join no duplicate columns.
    it "loads a self-join of a schemaless collection", :needs_unreleased_server do
      loose = "#{name}_l"
      conn.create_collection(loose)
      conn.execute("INSERT INTO #{loose} (id, extra) VALUES ('a', 'xa')")
      conn.execute("INSERT INTO #{loose} (id, parent_id, extra) VALUES ('b', 'a', 'xb')")
      model = Class.new(ActiveRecord::Base) do
        self.table_name = loose
        def self.name = "DupLoose"
      end

      expect(model.joins("INNER JOIN #{loose} p ON p.id = #{loose}.parent_id").map { |r| [r.id, r[:extra]] }).to eq([%w[b xb]])
    ensure
      conn.drop_collection(loose, if_exists: true)
    end
  end

  context "over pgwire", :integration do
    include_examples "a join of a collection to itself"
  end

  context "over native", :integration do
    include_context "native transport"
    include_examples "a join of a collection to itself"
  end

  # Needs no daemon.
  describe "the check" do
    let(:model) do
      Class.new(ActiveRecord::Base) do
        def self.name = "DupModel"
      end
    end

    def result(columns, *rows) = ActiveRecord::Result.new(columns, rows)

    it "raises for a repeated column list, and for one name with different values" do
      check = ->(*args) { described_class.check!(result(*args), model) }

      expect(check.call(%w[id title], ["a", "a"])).to be_nil
      expect(check.call(%w[id score id], ["a", 0.9, "a"], ["b", 0.5, "b"])).to be_nil
      [[%w[id id]], [%w[id title id title], %w[a x a x]], [%w[id title id title], %w[a x b y]]].each do |args|
        expect { check.call(*args) }.to raise_error(ArgumentError, /DupModel has the column "id" twice/)
      end
      expect { check.call(%w[id score id], ["a", 0.9, "a"], ["b", 0.5, nil]) }
        .to raise_error(ArgumentError, /DupModel has the column "id" twice/)
    end

    it "leaves a model on another adapter alone" do
      rows = result(%w[id id], [1, 2])
      allow(model).to receive_messages(attribute_types: {}, instantiate_instance_of: :record)

      allow(model).to receive(:adapter_class).and_return(ActiveRecord::ConnectionAdapters::PostgreSQLAdapter)
      expect(model._load_from_sql(rows)).to eq([:record])
      allow(model).to receive(:adapter_class).and_return(ActiveRecord::ConnectionAdapters::NodedbAdapter)
      expect { model._load_from_sql(rows) }.to raise_error(ArgumentError, /twice/)
    end
  end
end
