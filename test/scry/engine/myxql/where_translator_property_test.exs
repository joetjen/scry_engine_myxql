defmodule Scry.Engine.Myxql.WhereTranslatorPropertyTest do
  @moduledoc """
  Property coverage for `Scry.Engine.Myxql.WhereTranslator`'s own
  `bind_params` ordering -- a plain `?` placeholder binds purely by
  left-to-right position (no per-value type annotation or explicit
  numbering the way `scry_engine_duckdbex`/`scry_engine_ch` both need),
  so the invariant worth property-testing here is simpler but still
  genuinely load-bearing: `bind_params` must come back in exactly the
  same left-to-right order the predicate tree's own literals appear
  in, with one `?` per bound value, no more, no fewer.
  """

  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Scry.Engine.Myxql.WhereTranslator

  # Booleans are deliberately excluded -- `WhereTranslator` always
  # declines them (this module's own moduledoc has the confirmed-unsafe
  # reasoning), so a generator including them would make `translate/2`
  # correctly return `:error`, not exercise the ordering invariant.
  defp field_gen do
    StreamData.bind(
      {StreamData.string(?a..?z, length: 1), StreamData.string(:alphanumeric, max_length: 5)},
      fn {first, rest} -> StreamData.constant(first <> rest) end
    )
  end

  defp value_gen,
    do: StreamData.one_of([StreamData.integer(), StreamData.string(:alphanumeric, max_length: 6)])

  defp cmp_gen do
    StreamData.bind({field_gen(), value_gen()}, fn {field, value} ->
      StreamData.constant({:cmp, :eq, [field], value})
    end)
  end

  defp placeholder_count(sql), do: sql |> String.graphemes() |> Enum.count(&(&1 == "?"))

  property "a flat list of :cmp predicates binds every value in order, one ? per value" do
    check all(predicates <- StreamData.list_of(cmp_gen(), min_length: 1, max_length: 10)) do
      assert {:ok, sql, bind_params} = WhereTranslator.translate(predicates, %{})

      assert placeholder_count(sql) == length(predicates)
      assert bind_params == Enum.map(predicates, fn {:cmp, :eq, _field, value} -> value end)
    end
  end

  property "a nested AND/OR/NOT tree still binds every value left to right" do
    check all(cmps <- StreamData.list_of(cmp_gen(), min_length: 2, max_length: 8)) do
      tree = Enum.reduce(tl(cmps), hd(cmps), fn cmp, acc -> {:and, acc, {:not, cmp}} end)

      assert {:ok, sql, bind_params} = WhereTranslator.translate([tree], %{})

      assert placeholder_count(sql) == length(cmps)
      assert bind_params == Enum.map(cmps, fn {:cmp, :eq, _field, value} -> value end)
    end
  end

  property "an IN list binds every value in order, one ? per value" do
    check all(
            field <- field_gen(),
            values <- StreamData.list_of(value_gen(), min_length: 1, max_length: 10)
          ) do
      assert {:ok, sql, bind_params} = WhereTranslator.translate([{:in, [field], values}], %{})

      assert placeholder_count(sql) == length(values)
      assert bind_params == values
    end
  end
end
