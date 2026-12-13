defmodule LLMProxy.Repo.Migrations.SlotOwnerBoot do
  use Ecto.Migration

  def change do
    if repo().__adapter__() == Ecto.Adapters.Postgres do
      alter table(:llm_proxy_request_slots) do
        add(:owner_boot, :string)
      end
    end
  end
end
