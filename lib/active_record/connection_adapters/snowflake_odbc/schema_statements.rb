# frozen_string_literal: true

# DATA_TYPE_CODES references ODBC constants at load time
require "odbc"

module ActiveRecord
  module ConnectionAdapters # :nodoc:
    module SnowflakeOdbc
      module SchemaStatements # :nodoc:
        # ODBC constants missing from Christian Werner's Ruby ODBC driver
        SQL_NO_NULLS = 0
        SQL_NULLABLE = 1
        SQL_NULLABLE_UNKNOWN = 2

        def data_sources
          tables | views
        end

        # Returns a Hash of mappings from the abstract data types to the native
        # database types. See TableDefinition#column for details on the recognized
        # abstract data types.
        def native_database_types
          @native_database_types ||= ::SnowflakeOdbcAdapter::ColumnMetadata.new(self).native_database_types
        end

        # Returns an array of table names, for database tables visible on the
        # current connection.
        def tables(_name = nil)
          query = if !_name
            <<~SQL
              SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM information_schema.tables
            SQL
          else
            <<~SQL
              SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM information_schema.tables WHERE TABLE_NAME = #{quote_table_name(_name)}
            SQL
          end
          stmt   = @raw_connection.prepare(query)
          result = stmt.execute.fetch_all || []
          stmt&.drop
          result = ::SnowflakeOdbcAdapter::Snowflake.table_filter(result, @raw_connection)
          result.each_with_object([]) do |row, table_names|
            table_names << format_case(row[2])
          end
        end

        # Returns an array of view names, for database views visible on the
        # current connection.
        def views(_name = nil)
          query = if !_name
            <<~SQL
              SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM information_schema.tables
            SQL
          else
            <<~SQL
              SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, TABLE_TYPE FROM information_schema.tables WHERE TABLE_NAME = #{quote_table_name(_name)}
            SQL
          end
          stmt   = @raw_connection.prepare(query)
          result = stmt.execute.fetch_all || []
          stmt&.drop
          result = ::SnowflakeOdbcAdapter::Snowflake.view_filter(result, @raw_connection)
          result.each_with_object([]) do |row, table_names|
            table_names << format_case(row[2])
          end
        end

        # Checks to see if the table +table_name+ exists on the database.
        #
        #   table_exists?(:developers)
        #
        def table_exists?(table_name)
          query = <<~SQL
            SELECT TABLE_NAME FROM information_schema.tables WHERE TABLE_NAME = #{quote_string_literal(native_case(table_name.to_s))}
          SQL
          stmt   = @raw_connection.prepare(query)
          result = stmt.execute.fetch_all || []
          stmt&.drop
          result.size.positive?
        end

        # ruby-odbc's fetch raises "negative string size (or size too big)"
        # when the driver returns a non-empty REMARKS field (column comments),
        # so build the SQLColumns row layout from information_schema instead
        # of the ODBC catalog API.
        def column_definitions(table_name)
          query = <<~SQL
            SELECT TABLE_CATALOG, TABLE_SCHEMA, TABLE_NAME, COLUMN_NAME, DATA_TYPE,
                   CHARACTER_MAXIMUM_LENGTH, NUMERIC_PRECISION, NUMERIC_SCALE,
                   IS_NULLABLE, COLUMN_DEFAULT
            FROM information_schema.columns
            WHERE TABLE_NAME = #{quote_string_literal(native_case(table_name.to_s))}
            ORDER BY ORDINAL_POSITION
          SQL
          stmt   = @raw_connection.prepare(query)
          result = stmt.execute.fetch_all || []
          stmt&.drop
          result = result.map { |row| sql_columns_row(row) }
          # Column can return some technical columns
          ::SnowflakeOdbcAdapter::Snowflake.column_filters(result)
        end

        def new_column_from_field(table_name, field, _definitions)
          col_name = field[3]
          SnowflakeOdbc::Column.new(
            format_case(col_name), # SQLColumns: COLUMN_NAME,
            field[12], # SQLColumns: COLUMN_DEF,
            sql_type_metadata(field),
            nullability(field[17], field[10])
          )
        end

        def primary_key(table_name)
          stmt   = @raw_connection.primary_keys(native_case(table_name.to_s))
          result = stmt.fetch_all || []
          stmt&.drop
          result[0] && format_case(result[0][3])
        end

        def rename_table(table_name, new_name, **options)
          validate_table_length!(new_name) unless options[:_uses_legacy_table_name]
          clear_cache!
          schema_cache.clear_data_source_cache!(table_name.to_s)
          schema_cache.clear_data_source_cache!(new_name.to_s)
          execute "ALTER TABLE #{quote_table_name(table_name)} RENAME TO #{quote_table_name(new_name)}"
        end

        # Renames a column in a table.
        def rename_column(table_name, column_name, new_column_name) # :nodoc:
          clear_cache!
          execute("ALTER TABLE #{quote_table_name(table_name)} #{rename_column_sql(table_name, column_name,
                                                                                   new_column_name)}")
        end

        private

        # ODBC SQLColumns DATA_TYPE codes per information_schema.columns DATA_TYPE
        DATA_TYPE_CODES = {
          "NUMBER"        => ODBC::SQL_DECIMAL,
          "FLOAT"         => ODBC::SQL_DOUBLE,
          "TEXT"          => ODBC::SQL_VARCHAR,
          "BINARY"        => ODBC::SQL_BINARY,
          "BOOLEAN"       => ODBC::SQL_BIT,
          "DATE"          => ODBC::SQL_TYPE_DATE,
          "TIME"          => ODBC::SQL_TYPE_TIME,
          "TIMESTAMP_NTZ" => ODBC::SQL_TIMESTAMP,
          "TIMESTAMP_LTZ" => ODBC::SQL_TIMESTAMP,
          "TIMESTAMP_TZ"  => ODBC::SQL_TIMESTAMP
        }.freeze

        # information_schema DATA_TYPE values whose SQLColumns TYPE_NAME
        # differs (sql_type_metadata matches on the driver's names)
        TYPE_NAMES = { "OBJECT" => "STRUCT" }.freeze

        # Rebuild a row in the ODBC SQLColumns positional layout from an
        # information_schema.columns row, so new_column_from_field and
        # sql_type_metadata keep reading fields by index.
        def sql_columns_row(row)
          catalog, schema, table, column, data_type, char_len, num_prec, num_scale, is_nullable, default = row
          [
            catalog,                                             # 0  TABLE_CAT
            schema,                                              # 1  TABLE_SCHEM
            table,                                               # 2  TABLE_NAME
            column,                                              # 3  COLUMN_NAME
            DATA_TYPE_CODES.fetch(data_type, ODBC::SQL_VARCHAR), # 4  DATA_TYPE
            TYPE_NAMES.fetch(data_type, data_type),              # 5  TYPE_NAME
            (char_len || num_prec)&.to_i,                        # 6  COLUMN_SIZE
            nil,                                                 # 7  BUFFER_LENGTH
            num_scale&.to_i,                                     # 8  DECIMAL_DIGITS
            nil,                                                 # 9  NUM_PREC_RADIX
            is_nullable == "YES" ? SQL_NULLABLE : SQL_NO_NULLS,  # 10 NULLABLE
            nil,                                                 # 11 REMARKS
            default.to_s,                                        # 12 COLUMN_DEF
            nil,                                                 # 13 SQL_DATA_TYPE
            nil,                                                 # 14 SQL_DATETIME_SUB
            nil,                                                 # 15 CHAR_OCTET_LENGTH
            nil,                                                 # 16 ORDINAL_POSITION
            is_nullable                                          # 17 IS_NULLABLE
          ]
        end

        def quote_string_literal(value)
          "'#{value.gsub("'", "''")}'"
        end

        def sql_type_metadata(col)
          col_scale       = col[8]  # SQLColumns: DECIMAL_DIGITS
          col_sql_type    = col[4]  # SQLColumns: DATA_TYPE
          col_limit       = col[6]  # SQLColumns: COLUMN_SIZE
          args = { sql_type: col_sql_type, type: col_sql_type, limit: col_limit }
          col_native_type = col[5]  # SQLColumns: TYPE_NAME
          args[:sql_type] = ::SnowflakeOdbcAdapter::Snowflake.type_mapper(col)
          args[:sql_type] = "boolean" if col_native_type == "BOOLEAN"
          args[:sql_type] = "json" if %w[VARIANT JSON STRUCT].include?(col_native_type)
          args[:sql_type] = "date" if col_native_type == "DATE"
          if [ ODBC::SQL_DECIMAL, ODBC::SQL_NUMERIC ].include?(col_sql_type)
            args[:scale]     = col_scale || 0
            args[:precision] = col_limit
          end
          ActiveRecord::ConnectionAdapters::SqlTypeMetadata.new(**args)
        end

        def native_case(identifier)
          if ::SnowflakeOdbcAdapter::Metadata.instance.upcase_identifiers?
            identifier =~ /[A-Z]/ ? identifier : identifier.upcase
          else
            identifier
          end
        end

        # Assume column is nullable if nullable == SQL_NULLABLE_UNKNOWN
        def nullability(is_nullable, nullable)
          not_nullable = !is_nullable || !nullable.to_s.match("NO").nil?
          !(not_nullable || nullable == SQL_NO_NULLS)
        end
      end
    end
  end
end
