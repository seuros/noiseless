# frozen_string_literal: true

require "concurrent/map"

module Noiseless
  # Case-insensitive text matching on an existing ActiveRecord relation, compiled
  # to the same SQL the PostgreSQL adapter uses for match queries.
  #
  #   Noiseless::TextMatch.apply(Company.where(owner: user), "miauwer", folded: %w[name countries.name])
  #   Noiseless::TextMatch.apply(Variant.all, "TC-2041", folded: :name, contains: %i[sku gtin])
  #
  # - contains: substring, ignoring case. For identifiers and codes.
  # - folded:   substring, ignoring case and accents. For names in a filter.
  # - fuzzy:    folded, plus pg_trgm similarity for misspellings. For ranked search.
  #
  # A row matches when any listed field does.
  # Fields are column names, or "table.column" / "schema.table.column" for joined tables
  # (checked against the schema).
  # Columns are cast to text, so the matching trigram indexes are
  # `gin ((column::text) gin_trgm_ops)` for contains and
  # `gin (noiseless_unaccent(column::text) gin_trgm_ops)` for folded and fuzzy.
  # `unaccent()` is not immutable and cannot be indexed; when the database defines
  # UNACCENT_FUNCTION_SQL, folded and fuzzy call that wrapper instead.
  module TextMatch
    UNACCENT_FUNCTION = "noiseless_unaccent"

    UNACCENT_FUNCTION_SQL = <<~SQL
      CREATE OR REPLACE FUNCTION noiseless_unaccent(text) RETURNS text
        LANGUAGE sql IMMUTABLE PARALLEL SAFE STRICT
        RETURN unaccent('unaccent'::regdictionary, $1);
    SQL

    Capabilities = Data.define(:trgm, :unaccent, :unaccent_function)

    @capabilities = Concurrent::Map.new

    class << self
      def apply(relation, query, **fields)
        sql, *binds = condition(relation, query, **fields)
        sql ? relation.where(sql, *binds) : relation
      end

      # [sql, *binds] for one OR-joined condition over the fields; [] for a blank query.
      def condition(relation, query, contains: [], folded: [], fuzzy: [])
        fields = { contains:, folded:, fuzzy: }.flat_map { |mode, names| Array(names).map { [it, mode] } }
        raise ArgumentError, "text match needs at least one field" if fields.empty?

        columns = fields.map { |field, mode| [column_sql(relation, field.to_s), mode] }
        query = query.to_s.strip
        return [] if query.empty?

        connection = relation.connection
        pattern = "%#{escape_like(query)}%"
        clauses, binds = columns.map { |column, mode| clause(connection, column, query, pattern, mode) }.transpose

        [clauses.join(" OR "), *binds.flatten(1)]
      end

      def escape_like(value)
        value.to_s.gsub(/[%_\\]/) { "\\#{it}" }
      end

      def capabilities(connection)
        @capabilities.compute_if_absent(connection.pool.db_config) { detect(connection) }
      end

      def reset_capabilities!
        @capabilities.clear
      end

      private

      def clause(connection, column, query, pattern, mode)
        return ["#{column} ILIKE ?", [pattern]] if mode == :contains

        caps = capabilities(connection)
        normalize = unaccent_sql(caps)
        target = normalize.call(column)
        like = "#{target} ILIKE #{normalize.call('?')}"
        return ["(#{like})", [pattern]] unless mode == :fuzzy && caps.trgm

        ["(#{target} % #{normalize.call('?')} OR #{like})", [query, pattern]]
      end

      def unaccent_sql(caps)
        if caps.unaccent_function then ->(sql) { "#{UNACCENT_FUNCTION}(#{sql})" }
        elsif caps.unaccent then ->(sql) { "unaccent(#{sql})" }
        else ->(sql) { sql }
        end
      end

      # Bare fields stay unqualified, resolved by PostgreSQL like hand-written SQL
      # (against the relation's table or whatever it joins); "table.column" fields
      # are checked against the schema.
      def column_sql(relation, field)
        connection = relation.connection
        return "#{connection.quote_column_name(field)}::text" unless field.include?(".")

        table, _, column = field.rpartition(".")
        schema_cache = connection.schema_cache
        unless schema_cache.data_source_exists?(table) && schema_cache.columns_hash(table).key?(column)
          raise ArgumentError, "unknown column #{table}.#{column}"
        end

        "#{connection.quote_table_name(table)}.#{connection.quote_column_name(column)}::text"
      end

      def detect(connection)
        row = connection.select_one(<<~SQL.squish)
          SELECT
            EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_trgm') AS trgm,
            EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'unaccent') AS unaccent,
            to_regprocedure('#{UNACCENT_FUNCTION}(text)') IS NOT NULL AS unaccent_function
        SQL

        Capabilities.new(trgm: row["trgm"], unaccent: row["unaccent"], unaccent_function: row["unaccent_function"])
      end
    end
  end
end
