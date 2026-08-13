# scry_engine_myxql

A real, kind-independent [`Scry.Core.EngineBehaviour`](https://github.com/joetjen/scry_core)
implementation over MySQL/MariaDB, via the
[`myxql`](https://hex.pm/packages/myxql) driver -- named for the
driver itself, which backs both databases (impl_spec.md §2/§6's own
naming rationale). A single authoritative `execute/3` compiles the
*entire* flat query -- `WHERE`/`GROUP BY`/aggregates/`ORDER BY`/
`DISTINCT`/`LIMIT`/`OFFSET`/projection -- into one native SQL
statement, all or nothing: either the whole query is genuinely correct
as native SQL, or `execute/3` declines it with a clean `{:error,
{:unsupported, detail}}` and no attempt is made.

Source: <https://github.com/joetjen/scry_engine_myxql>. Specs live in
the separate [`scry`](https://github.com/joetjen/scry) repository; the
behaviour this implements lives in
[`scry_core`](https://github.com/joetjen/scry_core).

## Usage

```elixir
{:ok, conn} = Scry.Engine.Myxql.Conn.open(database: "my_app")

{:ok, query} = Scry.Core.parse(~s(SELECT users WHERE id = 1 { name }))
{:ok, cursor} = Scry.Core.Executor.run(query, Scry.Engine.Myxql, conn)
rows = Scry.Core.Cursor.to_list(cursor)
# rows == [%{"name" => "Alice"}]
```

`Conn.open/1` starts a real, linked `myxql` connection pool (`myxql`
is `DBConnection`-based, like `ch`) against `127.0.0.1:3306` by
default -- meant to be reused across many `execute/3` calls. An
application wanting this connection properly supervised should add
`MyXQL`'s own `child_spec` to its own supervision tree directly
instead of calling `open/1`.

### Local development / running the test suite

```sh
docker run -d -p 3306:3306 \
  -e MYSQL_ALLOW_EMPTY_PASSWORD=yes -e MYSQL_DATABASE=scry_probe \
  mysql:8.4
```

## The genuinely load-bearing finding this package exists to guard against

Unlike `scry_engine_duckdbex`/`scry_engine_ch` (both confirmed strict
enough to need no schema-level type check at all), MySQL's own
numeric/string comparison rule silently converts either side of a
comparison to a floating-point number whenever the other side is
numeric -- confirmed directly against a real server, matching MySQL's
own documented behavior, and **not** prevented by `STRICT_TRANS_TABLES`
(the modern default, which governs `INSERT`/`UPDATE` value validation,
not `SELECT`-clause comparison coercion):

```
WHERE status = 0     -- status is VARCHAR, containing "active"
                      -- "active" parses to 0.0 on failure -> 0.0 = 0 -> TRUE
                      -- this row is silently, incorrectly returned
```

Confirmed for every comparison operator, not just equality. `Scry.
Engine.Myxql.SqlCompiler` therefore collects a real schema-level
`type_checks` set -- one `{column, class}` pair per comparison, `class`
one of `:numeric`/`:text`/`:temporal` -- verified against each
column's own real, introspected MySQL type before trusting the
compiled SQL, the same class of guard `scry_engine_exqlite`'s own
`SqlCompiler` already has for SQLite's weaker affinity typing (worse
here, since it isn't limited to particular declared-type pairs, just
"one side numeric, one side not").

**Booleans are declined outright** -- MySQL's `BOOLEAN`/`BOOL` is a
pure alias for `TINYINT(1)`, not a distinct type at all. `myxql`
silently encodes an Elixir `true`/`false` as `1`/`0` against *any*
integer column, with no server-side type distinction whatsoever to
check, even in principle.

**Real transactions exist here**, unlike ClickHouse -- confirmed via
`MyXQL.transaction/3` -- so the `NOT NULL`/type-affinity check and the
compiled query run inside one real transaction, the same atomic
guarantee `scry_engine_exqlite`/`scry_engine_duckdbex` both offer.

### What else is different from this package's other SQL-engine siblings

- Plain `?` positional placeholders (the same family SQLite uses) --
  no per-value type annotation or explicit numbering needed, unlike
  DuckDB's `$1` or ClickHouse's typed `{$0:Type}`.
- MySQL rejects a bare `OFFSET n` with no `LIMIT` outright (a real SQL
  syntax error, confirmed directly) -- an offset-only query compiles
  as `LIMIT 18446744073709551615 OFFSET n`, MySQL's own documented
  "no limit, just offset" idiom.
- A `DateTime.t()`/`NaiveDateTime.t()` literal binds natively (`myxql`
  accepts either Elixir struct directly against a real `DATETIME`
  column, confirmed).

## Installation

```elixir
def deps do
  [
    {:scry_engine_myxql, "~> 0.1.0"}
  ]
end
```

## Documentation

Documentation is generated with [ExDoc](https://github.com/elixir-lang/ex_doc):

- Released versions are published to [HexDocs](https://hexdocs.pm) once the
  package ships, at <https://hexdocs.pm/scry_engine_myxql>.
