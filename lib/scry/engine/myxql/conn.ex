defmodule Scry.Engine.Myxql.Conn do
  @moduledoc """
  Wraps a `myxql` connection pid -- opened once via `open/1` and meant
  to be reused across many `Scry.Engine.Myxql.execute/3` calls,
  matching the connection/config struct every real adapter exposes
  (impl_spec.md §2). Like `Scry.Engine.Ch.Conn`, `myxql` is
  `DBConnection`-based -- `MyXQL.start_link/1` always starts a real,
  linked pool process, never a bare handle the way `exqlite`/`duckdbex`
  both are. `open/1` calls it unsupervised, the same posture an ad hoc
  `Ecto.Repo.start_link/1` call outside a supervision tree has -- an
  application wanting this connection properly supervised should add
  `MyXQL`'s own `child_spec` to its own supervision tree directly
  instead of calling `open/1`.

  `myxql` prefers a Unix socket over TCP by default and picks up
  `MYSQL_HOST`/`USER`/`MYSQL_PWD` from the environment the way the
  `mysql` CLI does -- `open/1`'s own default options force plain TCP
  against `127.0.0.1:3306` explicitly instead, since neither is a safe
  assumption for a stock local `mysql`/`mariadb` Docker container.
  """

  @type t :: %__MODULE__{pid: pid()}

  defstruct pid: nil

  @default_opts [hostname: "127.0.0.1", port: 3306, username: "root"]

  @doc """
  Starts a `myxql` connection pool against `opts` (`MyXQL.start_link/1`'s
  own options), merged over this module's own explicit local-Docker
  defaults (`hostname: "127.0.0.1", port: 3306, username: "root"`).
  """
  @spec open(keyword()) :: {:ok, t()} | {:error, term()}
  def open(opts \\ []) do
    with {:ok, pid} <- MyXQL.start_link(Keyword.merge(@default_opts, opts)) do
      {:ok, %__MODULE__{pid: pid}}
    end
  end

  @doc "Stops the wrapped connection pool."
  @spec close(t()) :: :ok
  def close(%__MODULE__{pid: pid}), do: GenServer.stop(pid)
end
