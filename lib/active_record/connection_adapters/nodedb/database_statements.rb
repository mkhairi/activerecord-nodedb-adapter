module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module DatabaseStatements
        # `^`, not `\A`: `execute_batch` joins statements with newlines.
        DDL = /^\s*(?:CREATE|ALTER|DROP|CONVERT)\b/i

        # NodeDB keeps a prepared statement's old column set after DDL and
        # raises no "cached plan must not change result type" error, so AR
        # never re-prepares it. Drop this connection's prepared statements
        # after every DDL statement it runs. `raw_execute` is the one path
        # under `execute`, `exec_query`, `select_all` and `execute_batch`.
        # Other pooled connections keep theirs until they reconnect.
        private def raw_execute(sql, ...)
          super.tap { clear_cache! if DDL.match?(sql) }
        end

        # Execute a NodeDB-dialect SQL statement and return the raw result.
        # Routes through the standard ActiveRecord execute path so logging,
        # query caching, and instrumentation all work normally.
        def execute_nodedb(sql, name = nil)
          execute(sql, name)
        end
      end
    end
  end
end
