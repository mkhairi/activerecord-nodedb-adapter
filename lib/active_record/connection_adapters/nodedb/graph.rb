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
  module Graph
    extend ActiveSupport::Concern

    # libpq prints "could not interpret result from server: <TAG>" to fd 2
    # whenever NodeDB returns a non-standard command tag (INSERT EDGE,
    # DELETE EDGE, GRAPH TRAVERSE, etc.). The query itself succeeds. Filter these specific
    # lines without dropping any real warnings.
    LIBPQ_NOISE_RE = /\Acould not interpret result from server: (INSERT EDGE|DELETE EDGE|GRAPH [A-Z ]+)/

    class_methods do
      # The IN clause takes the bare collection name: NodeDB stores a
      # double-quoted identifier verbatim in the edge-store key, which
      # breaks scoped `SHOW GRAPH STATS '<name>'` lookups (bare and
      # single-quoted forms normalize correctly).
      def graph_insert_edge(from:, to:, type:, properties: {})
        sql = NodeDB::SQL::Graph.insert_edge(
          in_collection: table_name,
          from: connection.quote(from),
          to: connection.quote(to),
          type: connection.quote(type),
          properties_json: connection.quote(properties.to_json)
        )
        NodeDB::Graph.silence_libpq_noise { connection.execute(sql) }
      end

      # Returns an Array of node ID strings reachable from `from` within
      # `depth` hops. NodeDB v0.2.x emits a JSON object with `nodes`/`edges`
      # keys; older versions emitted a flat array of IDs. Both are handled.
      # The starting node (`from`) is filtered out.
      def graph_traverse(from:, depth: 1, direction: :both)
        sql = NodeDB::SQL::Graph.traverse(
          in_collection: table_name,
          from: connection.quote(from),
          depth: depth,
          direction: direction
        )
        raw = NodeDB::Graph.silence_libpq_noise { connection.select_all(sql) }
        # pgwire returns the result as JSON text, native as a decoded Hash.
        payload = raw.first&.fetch("result", nil) || "[]"
        payload = JSON.parse(payload) if payload.is_a?(String)

        ids =
          case payload
          when Array then payload
          when Hash then Array(payload["nodes"]).map { |n| n["id"] }.compact
          else []
          end

        ids - [from.to_s]
      end

      def graph_algo(algo, **options)
        sql = NodeDB::SQL::Graph.algo(table: table_name, algo: algo, **options)
        NodeDB::Graph.silence_libpq_noise { connection.select_all(sql) }
      end

      def graph_delete_edge(from:, to:, type:)
        sql = NodeDB::SQL::Graph.delete_edge(
          in_collection: table_name,
          from: connection.quote(from),
          to: connection.quote(to),
          type: connection.quote(type)
        )
        NodeDB::Graph.silence_libpq_noise { connection.execute(sql) }
      end

      # Persistent O(1) edge-store counters for this collection
      # (NodeDB v0.3.0+, `SHOW GRAPH STATS`). Returns an Array of Hash rows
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
        connection.graph_stats(
          collection: connection.quote(table_name),
          verbose: verbose,
          as_of: as_of
        )
      end
    end

    SILENCE_MUTEX = Mutex.new
    private_constant :SILENCE_MUTEX

    # Redirect fd 2 to a pipe, run the block, then re-emit any captured
    # lines that don't match LIBPQ_NOISE_RE. Real warnings still surface.
    # Serialized process-wide: libpq writes to fd 2 from C, so redirection
    # is global; the mutex stops concurrent calls clobbering each other,
    # and the drain thread keeps a chatty block from filling the pipe.
    # ponytail: global mutex; revisit if graph QPS matters
    def self.silence_libpq_noise
      SILENCE_MUTEX.synchronize do
        r, w = IO.pipe
        drained = +""
        drainer = Thread.new { drained << r.read }
        original = $stderr.dup
        $stderr.reopen(w)
        w.close
        begin
          yield
        ensure
          $stderr.reopen(original)
          original.close
          drainer.join
          r.close
          drained.each_line do |line|
            $stderr.write(line) unless LIBPQ_NOISE_RE.match?(line)
          end
        end
      end
    end
  end
end
