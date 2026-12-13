defmodule LLMProxy.Repo.Migrations.AccountSQLiteUsage do
  use Ecto.Migration

  # Only the inference path sets charge_key. Historical rows and explicit
  # log imports must never increment an account a second time.
  def up do
    if repo().__adapter__() == Ecto.Adapters.SQLite3 do
      execute("ALTER TABLE usage_log ADD COLUMN charge_key INTEGER NOT NULL DEFAULT 0")

      execute("""
      CREATE TRIGGER llm_proxy_charge_usage AFTER INSERT ON usage_log
      WHEN NEW.charge_key = 1
      BEGIN
        UPDATE api_keys SET
          input_tokens = COALESCE(input_tokens, 0) + NEW.input_tokens,
          output_tokens = COALESCE(output_tokens, 0) + NEW.output_tokens,
          cache_read_tokens = COALESCE(cache_read_tokens, 0) + COALESCE(NEW.cache_read_tokens, 0),
          cache_write_tokens = COALESCE(cache_write_tokens, 0) + COALESCE(NEW.cache_write_tokens, 0),
          total_spend_usd = COALESCE(total_spend_usd, 0) + NEW.cost_usd
        WHERE id = NEW.key_id;
        SELECT RAISE(ABORT, 'usage key missing') WHERE changes() <> 1;
      END
      """)
    end
  end

  def down do
    if repo().__adapter__() == Ecto.Adapters.SQLite3 do
      execute("DROP TRIGGER llm_proxy_charge_usage")
      execute("ALTER TABLE usage_log DROP COLUMN charge_key")
    end
  end
end
