require "spec_helper"
require "securerandom"
require_relative "support/ranked_search"

# NodeDB returns NULL in the renamed columns of a join when each sort key is a
# column that the select list does not hold under its own name.
RSpec.describe "a join with an order" do
  shared_examples "keeps the values" do
    let(:conn) { ActiveRecord::Base.connection }
    let(:customers) { "test_adapter_c_#{SecureRandom.hex(4)}" }
    let(:orders) { "test_adapter_o_#{SecureRandom.hex(4)}" }
    let(:customer) { stub_const("JoinedCustomer", customer_class(customers)) }
    let(:order) { stub_const("JoinedOrder", order_class(orders)) }

    before do
      conn.execute("CREATE COLLECTION #{customers} (id TEXT PRIMARY KEY, name TEXT) WITH (engine='document_strict')")
      conn.execute("CREATE COLLECTION #{orders} (id TEXT PRIMARY KEY, customer_id TEXT, total BIGINT) WITH (engine='document_strict')")
      order
      [%w[c1 ann], %w[c2 bob], %w[c3 cid]].each { |id, name| customer.create!(id:, name:) }
      [["o1", "c1", 10], ["o2", "c2", 20], ["o3", "c1", 30]].each { |id, customer_id, total| order.create!(id:, customer_id:, total:) }
    end

    after { [orders, customers].each { |name| conn.drop_collection(name, if_exists: true) } }

    def customer_class(table)
      Class.new(ActiveRecord::Base) do
        self.table_name = table
        has_many :orders, class_name: "JoinedOrder", foreign_key: :customer_id
      end
    end

    def order_class(table)
      Class.new(ActiveRecord::Base) do
        self.table_name = table
        belongs_to :customer, class_name: "JoinedCustomer"
      end
    end

    def tree(relation) = relation.map { |c| [c.id, c.name, c.orders.map { |o| [o.id, o.total] }.sort] }

    let(:ann) { ["c1", "ann", [["o1", 10], ["o3", 30]]] }
    let(:bob) { ["c2", "bob", [["o2", 20]]] }
    let(:cid) { ["c3", "cid", []] }

    it "eager_load returns the records and their associations", :aggregate_failures do
      eager = customer.eager_load(:orders)

      expect(tree(eager.order(:id))).to eq([ann, bob, cid])
      expect(tree(eager.order(id: :desc))).to eq([cid, bob, ann])
      expect(tree(eager.order("#{customers}.name DESC"))).to eq([cid, bob, ann])
      expect(tree(eager.order("name"))).to eq([ann, bob, cid])
      expect(tree(eager.where(id: %w[c1 c2]).order("#{orders}.total DESC"))).to eq([ann, bob])
      expect(tree(eager.order(id: :desc).limit(2))).to eq([cid, bob])
      expect(tree(eager.where(id: %w[c1 c2]).order("#{orders}.total ASC").limit(2))).to eq([ann, bob])
      expect(tree([eager.first, eager.last])).to eq([ann, cid])
      expect(tree(customer.includes(:orders).where(orders => {total: 20..}).order(:id))).to eq([["c1", "ann", [["o3", 30]]], bob])
      expect(order.eager_load(:customer).order(total: :desc).map { |o| [o.id, o.customer.name] })
        .to eq([%w[o3 ann], %w[o2 bob], %w[o1 ann]])
    end

    it "a joined column keeps its value under an alias" do
      named = order.joins(:customer).select(:id, "#{customers}.name AS customer_name")

      expect(named.order(total: :desc).map { |o| [o.id, o.customer_name] }).to eq([%w[o3 ann], %w[o2 bob], %w[o1 ann]])
    end

    it "a query with binds returns its rows each time it runs" do
      query = order.joins(:customer).order(:total)

      [[10, "o1", "ann"], [20, "o2", "bob"], [30, "o3", "ann"]].each do |total, id, name|
        expect(query.where(total: total..).limit(1).pluck("#{orders}.id AS o", "#{customers}.name AS n")).to eq([[id, name]])
      end
    end
  end

  context "over pgwire", :integration do
    include_examples "keeps the values"
  end

  context "over native", :integration do
    include_context "native transport"
    include_examples "keeps the values"
  end

  # Needs no daemon.
  describe "the SQL" do
    let(:visitor) { ActiveRecord::ConnectionAdapters::Nodedb::ArelVisitor.new(ActiveRecord::ConnectionAdapters::NodedbAdapter.allocate) }
    let(:table) { Arel::Table.new(:orders) }
    let(:joined) { table.project(table[:id]).join(Arel::Table.new(:customers)).on(table[:customer_id].eq(Arel::Table.new(:customers)[:id])) }

    def sql(query) = visitor.compile(query.ast)

    it "gets a constant sort key on a join with an order only" do
      query = joined.order(table[:id])

      2.times { expect(sql(query)).to end_with(%(ORDER BY "orders"."id", NULL)) }
      expect(sql(joined.clone.tap { |q| q.ast.orders.clear })).not_to include("NULL")
      expect(sql(table.project(table[:id]).order(table[:id]))).not_to include("NULL")
    end

    it "stays preparable and retryable" do
      collector = Arel::Collectors::SQLString.new
      collector.preparable = collector.retryable = true
      visitor.compile(joined.order(table[:id]).ast, collector)

      expect([collector.preparable, collector.retryable]).to eq([true, true])
    end

    it "comes from the visitor of the adapter" do
      adapter = ActiveRecord::ConnectionAdapters::NodedbAdapter.allocate

      expect(adapter.send(:arel_visitor)).to be_a(ActiveRecord::ConnectionAdapters::Nodedb::ArelVisitor)
    end

    it "gets no key with DISTINCT or GROUP BY" do
      expect(sql(joined.order(table[:id]).distinct)).not_to include("NULL")
      expect(sql(joined.order(table[:id]).group(table[:id]))).not_to include("NULL")
    end
  end
end
