defmodule Scry.Engine.Myxql do
  @moduledoc """
  A real, kind-independent `Scry.Core.EngineBehaviour` implementation
  over MySQL/MariaDB, via the [`myxql`](https://hex.pm/packages/myxql)
  driver -- named for the driver itself, which backs both (impl_spec.md
  §2/§6's own naming rationale: the package name doesn't need to repeat
  which specific storage product it's talking to, since one driver can
  legitimately back more than one). `execute/3` compiles the *entire*
  flat query -- `WHERE`/`GROUP BY`/aggregates/`ORDER BY`/`DISTINCT`/
  `LIMIT`/`OFFSET`/projection -- into one native SQL statement via
  `Scry.Engine.Myxql.SqlCompiler`, all or nothing, the same posture
  every SQL-engine sibling in this family already established.

  **The one genuinely load-bearing finding, confirmed directly against
  a real MySQL server rather than assumed from this package's SQL-
  engine siblings**: MySQL's own numeric/string comparison rule
  silently converts either side of a comparison to a floating-point
  number whenever the other side is numeric -- even under
  `STRICT_TRANS_TABLES` (which governs `INSERT`/`UPDATE` value
  validation, not `SELECT`-clause comparison coercion). `WHERE status
  = 0` against a real `VARCHAR` column genuinely, silently matched a
  row whose actual value was the string `"active"` (parses to `0.0` on
  failure) -- worse than `scry_engine_exqlite`'s own analogous SQLite
  finding, and the opposite of `scry_engine_duckdbex`/`scry_engine_ch`,
  both confirmed strict enough to need no schema-level type check at
  all. `Scry.Engine.Myxql.SqlCompiler`/`Scry.Engine.Myxql.Schema`'s own
  moduledocs have the full account of the resulting `type_checks` gate.

  **Booleans are declined outright**, for a reason even more absolute
  than `scry_engine_ch`'s own `Bool`/integer numeric-coercion finding:
  MySQL's `BOOLEAN`/`BOOL` is a pure alias for `TINYINT(1)`, not a
  distinct type at all -- confirmed directly, `myxql` silently encodes
  an Elixir `true`/`false` bind value as `1`/`0` against *any* integer
  column, with no server-side type distinction whatsoever to check,
  even in principle. `Scry.Engine.Myxql.WhereTranslator`'s own
  moduledoc has the full reasoning.

  **Real transactions exist here**, unlike ClickHouse -- confirmed
  directly via `MyXQL.transaction/3`, so this package offers the same
  atomic "a concurrent schema change can't slip past the check"
  guarantee `scry_engine_exqlite`/`scry_engine_duckdbex` both do: the
  `NOT NULL`/type-affinity check and the compiled query itself run
  inside one real transaction, always rolled back (this path is
  read-only for its entire duration, nothing to commit).

  `myxql` is `DBConnection`-based (a real, linked pool process via
  `MyXQL.start_link/1`), not a bare native handle the way `exqlite`/
  `duckdbex` both are -- `Scry.Engine.Myxql.Conn`'s own moduledoc has
  the full reasoning. A `DateTime.t()`/`NaiveDateTime.t()` literal
  binds natively (`myxql` accepts either Elixir struct directly against
  a real `DATETIME` column, confirmed, unlike `scry_engine_duckdbex`'s
  own string-based workaround for `duckdbex`).

  Table (and column) names are validated against a plain SQL-identifier
  pattern before ever being interpolated into a SQL string -- every
  *value* is always bound via a real `?` placeholder, never
  string-interpolated. Index creation, schema, and connection lifecycle
  are deliberately not this module's job.
  """

  @behaviour Scry.Core.EngineBehaviour

  alias Scry.Core.{CombinedQuery, EngineBehaviour, Query, QueryOps, Row}
  alias Scry.Engine.Myxql.{Conn, Schema, SqlCompiler}

  @impl true
  def execute(conn, %CombinedQuery{} = combined, params),
    do: QueryOps.run_document(conn, combined, params, __MODULE__)

  def execute(%Conn{pid: pid} = conn, %Query{source: source} = query, params) do
    if Enum.any?(query.select, &match?(%Query{}, &1)) or with_bound_source?(query) do
      QueryOps.run_document(conn, query, params, __MODULE__)
    else
      case SqlCompiler.compile(query, params) do
        {:ok, %{not_null_columns: [], type_checks: []} = compiled} ->
          run_sql(pid, compiled)

        {:ok, compiled} ->
          [table] = source
          run_with_schema_check(pid, table, compiled)

        {:error, _} = error ->
          error
      end
    end
  end

  defp with_bound_source?(%Query{source: [name], with_bindings: with_bindings}),
    do: Map.has_key?(with_bindings, name)

  defp with_bound_source?(_query), do: false

  # The schema check and the compiled query itself run inside one real
  # transaction (MySQL, unlike ClickHouse, has genuine ACID
  # transactions -- confirmed directly), so a schema change on another
  # connection between an isolated check and the query can't let a
  # real `NULL`/type mismatch slip through either guarantee. Always
  # rolled back -- read-only for its entire duration, nothing to keep.
  defp run_with_schema_check(pid, table, compiled) do
    pid
    |> MyXQL.transaction(fn conn ->
      case Schema.verify(conn, table, compiled.not_null_columns, compiled.type_checks) do
        :ok ->
          case run_sql(conn, compiled) do
            {:ok, rows} -> rows
            {:error, reason} -> MyXQL.rollback(conn, reason)
          end

        {:error, reason} ->
          MyXQL.rollback(conn, reason)
      end
    end)
    |> case do
      {:ok, rows} -> {:ok, rows}
      {:error, reason} -> {:error, reason}
    end
  end

  defp run_sql(conn, %{sql: sql, bind_params: bind_params}) do
    case MyXQL.query(conn, sql, bind_params) do
      {:ok, result} ->
        index = Row.build_index(result.columns)
        {:ok, Enum.map(result.rows, &Row.new(index, &1))}

      {:error, reason} ->
        {:error, {:query_error, reason}}
    end
  end

  @doc """
  `Scry.Core.EngineBehaviour`'s optional `describe_source/2` callback
  -- delegates straight to `Scry.Engine.Myxql.Schema.describe_source/2`.
  """
  @impl true
  @spec describe_source(Conn.t(), String.t()) ::
          {:ok, [EngineBehaviour.introspected_field()]}
          | {:error, :not_found}
          | {:error, {:introspection_error, term()}}
  def describe_source(conn, source), do: Schema.describe_source(conn, source)
end
