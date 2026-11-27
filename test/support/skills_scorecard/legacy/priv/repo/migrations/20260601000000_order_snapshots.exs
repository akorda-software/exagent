defmodule OrderDesk.Repo.Migrations.OrderSnapshots do
  use Ecto.Migration

  def up do
    :ok = ExAgent.Store.Postgres.migrate(repo(), "order_snapshots")

    create table(:released_orders) do
      add(:order_number, :integer, null: false)
    end
  end

  def down do
    drop(table(:released_orders))
    execute("DROP TABLE order_snapshots")
  end
end
