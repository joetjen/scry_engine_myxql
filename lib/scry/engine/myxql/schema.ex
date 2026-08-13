defmodule Scry.Engine.Myxql.Schema do
  @moduledoc """
  MySQL schema introspection (`information_schema.columns`), extracted
  out of `Scry.Engine.Myxql` itself so it can be reused by two
  independent consumers: `Scry.Engine.Myxql`'s own per-query,
  transaction-scoped `NOT NULL`/type-affinity gate and this module's
  own `describe_source/2` (`Scry.Core.EngineBehaviour`'s optional
  callback).

  `columns/2`'s first argument is whatever bare connection reference
  `MyXQL.query/3` itself accepts -- a `Scry.Engine.Myxql.Conn.t()`'s
  own `pid`, *or* the transaction-scoped connection value `MyXQL.
  transaction/3`'s callback receives (a real, different value from the
  outer pool `pid` under `DBConnection`'s own transaction protocol) --
  never a `Conn.t()` struct directly, so the exact same function works
  for both `describe_source/2`'s own standalone, non-transactional call
  and `Scry.Engine.Myxql.execute/3`'s own transaction-wrapped one.

  `information_schema.columns` reports `DATA_TYPE` (bare, e.g. `int`,
  `varchar`) and `COLUMN_TYPE` (full, e.g. `int(11)`, `tinyint(1)`)
  separately, confirmed directly -- this module reads `DATA_TYPE` for
  scalar-bucket classification, consulting `COLUMN_TYPE` only to tell
  a genuine `TINYINT(1)` boolean apart from any other `TINYINT` width
  (MySQL's `BOOLEAN`/`BOOL` is a pure alias for the former, confirmed;
  `Scry.Engine.Myxql.WhereTranslator`'s own moduledoc has the full
  reasoning for why that same fact makes a boolean `WHERE` literal
  unsafe to translate at all, regardless of what this module reports).

  A query against `information_schema.columns` for an unknown table
  returns an empty result set, not an error -- confirmed directly, the
  same "empty means proceed"/"empty means not found" shape `scry_
  engine_exqlite`'s own `PRAGMA table_info`-based Schema module already
  uses for SQLite's identically-shaped case.
  """

  alias Scry.Core.EngineBehaviour
  alias Scry.Engine.Myxql.Conn

  @columns_sql """
  SELECT column_name, data_type, column_type, is_nullable
  FROM information_schema.columns
  WHERE table_schema = DATABASE() AND table_name = ?
  ORDER BY ordinal_position
  """

  @doc """
  Fetches `table`'s own `name, data_type, column_type, is_nullable`
  rows against `conn`'s current database, in declared column order.
  `{:ok, []}` for an unknown table (see this module's own moduledoc).
  """
  @spec columns(term(), String.t()) :: {:ok, [[term()]]} | {:error, term()}
  def columns(conn, table) do
    case MyXQL.query(conn, @columns_sql, [table]) do
      {:ok, result} -> {:ok, result.rows}
      {:error, reason} -> {:error, {:query_error, reason}}
    end
  end

  @doc """
  Verifies every column in `not_null_columns` is schema-guaranteed
  `NOT NULL`, and every `{column, class}` in `type_checks` matches its
  own real MySQL type class, against `table`'s own real schema via
  `conn`. See `Scry.Engine.Myxql.SqlCompiler`'s own moduledoc for the
  full reasoning behind the type-affinity half of this check.
  """
  @spec verify(term(), String.t(), [String.t()], [{String.t(), atom()}]) :: :ok | {:error, term()}
  def verify(conn, table, not_null_columns, type_checks) do
    with {:ok, rows} <- columns(conn, table) do
      verify_schema(rows, not_null_columns, type_checks)
    end
  end

  @doc """
  `Scry.Core.EngineBehaviour`'s optional `describe_source/2` callback,
  proper -- converts `source`'s own real `information_schema.columns`
  rows into `Scry.Core.EngineBehaviour.introspected_field()`s.
  """
  @spec describe_source(Conn.t(), String.t()) ::
          {:ok, [EngineBehaviour.introspected_field()]}
          | {:error, :not_found}
          | {:error, {:introspection_error, term()}}
  def describe_source(%Conn{pid: pid}, source) do
    case columns(pid, source) do
      {:ok, []} -> {:error, :not_found}
      {:ok, rows} -> {:ok, Enum.map(rows, &introspected_field/1)}
      {:error, reason} -> {:error, {:introspection_error, reason}}
    end
  end

  defp introspected_field([name, data_type, column_type, is_nullable]) do
    %{
      name: to_string(name),
      nullable: to_string(is_nullable) == "YES",
      scalar: introspected_scalar(to_string(data_type), to_string(column_type))
    }
  end

  @integer_types ~w(tinyint smallint mediumint int integer bigint)
  @text_types ~w(char varchar tinytext text mediumtext longtext enum set)

  # A deliberately honest translation of MySQL's own real, declared
  # column types into `introspected_field()`'s own scalar vocabulary.
  # `decimal`/`numeric` report `:unknown`, not `:float` -- matching
  # `scry_engine_duckdbex`/`scry_engine_ch`'s own identical choice for
  # `DECIMAL`, and for the identical reason: `myxql` returns a
  # `%Decimal{}` struct for these, confirmed directly, not a native
  # Elixir float.
  defp introspected_scalar("tinyint", "tinyint(1)" <> _rest), do: :boolean
  defp introspected_scalar(data_type, _column_type) when data_type in @integer_types, do: :integer
  defp introspected_scalar(data_type, _column_type) when data_type in ~w(float double), do: :float
  defp introspected_scalar(data_type, _column_type) when data_type in @text_types, do: :string
  defp introspected_scalar("json", _column_type), do: :json
  defp introspected_scalar(_data_type, _column_type), do: :unknown

  @temporal_types ~w(date datetime timestamp time year)

  # `Scry.Engine.Myxql.SqlCompiler`'s own three `type_checks` classes
  # -- a column whose own real `DATA_TYPE` doesn't clearly fall into
  # any of them is treated as incompatible with all three (never
  # assumed safe), the same posture `scry_engine_exqlite`'s own
  # `column_affinity/1` already takes for an unrecognized SQLite type.
  defp column_class(data_type) when data_type in @integer_types, do: :numeric
  defp column_class(data_type) when data_type in ~w(decimal numeric float double), do: :numeric
  defp column_class(data_type) when data_type in @text_types, do: :text
  defp column_class(data_type) when data_type in @temporal_types, do: :temporal
  defp column_class(_data_type), do: nil

  defp verify_schema(rows, not_null_columns, type_checks) do
    guaranteed_not_null =
      rows
      |> Enum.filter(fn [_name, _type, _column_type, is_nullable] ->
        to_string(is_nullable) == "NO"
      end)
      |> MapSet.new(fn [name, _type, _column_type, _is_nullable] -> to_string(name) end)

    classes =
      Map.new(rows, fn [name, data_type, _column_type, _is_nullable] ->
        {to_string(name), column_class(to_string(data_type))}
      end)

    cond do
      not Enum.all?(not_null_columns, &MapSet.member?(guaranteed_not_null, &1)) ->
        {:error, {:unsupported, {:nullable_column, not_null_columns}}}

      not Enum.all?(type_checks, fn {column, class} -> Map.get(classes, column) == class end) ->
        {:error, {:unsupported, {:type_mismatch, type_checks}}}

      true ->
        :ok
    end
  end
end
