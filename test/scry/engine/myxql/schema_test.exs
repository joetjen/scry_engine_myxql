defmodule Scry.Engine.Myxql.SchemaTest do
  use ExUnit.Case, async: false

  alias Scry.Engine.Myxql.{Conn, Schema}

  setup_all do
    {:ok, conn} = Conn.open(database: "scry_probe")
    {:ok, conn: conn}
  end

  setup %{conn: conn} do
    {:ok, _} = MyXQL.query(conn.pid, "DROP TABLE IF EXISTS t")

    {:ok, _} =
      MyXQL.query(conn.pid, """
      CREATE TABLE t (
        id INT NOT NULL,
        name VARCHAR(50) NOT NULL,
        nickname VARCHAR(50)
      )
      """)

    :ok
  end

  describe "columns/2" do
    test "reports name/data_type/column_type/is_nullable rows in declared column order", %{
      conn: conn
    } do
      assert {:ok, rows} = Schema.columns(conn.pid, "t")

      assert Enum.map(rows, fn [name, type, ctype, nullable] ->
               [to_string(name), to_string(type), to_string(ctype), to_string(nullable)]
             end) == [
               ["id", "int", "int", "NO"],
               ["name", "varchar", "varchar(50)", "NO"],
               ["nickname", "varchar", "varchar(50)", "YES"]
             ]
    end

    test "a genuinely unknown table is an empty result, not an error", %{conn: conn} do
      assert Schema.columns(conn.pid, "ghost_table_xyz") == {:ok, []}
    end
  end

  describe "verify/4" do
    test "every not_null_columns entry NOT NULL and every type_checks class matching is :ok", %{
      conn: conn
    } do
      assert Schema.verify(conn.pid, "t", ["id", "name"], [{"id", :numeric}, {"name", :text}]) ==
               :ok
    end

    test "a nullable column among not_null_columns declines", %{conn: conn} do
      assert Schema.verify(conn.pid, "t", ["nickname"], []) ==
               {:error, {:unsupported, {:nullable_column, ["nickname"]}}}
    end

    test "a type_checks class mismatch declines", %{conn: conn} do
      assert Schema.verify(conn.pid, "t", [], [{"id", :text}]) ==
               {:error, {:unsupported, {:type_mismatch, [{"id", :text}]}}}
    end

    test "an unknown table's own column is treated as not-guaranteed-not-null and unclassified",
         %{
           conn: conn
         } do
      assert Schema.verify(conn.pid, "ghost_table_xyz", ["id"], []) ==
               {:error, {:unsupported, {:nullable_column, ["id"]}}}

      assert Schema.verify(conn.pid, "ghost_table_xyz", [], [{"id", :numeric}]) ==
               {:error, {:unsupported, {:type_mismatch, [{"id", :numeric}]}}}
    end
  end

  describe "describe_source/2" do
    test "converts real schema rows into introspected_field()s", %{conn: conn} do
      assert {:ok, fields} = Schema.describe_source(conn, "t")
      by_name = Map.new(fields, &{&1.name, &1})

      assert by_name["id"] == %{name: "id", nullable: false, scalar: :integer}
      assert by_name["name"] == %{name: "name", nullable: false, scalar: :string}
      assert by_name["nickname"] == %{name: "nickname", nullable: true, scalar: :string}
    end

    test "an unknown source is {:error, :not_found}", %{conn: conn} do
      assert Schema.describe_source(conn, "ghost_table_xyz") == {:error, :not_found}
    end

    test "a genuine TINYINT(1) column reports :boolean, an ordinary TINYINT does not", %{
      conn: conn
    } do
      {:ok, _} = MyXQL.query(conn.pid, "DROP TABLE IF EXISTS flags")

      {:ok, _} =
        MyXQL.query(conn.pid, "CREATE TABLE flags (active TINYINT(1), small TINYINT(4))")

      assert {:ok, fields} = Schema.describe_source(conn, "flags")
      by_name = Map.new(fields, &{&1.name, &1.scalar})

      assert by_name["active"] == :boolean
      assert by_name["small"] == :integer
    end

    test "a DECIMAL column reports :unknown, not :float -- its own row values come back as %Decimal{}",
         %{conn: conn} do
      {:ok, _} = MyXQL.query(conn.pid, "DROP TABLE IF EXISTS money")
      {:ok, _} = MyXQL.query(conn.pid, "CREATE TABLE money (amount DECIMAL(10,2))")
      assert {:ok, [field]} = Schema.describe_source(conn, "money")
      assert field.scalar == :unknown
    end
  end
end
