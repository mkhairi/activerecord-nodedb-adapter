module ActiveRecord
  module ConnectionAdapters
    module Nodedb
      module DatabaseStatements
        DDL = /\A\s*(?:CREATE|ALTER|DROP)\b/i

        # NodeDB keeps a prepared statement's old column set after DDL and
        # raises no "cached plan must not change result type" error, so AR
        # never re-prepares it. Drop this connection's prepared statements
        # after every DDL statement it runs. Other pooled connections keep
        # theirs until they reconnect or reset_column_information runs on
        # them.
        def execute(sql, ...)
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
