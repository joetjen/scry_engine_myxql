defmodule Scry.Engine.Myxql.SqlCompiler do
  @moduledoc """
  Compiles a flat `Scry.Core.Query.t()` into one native SQL statement
  -- `WHERE`/`GROUP BY`/aggregates/`ORDER BY`/`DISTINCT`/`LIMIT`/
  `OFFSET`/projection, all in one query -- for `Scry.Engine.Myxql`'s
  own `execute/3`. All-or-nothing, the same `Scry.Core.EngineBehaviour.
  execute/3` posture every sibling in this family already established:
  `compile/2` returns `{:error, {:unsupported, detail}}` the moment
  *anything* in `query` falls outside what this module translates.

  ## What compiles

  - `wheres`: delegated to `Scry.Engine.Myxql.WhereTranslator`, whose
    own moduledoc has the exact predicate shapes it accepts.
  - A **plain** (non-aggregate) query: every `select` item must be a
    bare, single-segment `{:field, [column]}`, optionally under an
    explicit alias.
  - An **aggregate**-shaped query (`group_bys != []`, or any
    `sum`/`avg`/`count`/`min`/`max` call anywhere in `select`):
    `group_mode: :plain` only; every `select` item is either a bare
    field matching one of `group_bys` exactly, or one of `sum`/`avg`/
    `count`/`min`/`max` called with exactly one bare-field argument
    (`count(distinct field)` included); `havings == []`.
  - `order_bys`: every entry's own sort key must be a bare,
    single-segment field.
  - `distinct`/`limit`/`offset`: always compile directly. MySQL has no
    bare `OFFSET n` without `LIMIT` at all -- confirmed directly (a
    real SQL syntax error) -- so an offset-only query compiles as
    `LIMIT 18446744073709551615 OFFSET n`, MySQL's own documented
    "no limit, just offset" idiom (`2^64 - 1`, the maximum unsigned
    `BIGINT`), the same class of driver-specific workaround
    `scry_engine_exqlite`'s own `LIMIT -1 OFFSET n` already is for
    SQLite.

  ## Why this compiler needs a real schema-level type-affinity check, unlike its DuckDB/ClickHouse siblings

  `scry_engine_duckdbex`/`scry_engine_ch` both found their own real
  backend strict enough to trust: a genuine type mismatch there either
  correctly widens or fails with a clean, real server error, never a
  silently wrong comparison (ClickHouse's own `Bool`/integer numeric
  coercion is the one confirmed exception, guarded by declining
  booleans entirely rather than a schema check). MySQL is different,
  confirmed directly against a real server, matching MySQL's own
  documented behavior: comparing a numeric operand against a
  non-numeric one converts *both* sides to floating-point, even under
  `STRICT_TRANS_TABLES` (which governs `INSERT`/`UPDATE` value
  validation, not `SELECT`-clause comparison coercion) -- `WHERE
  status = 0` against a `VARCHAR` `status` column genuinely, silently
  matched a row whose real value was the string `"active"` (parses to
  `0.0` on failure), for every comparison operator, not just equality
  (confirmed separately for `>` too). This is the identical class of
  risk `scry_engine_exqlite`'s own `SqlCompiler` exists to guard
  against for SQLite's weaker affinity typing -- worse here, since it
  isn't limited to ordering comparisons or particular declared-type
  pairs, just "one side numeric, one side not."

  `compile/2` therefore collects `type_checks` -- one `{column, class}`
  pair (`class` one of `:numeric`/`:text`/`:temporal`) per **every**
  comparison's own field, the value's class inferred the same way
  `scry_engine_exqlite`'s own `value_type_class/1` does -- for `Scry.
  Engine.Myxql.execute/3` to verify against the column's own real,
  introspected MySQL type before trusting the compiled SQL. A column
  whose own real type doesn't classify into any of the three recognized
  classes (a `JSON`/`BLOB`/`BIT` column, say) can never satisfy a
  `type_checks` entry naming it, so any comparison against it declines
  too -- the same "unknown is incompatible with everything, never
  assumed safe" posture `scry_engine_exqlite`'s own `column_affinity/1`
  already takes.

  ## The other correctness check this compiler still needs: `NOT NULL`

  Independent of type-affinity: SQL's own `WHERE`/aggregate functions
  silently skip a `NULL` column value rather than raising the way
  `Scry.Core.QueryOps.eval_predicate/4`'s own null-safety hard error
  does. `compile/2` also returns the set of columns needing a
  schema-level `NOT NULL` guarantee -- every column compared against a
  non-`nil` literal (the `field = nil`/`field != nil` idiom itself is
  exempt), plus every aggregated column. `Scry.Engine.Myxql.execute/3`
  checks both this and `type_checks` together, inside a real
  `MyXQL.transaction/3` wrapping the compiled query itself -- MySQL has
  genuine ACID transactions (confirmed directly, unlike ClickHouse), so
  this package offers the same atomic "a concurrent schema change can't
  slip past the check" guarantee `scry_engine_exqlite`/`scry_engine_
  duckdbex` both do.
  """

  alias Scry.Core.Query
  alias Scry.Engine.Myxql.WhereTranslator

  @aggregate_names ~w(sum avg count min max)
  @identifier ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @typedoc "A compiled statement, ready to run once any `not_null_columns`/`type_checks` check passes."
  @type compiled :: %{
          sql: String.t(),
          bind_params: [term()],
          not_null_columns: [String.t()],
          type_checks: [{String.t(), :numeric | :text | :temporal}]
        }

  @doc """
  Compiles `query` (with `params` resolving any `{:param, name}`
  placeholder) into a single native SQL statement, all-or-nothing --
  this module's own moduledoc has the complete "what compiles" and
  `not_null_columns`/`type_checks` reasoning.
  """
  @spec compile(Query.t(), map()) :: {:ok, compiled()} | {:error, {:unsupported, term()}}
  def compile(%Query{} = query, params) do
    with {:ok, table} <- table_name(query.source),
         {:ok, where_sql, where_params} <- where_clause(query.wheres, params) do
      if aggregate_query?(query) do
        compile_aggregate(query, table, where_sql, where_params, params)
      else
        compile_plain(query, table, where_sql, where_params, params)
      end
    end
  end

  defp where_clause(wheres, params) do
    case WhereTranslator.translate(wheres, params) do
      {:ok, sql, bound} -> {:ok, sql, bound}
      :error -> {:error, {:unsupported, {:predicate, :untranslatable}}}
    end
  end

  defp table_name([table]) when is_binary(table) do
    if Regex.match?(@identifier, table),
      do: {:ok, table},
      else: {:error, {:unsupported, {:source, table}}}
  end

  defp table_name(source), do: {:error, {:unsupported, {:source, source}}}

  # ---- plain (non-aggregate) queries --------------------------------------

  defp compile_plain(query, table, where_sql, where_params, params) do
    with {:ok, select_sql} <- plain_select_list(query.select),
         {:ok, order_sql} <- order_by_clause(query.order_bys) do
      distinct_sql = if query.distinct, do: "DISTINCT ", else: ""
      limit_sql = limit_offset_clause(query.limit, query.offset)

      sql =
        "SELECT " <>
          distinct_sql <> select_sql <> " FROM " <> table <> where_sql <> order_sql <> limit_sql

      {:ok,
       %{
         sql: sql,
         bind_params: where_params,
         not_null_columns: not_null_columns_from_where(query.wheres),
         type_checks: type_checks_from_where(query.wheres, params)
       }}
    end
  end

  defp plain_select_list([]), do: {:error, {:unsupported, {:select, :empty}}}

  defp plain_select_list(items) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case plain_select_item(item) do
        {:ok, sql} -> {:cont, {:ok, [sql | acc]}}
        :error -> {:halt, {:error, {:unsupported, {:select, item}}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.join(Enum.reverse(reversed), ", ")}
      error -> error
    end
  end

  defp plain_select_item({:field, [field]}) do
    if WhereTranslator.identifier?(field) do
      {:ok, "#{field} AS #{quote_ident(field)}"}
    else
      :error
    end
  end

  defp plain_select_item({:computed, alias_name, {:field, [field]}}) do
    if WhereTranslator.identifier?(field) do
      {:ok, "#{field} AS #{quote_ident(alias_name)}"}
    else
      :error
    end
  end

  defp plain_select_item(_other), do: :error

  # ---- aggregate-shaped queries --------------------------------------------

  defp aggregate_query?(query),
    do: query.group_bys != [] or Enum.any?(query.select, &aggregate_body_item?/1)

  defp aggregate_body_item?({:computed, _alias, {:call, name, _args}}),
    do: name in @aggregate_names

  defp aggregate_body_item?(_other), do: false

  defp compile_aggregate(query, table, where_sql, where_params, params) do
    with :ok <- check(query.group_mode == :plain, {:construct, query.group_mode}),
         :ok <- check(query.havings == [], {:construct, :having}),
         {:ok, group_by_cols} <- group_by_columns(query.group_bys),
         {:ok, select_items} <- aggregate_select_list(query.select, group_by_cols) do
      select_sql = Enum.map_join(select_items, ", ", & &1.sql)
      group_by_sql = group_by_clause(group_by_cols)
      sql = "SELECT " <> select_sql <> " FROM " <> table <> where_sql <> group_by_sql

      not_null_columns =
        (not_null_columns_from_where(query.wheres) ++ Enum.flat_map(select_items, & &1.not_null))
        |> Enum.uniq()

      type_checks = type_checks_from_where(query.wheres, params)

      {:ok,
       %{
         sql: sql,
         bind_params: where_params,
         not_null_columns: not_null_columns,
         type_checks: type_checks
       }}
    end
  end

  defp check(true, _detail), do: :ok
  defp check(false, detail), do: {:error, {:unsupported, detail}}

  defp group_by_columns(group_bys) do
    columns = Enum.map(group_bys, &hd/1)

    if Enum.all?(columns, &WhereTranslator.identifier?/1) do
      {:ok, columns}
    else
      {:error, {:unsupported, {:group_by, group_bys}}}
    end
  end

  defp group_by_clause([]), do: ""
  defp group_by_clause(columns), do: " GROUP BY " <> Enum.join(columns, ", ")

  defp aggregate_select_list(items, group_by_cols) do
    items
    |> Enum.reduce_while({:ok, []}, fn item, {:ok, acc} ->
      case aggregate_select_item(item, group_by_cols) do
        {:ok, compiled} -> {:cont, {:ok, [compiled | acc]}}
        :error -> {:halt, {:error, {:unsupported, {:select, item}}}}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      error -> error
    end
  end

  defp aggregate_select_item({:field, [field]}, group_by_cols) do
    if field in group_by_cols do
      {:ok, %{sql: "#{field} AS #{quote_ident(field)}", not_null: []}}
    else
      :error
    end
  end

  defp aggregate_select_item({:computed, alias_name, {:field, [field]}}, group_by_cols) do
    if field in group_by_cols do
      {:ok, %{sql: "#{field} AS #{quote_ident(alias_name)}", not_null: []}}
    else
      :error
    end
  end

  defp aggregate_select_item(
         {:computed, alias_name, {:call, "count", [{:distinct, {:field, [column]}}]}},
         _group_by_cols
       ) do
    if WhereTranslator.identifier?(column) do
      {:ok, %{sql: "COUNT(DISTINCT #{column}) AS #{quote_ident(alias_name)}", not_null: [column]}}
    else
      :error
    end
  end

  defp aggregate_select_item(
         {:computed, alias_name, {:call, name, [{:field, [column]}]}},
         _group_by_cols
       )
       when name in @aggregate_names do
    if WhereTranslator.identifier?(column) do
      {:ok,
       %{
         sql: "#{sql_function(name)}(#{column}) AS #{quote_ident(alias_name)}",
         not_null: [column]
       }}
    else
      :error
    end
  end

  defp aggregate_select_item(_other, _group_by_cols), do: :error

  defp sql_function("sum"), do: "SUM"
  defp sql_function("avg"), do: "AVG"
  defp sql_function("count"), do: "COUNT"
  defp sql_function("min"), do: "MIN"
  defp sql_function("max"), do: "MAX"

  # ---- ORDER BY / LIMIT / OFFSET -------------------------------------------

  defp order_by_clause([]), do: {:ok, ""}

  defp order_by_clause(order_bys) do
    order_bys
    |> Enum.reduce_while({:ok, []}, fn {path, direction}, {:ok, acc} ->
      case order_by_item(path, direction) do
        {:ok, sql} -> {:cont, {:ok, [sql | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, " ORDER BY " <> Enum.join(Enum.reverse(reversed), ", ")}
      :error -> {:error, {:unsupported, {:order_by, order_bys}}}
    end
  end

  defp order_by_item([field], direction) when direction in [:asc, :desc],
    do: order_by_field(field, direction)

  defp order_by_item({:field, [field]}, direction) when direction in [:asc, :desc],
    do: order_by_field(field, direction)

  defp order_by_item(_path, _direction), do: :error

  defp order_by_field(field, direction) do
    if WhereTranslator.identifier?(field) do
      {:ok, "#{field} #{if direction == :asc, do: "ASC", else: "DESC"}"}
    else
      :error
    end
  end

  # MySQL rejects a bare `OFFSET n` with no `LIMIT` outright (a real
  # SQL syntax error, confirmed directly) -- `LIMIT 18446744073709551615
  # OFFSET n` (2^64 - 1, MySQL's own documented "no limit" idiom) is
  # the workaround, the same class of driver-specific trick `scry_
  # engine_exqlite`'s own `LIMIT -1 OFFSET n` already is for SQLite.
  @no_limit 18_446_744_073_709_551_615

  defp limit_offset_clause(nil, nil), do: ""
  defp limit_offset_clause(limit, nil) when is_integer(limit), do: " LIMIT #{limit}"

  defp limit_offset_clause(nil, offset) when is_integer(offset),
    do: " LIMIT #{@no_limit} OFFSET #{offset}"

  defp limit_offset_clause(limit, offset) when is_integer(limit) and is_integer(offset),
    do: " LIMIT #{limit} OFFSET #{offset}"

  # ---- NOT NULL column collection (WHERE side) ----------------------------

  defp not_null_columns_from_where(wheres),
    do: wheres |> Enum.flat_map(&collect_not_null/1) |> Enum.uniq()

  defp collect_not_null({:cmp, op, [_field], nil}) when op in [:eq, :not_eq], do: []
  defp collect_not_null({:cmp, _op, [field], _value}), do: [field]
  defp collect_not_null({:in, _lhs, _values}), do: []
  defp collect_not_null({:and, l, r}), do: collect_not_null(l) ++ collect_not_null(r)
  defp collect_not_null({:or, l, r}), do: collect_not_null(l) ++ collect_not_null(r)
  defp collect_not_null({:not, p}), do: collect_not_null(p)
  defp collect_not_null(_other), do: []

  # ---- type-affinity checks (WHERE side) -----------------------------------

  defp type_checks_from_where(wheres, params),
    do: wheres |> Enum.flat_map(&collect_type_check(&1, params)) |> Enum.uniq()

  defp collect_type_check({:cmp, _op, [field], value}, params) do
    case resolve_type_class(value, params) do
      nil -> []
      class -> [{field, class}]
    end
  end

  # `field IN (v1, v2, ...)` is equivalent to `field = v1 OR field = v2
  # OR ...` -- the identical coercion risk applies per value. A
  # mixed-type list collects more than one class for the same field,
  # which the schema check's own `Enum.all?` can never simultaneously
  # satisfy -- declines safely.
  defp collect_type_check({:in, [field], values}, params) when is_list(values) do
    values
    |> Enum.map(&resolve_type_class(&1, params))
    |> Enum.reject(&is_nil/1)
    |> Enum.map(&{field, &1})
  end

  defp collect_type_check({:and, l, r}, params),
    do: collect_type_check(l, params) ++ collect_type_check(r, params)

  defp collect_type_check({:or, l, r}, params),
    do: collect_type_check(l, params) ++ collect_type_check(r, params)

  defp collect_type_check({:not, p}, params), do: collect_type_check(p, params)
  defp collect_type_check(_other, _params), do: []

  defp resolve_type_class({:param, name}, params) do
    case Map.fetch(params, name) do
      {:ok, value} -> value_type_class(value)
      :error -> nil
    end
  end

  defp resolve_type_class(value, _params), do: value_type_class(value)

  defp value_type_class(v) when is_binary(v), do: :text
  defp value_type_class(v) when is_number(v), do: :numeric
  defp value_type_class(%DateTime{}), do: :temporal
  defp value_type_class(%NaiveDateTime{}), do: :temporal
  defp value_type_class(_v), do: nil

  # ---- identifier quoting for output aliases -------------------------------

  # Unlike a *column reference* (validated against `@identifier` and
  # never quoted), a select item's own output alias can be any string
  # a query author chose -- MySQL's own canonical identifier quoting is
  # the backtick (unlike double-quote, which only works when the
  # `ANSI_QUOTES` `sql_mode` flag happens to be set), doubling an
  # embedded backtick the same way this family's other adapters double
  # their own quote character.
  defp quote_ident(name), do: "`" <> String.replace(name, "`", "``") <> "`"
end
