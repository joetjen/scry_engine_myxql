defmodule Scry.Engine.Myxql.WhereTranslator do
  @moduledoc """
  Translates a `Scry.Core.Query.t()`'s own `wheres` into a real SQL
  `WHERE` clause with bound `?` parameters (MySQL/`myxql`'s own
  positional placeholder syntax -- the same family SQLite uses, and
  genuinely simpler than DuckDB's numbered `$1` or ClickHouse's typed
  `{$0:Type}`: no running counter needs threading through the
  predicate tree at all, since a bare `?` binds purely by left-to-right
  position). All-or-nothing: `translate/2` returns `:error` the moment
  *any* predicate anywhere in the tree can't be translated, never a
  partial clause silently narrowing what MySQL returns.

  A full recursive `{:and, l, r}`/`{:or, l, r}`/`{:not, p}` tree
  translates, not just a flat, implicitly-`AND`ed list of leaves --
  each combinator becomes its own parenthesized SQL group so operator
  precedence can never differ from what the predicate tree itself
  already encodes.

  Only `{:cmp, op, [field], value}` and `{:in, [field], values}` leaves
  are candidates, and only when: `field` is a single segment that's
  also a valid, safe-to-interpolate SQL identifier; `op` is one of
  `:eq`/`:not_eq`/`:lt`/`:gt`/`:le`/`:ge` (`:match` has no native MySQL
  equivalent); and every value involved (a literal, or a `{:param,
  name}` resolved against `params`) is a plain string, integer, float,
  a `DateTime.t()`/`NaiveDateTime.t()` (both bind natively -- `myxql`
  accepts either Elixir struct directly, confirmed against a real
  `DATETIME` column, unlike `scry_engine_duckdbex`'s own string-based
  workaround), **or** the literal `nil` specifically for `:eq`/`:not_eq`
  -- translated to `IS NULL`/`IS NOT NULL`, not a naive `= ?`/`!= ?`
  bound to `NULL`.

  ## Booleans are declined -- confirmed even more permissive/dangerous than ClickHouse's own `Bool`/integer gotcha

  MySQL's `BOOLEAN`/`BOOL` is a pure alias for `TINYINT(1)` -- not
  merely numerically coercible the way ClickHouse's own distinct
  `Bool` type is, but *identical*, with zero type distinction anywhere
  in the wire protocol. Confirmed directly: `myxql` silently encodes
  an Elixir `true`/`false` bind value as the integer `1`/`0` against
  *any* integer column, not just a genuine `TINYINT(1)` one --
  `WHERE age = ?` bound to `true` runs without error against an
  ordinary `INT` `age` column, comparing it to `1`. Unlike `Scry.Engine.
  Ch.WhereTranslator`'s own `Bool` exception (a real, distinct
  ClickHouse column type this module could at least imagine someday
  verifying via schema first), there's no schema fact to check here
  that would ever distinguish "this integer column is semantically a
  flag" from "this integer column just happens to hold small values"
  -- declining every boolean `WHERE` literal outright is the only
  structurally safe choice.

  ## The real, separate reason this package's own `SqlCompiler` still needs a schema-level type-affinity check

  Unlike `scry_engine_duckdbex`/`scry_engine_ch` (both confirmed to
  either correctly widen or cleanly error on every real type
  mismatch), MySQL's own numeric/string comparison rule -- confirmed
  directly against a real server, matching MySQL's own documented
  gotcha -- silently converts *either* side to a floating-point number
  whenever the other side is numeric, even under `STRICT_TRANS_TABLES`
  (which governs `INSERT`/`UPDATE` value validation, not `SELECT`
  comparison coercion). A `VARCHAR` column compared against a bound
  integer that happens to equal `0` genuinely, silently matches every
  row whose own string value fails to parse as a number (confirmed:
  `WHERE status = 0` matched a row whose real `status` was the string
  `"active"`) -- worse than SQLite's own analogous finding, and not
  something this module can catch by itself, since it has no schema
  access. `Scry.Engine.Myxql.SqlCompiler`'s own moduledoc has the full
  account of the real check this forces.
  """

  alias Scry.Core.Query

  @op_sql %{eq: "=", not_eq: "!=", lt: "<", gt: ">", le: "<=", ge: ">="}
  @identifier ~r/^[A-Za-z_][A-Za-z0-9_]*$/

  @doc """
  Returns `{:ok, where_sql, params}` -- `where_sql` is either `""`
  (an empty `wheres`) or a `" WHERE ..."` fragment (leading space
  included), `params` the bound values in the same left-to-right
  order as the `?` placeholders -- or `:error` the moment anything in
  `wheres` doesn't translate.
  """
  @spec translate([Query.predicate()], map()) :: {:ok, String.t(), [term()]} | :error
  def translate(wheres, params) do
    wheres
    |> Enum.reduce_while({:ok, []}, fn predicate, {:ok, acc} ->
      case translate_predicate(predicate, params) do
        {:ok, sql, bound} -> {:cont, {:ok, [{sql, bound} | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, []} ->
        {:ok, "", []}

      {:ok, reversed} ->
        {sql, bound} = build_clause(Enum.reverse(reversed))
        {:ok, sql, bound}

      :error ->
        :error
    end
  end

  defp build_clause(clauses) do
    {fragments, param_lists} = Enum.unzip(clauses)
    {" WHERE " <> Enum.join(fragments, " AND "), List.flatten(param_lists)}
  end

  # `{:cmp, op, lhs, nil}`'s own null-check idiom -- `field = NULL` is
  # always `NULL` in SQL, never `TRUE`.
  defp translate_predicate({:cmp, :eq, [field], nil}, _params) do
    if identifier?(field), do: {:ok, "#{field} IS NULL", []}, else: :error
  end

  defp translate_predicate({:cmp, :not_eq, [field], nil}, _params) do
    if identifier?(field), do: {:ok, "#{field} IS NOT NULL", []}, else: :error
  end

  defp translate_predicate({:cmp, op, [field], value}, params) do
    with {:ok, sql_op} <- Map.fetch(@op_sql, op),
         true <- identifier?(field),
         {:ok, resolved} <- resolve_value(value, params) do
      {:ok, "#{field} #{sql_op} ?", [resolved]}
    else
      _ -> :error
    end
  end

  defp translate_predicate({:in, [field], values}, params) when is_list(values) do
    with true <- identifier?(field),
         {:ok, resolved} when resolved != [] <- resolve_all(values, params) do
      placeholders = resolved |> Enum.map(fn _ -> "?" end) |> Enum.join(", ")
      {:ok, "#{field} IN (#{placeholders})", resolved}
    else
      _ -> :error
    end
  end

  # `in` against a non-literal-list expr (a field/call expected to
  # resolve to a list at runtime) has no direct SQL translation --
  # declined, not attempted this increment.
  defp translate_predicate({:in, _lhs, _list_expr}, _params), do: :error

  defp translate_predicate({:and, l, r}, params) do
    with {:ok, sql_l, params_l} <- translate_predicate(l, params),
         {:ok, sql_r, params_r} <- translate_predicate(r, params) do
      {:ok, "(#{sql_l} AND #{sql_r})", params_l ++ params_r}
    else
      _ -> :error
    end
  end

  defp translate_predicate({:or, l, r}, params) do
    with {:ok, sql_l, params_l} <- translate_predicate(l, params),
         {:ok, sql_r, params_r} <- translate_predicate(r, params) do
      {:ok, "(#{sql_l} OR #{sql_r})", params_l ++ params_r}
    else
      _ -> :error
    end
  end

  defp translate_predicate({:not, p}, params) do
    case translate_predicate(p, params) do
      {:ok, sql, bound} -> {:ok, "NOT (#{sql})", bound}
      :error -> :error
    end
  end

  # A bare-path/`{:call, ...}`/`{:dot, ...}` `lhs` on a `:cmp` (rather
  # than the `[field]` single-segment shape every clause above already
  # matches) and anything else this module doesn't recognize.
  defp translate_predicate(_other, _params), do: :error

  defp resolve_all(values, params) do
    Enum.reduce_while(values, {:ok, []}, fn value, {:ok, acc} ->
      case resolve_value(value, params) do
        {:ok, resolved} -> {:cont, {:ok, [resolved | acc]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, reversed} -> {:ok, Enum.reverse(reversed)}
      :error -> :error
    end
  end

  defp resolve_value({:param, name}, params) do
    case Map.fetch(params, name) do
      {:ok, value} -> bind_value(value)
      :error -> :error
    end
  end

  defp resolve_value(value, _params), do: bind_value(value)

  @doc "Whether `field` is a safe-to-interpolate SQL identifier -- also used by `Scry.Engine.Myxql.SqlCompiler`."
  @spec identifier?(term()) :: boolean()
  def identifier?(field), do: is_binary(field) and Regex.match?(@identifier, field)

  @doc "`{:ok, resolved}` for a directly bindable literal (also used by `Scry.Engine.Myxql.SqlCompiler`'s own type-affinity classification), `:error` for anything else -- booleans included, see this module's own moduledoc."
  @spec bind_value(term()) :: {:ok, term()} | :error
  def bind_value(%DateTime{} = value), do: {:ok, value}
  def bind_value(%NaiveDateTime{} = value), do: {:ok, value}

  def bind_value(value) when is_binary(value) or is_integer(value) or is_float(value),
    do: {:ok, value}

  def bind_value(_value), do: :error
end
