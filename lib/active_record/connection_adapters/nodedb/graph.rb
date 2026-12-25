module NodeDB
  # Include in an ActiveRecord model backed by a NodeDB document collection
  # that also acts as a graph (nodes + edges share the collection).
  #
  #   class SocialNode < ApplicationRecord
  #     include NodeDB::Graph
  #   end
  #
  #   SocialNode.graph_insert_edge(from: "alice", to: "bob", type: "knows", properties: { since: 2020 })
  #   SocialNode.graph_traverse(from: "alice", depth: 2)
  #   SocialNode.graph_algo(:pagerank, damping: 0.85, iterations: 20)
  #
  # The graph_* helpers work on the nodes and edges of the whole collection.
  # They ignore the scope they are called on, also a `default_scope`.
  module Graph
    extend ActiveSupport::Concern

    # libpq prints "could not interpret result from server: <TAG>" to fd 2
    # whenever NodeDB returns a non-standard command tag (INSERT EDGE,
    # DELETE EDGE, GRAPH TRAVERSE, etc.). The query itself succeeds. Filter these specific
    # lines without dropping any real warnings.
    LIBPQ_NOISE_RE = /\Acould not interpret result from server: (INSERT EDGE|DELETE EDGE|GRAPH [A-Z ]+)/

    class_methods do
      # The IN clause gets the bare collection name. A double-quoted name
      # reaches the same edge store. `SHOW GRAPH STATS` differs: it takes
      # only a single-quoted name.
      #
      # A nil or blank `from` or `to` raises ArgumentError. So does a `type`
      # that is not a non-blank String or Symbol. A BigDecimal or Rational
      # `weight` property goes out as a Float, and raises ArgumentError when
      # that Float is not finite.
      def graph_insert_edge(from:, to:, type:, properties: {})
        graph_name!(:from, from)
        graph_name!(:to, to)
        graph_type!(type)
        properties = graph_properties(properties)
        with_connection do |conn|
          sql = NodeDB::SQL::Graph.insert_edge(
            in_collection: table_name,
            from: conn.quote(from),
            to: conn.quote(to),
            type: conn.quote(type),
            properties_json: conn.quote(properties.to_json)
          )
          NodeDB::Graph.silence_libpq_noise { conn.execute(sql) }
        end
      end

      # Returns an Array of node ID strings reachable from `from` within
      # `depth` hops. NodeDB emits a JSON object with `nodes`/`edges` keys.
      # The starting node (`from`) is filtered out.
      def graph_traverse(from:, depth: 1, direction: :both)
        graph_name!(:from, from)
        unless depth.is_a?(Integer) && !depth.negative?
          raise ArgumentError, "depth: must be a non-negative Integer, got #{depth.inspect}"
        end

        raw = with_connection do |conn|
          sql = NodeDB::SQL::Graph.traverse(
            in_collection: table_name,
            from: conn.quote(from),
            depth: depth,
            direction: direction
          )
          NodeDB::Graph.silence_libpq_noise { conn.select_all(sql) }
        end
        # pgwire returns the result as JSON text, native as a decoded Hash.
        payload = raw.first.fetch("result")
        payload = JSON.parse(payload) if payload.is_a?(String)

        payload["nodes"].map { |n| n["id"] } - [from.to_s]
      end

      def graph_algo(algo, **options)
        sql = NodeDB::SQL::Graph.algo(table: table_name, algo: algo, **options)
        with_connection do |conn|
          NodeDB::Graph.silence_libpq_noise { conn.select_all(sql) }
        end
      end

      def graph_delete_edge(from:, to:, type:)
        graph_name!(:from, from)
        graph_name!(:to, to)
        graph_type!(type)
        with_connection do |conn|
          sql = NodeDB::SQL::Graph.delete_edge(
            in_collection: table_name,
            from: conn.quote(from),
            to: conn.quote(to),
            type: conn.quote(type)
          )
          NodeDB::Graph.silence_libpq_noise { conn.execute(sql) }
        end
      end

      # Persistent O(1) edge-store counters for this collection
      # (`SHOW GRAPH STATS`). Returns an Array of Hash rows
      # scoped to this model's `table_name`.
      #
      # The compact form (`verbose: false`, default) yields one row with
      # columns `collection`, `node_count`, `edge_count`,
      # `distinct_label_count`, and `labels` (a JSON-encoded array of
      # `{label, count}`). The verbose form yields one row per label
      # with columns `collection`, `label`, `edge_count`.
      # `as_of` is a millisecond timestamp.
      #
      #   SocialNode.graph_stats
      #   SocialNode.graph_stats(verbose: true)
      #   SocialNode.graph_stats(as_of: 1.hour.ago.to_i * 1000)
      def graph_stats(verbose: false, as_of: nil)
        with_connection do |conn|
          conn.graph_stats(
            collection: conn.quote(table_name),
            verbose: verbose,
            as_of: as_of
          )
        end
      end

      private

      # NodeDB reads the quoted form of nil, `NULL`, as a name.
      def graph_name!(argument, value)
        raise ArgumentError, "#{argument}: must not be nil or blank" if value.blank? || value.to_s.blank?
      end

      def graph_type!(type)
        return if (type.is_a?(String) || type.is_a?(Symbol)) && !type.to_s.blank?

        raise ArgumentError, "type: must be a non-blank String or Symbol, got #{type.inspect}"
      end

      # A BigDecimal and a Rational encode as JSON text, and NodeDB reads a
      # text weight as 1.0.
      def graph_properties(properties)
        return properties unless properties.is_a?(Hash)

        properties.to_h do |key, value|
          next [key, value] if key.to_s != "weight" || !(value.is_a?(BigDecimal) || value.is_a?(Rational))

          number = value.to_f
          raise ArgumentError, "weight must be finite, got #{value.inspect}" unless number.finite?

          [key, number]
        end
      end
    end

    SILENCE_MUTEX = Mutex.new
    private_constant :SILENCE_MUTEX

    # Redirect fd 2 to a pipe, run the block, then re-emit any captured
    # lines that don't match LIBPQ_NOISE_RE. Real warnings still surface.
    # STDERR is fd 2. $stderr can be a StringIO, which cannot reopen on a pipe.
    # Surviving lines go to $stderr, also when $stderr is not fd 2. That
    # includes fd 2 output of other threads and child processes in the block.
    # Serialized process-wide: libpq writes to fd 2 from C, so redirection
    # is global; the mutex stops concurrent calls clobbering each other,
    # and the drain thread keeps a chatty block from filling the pipe.
    # ponytail: global mutex; revisit if graph QPS matters
    # rubocop:disable Style/GlobalStdStream
    def self.silence_libpq_noise
      SILENCE_MUTEX.synchronize do
        r, w = IO.pipe
        drained = +""
        drainer = Thread.new { drained << r.read }
        original = STDERR.dup
        STDERR.reopen(w)
        w.close
        begin
          yield
        ensure
          STDERR.reopen(original)
          original.close
          drainer.join
          r.close
          drained.each_line do |line|
            $stderr.write(line) unless LIBPQ_NOISE_RE.match?(line)
          end
        end
      end
    end
    # rubocop:enable Style/GlobalStdStream
  end
end
