defmodule LLMProxy.Repo.Migrations.PostgresCredentialEpoch do
  use Ecto.Migration

  # A charge updates counters only. It must never take the credential lock.
  @policy "id, hash, enabled, name, allowed_models, service_quotas, quota_4h_input, quota_4h_output, quota_week_input, quota_week_output, quota_4h_messages, quota_week_messages, min_cache_ratio, max_budget_usd, budget_period, budget_limits, trace_requests, capture_content"
  @tables ~w(api_keys provider_tokens provider_token_cooldowns)

  def up do
    if repo().__adapter__() == Ecto.Adapters.Postgres do
      execute(
        "CREATE TABLE llm_proxy_credential_epoch (id boolean PRIMARY KEY CHECK (id), epoch bigint NOT NULL)"
      )

      execute("INSERT INTO llm_proxy_credential_epoch VALUES (true, txid_current())")

      # The UPDATE excludes new leases until commit. Wait once per transaction
      # for all previous 80 ms leases to expire, even on disconnected nodes.
      execute("""
      CREATE FUNCTION llm_proxy_expire_credentials() RETURNS trigger
      LANGUAGE plpgsql SET search_path FROM CURRENT AS $$
      BEGIN
        UPDATE llm_proxy_credential_epoch SET epoch = txid_current()
        WHERE epoch <> txid_current();
        IF FOUND THEN
          PERFORM pg_sleep(0.100);
        END IF;
        RETURN NULL;
      END
      $$
      """)

      for table <- @tables do
        update = if table == "api_keys", do: "UPDATE OF " <> @policy, else: "UPDATE"

        execute("""
        CREATE TRIGGER llm_proxy_expire AFTER INSERT OR DELETE OR #{update} ON #{table}
        FOR EACH ROW EXECUTE FUNCTION llm_proxy_expire_credentials()
        """)

        execute("""
        CREATE TRIGGER llm_proxy_truncate AFTER TRUNCATE ON #{table}
        FOR EACH STATEMENT EXECUTE FUNCTION llm_proxy_expire_credentials()
        """)
      end
    end
  end

  def down do
    if repo().__adapter__() == Ecto.Adapters.Postgres do
      for table <- @tables do
        execute("DROP TRIGGER llm_proxy_expire ON #{table}")
        execute("DROP TRIGGER llm_proxy_truncate ON #{table}")
      end

      execute("LOCK TABLE llm_proxy_credential_epoch IN ACCESS EXCLUSIVE MODE")
      execute("SELECT pg_sleep(0.100)")
      execute("DROP FUNCTION llm_proxy_expire_credentials()")
      execute("DROP TABLE llm_proxy_credential_epoch")
    end
  end
end
