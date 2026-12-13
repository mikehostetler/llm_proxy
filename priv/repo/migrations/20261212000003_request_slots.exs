defmodule LLMProxy.Repo.Migrations.RequestSlots do
  use Ecto.Migration

  def change do
    if repo().__adapter__() == Ecto.Adapters.Postgres do
      create table(:llm_proxy_request_slots, primary_key: false) do
        add(:id, :string, primary_key: true)
        add(:key_id, references(:api_keys, type: :string, on_delete: :delete_all), null: false)
        add(:owner_node, :string, null: false)
        add(:started_at, :utc_datetime, default: fragment("CURRENT_TIMESTAMP"), null: false)
      end

      create(index(:llm_proxy_request_slots, [:key_id]))
    end
  end
end
