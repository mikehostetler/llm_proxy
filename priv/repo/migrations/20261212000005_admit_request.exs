defmodule LLMProxy.Repo.Migrations.AdmitRequest do
  use Ecto.Migration

  def change do
    if repo().__adapter__() == Ecto.Adapters.Postgres do
      # VOLATILE gives the count a fresh READ COMMITTED snapshot after the
      # lock wait. A single CTE with a shared snapshot could over-admit.
      execute(
        """
        CREATE FUNCTION llm_proxy_admit(slot_id text, api_id text, owner_name text,
                                       cap bigint, boot text) RETURNS boolean
        LANGUAGE plpgsql VOLATILE SET search_path FROM CURRENT AS $$
        DECLARE
          k api_keys%ROWTYPE;
        BEGIN
          SELECT * INTO k FROM api_keys WHERE id = api_id AND enabled FOR UPDATE;
          IF NOT FOUND THEN RETURN false; END IF;

          -- NULL delegates complex policies to the existing Ecto transaction.
          IF k.quota_4h_input IS NOT NULL OR k.quota_4h_output IS NOT NULL
             OR k.quota_week_input IS NOT NULL OR k.quota_week_output IS NOT NULL
             OR k.quota_4h_messages IS NOT NULL OR k.quota_week_messages IS NOT NULL
             OR k.min_cache_ratio IS NOT NULL OR k.budget_period IN ('4h', 'week')
             OR (k.budget_limits IS NOT NULL AND k.budget_limits::jsonb <>
                 jsonb_build_array(jsonb_build_object('metric','concurrent_requests',
                                                      'window',NULL,'max',cap))) THEN
            RETURN NULL;
          END IF;

          IF k.max_budget_usd IS NOT NULL THEN
            IF k.total_spend_usd >= k.max_budget_usd THEN RETURN false; END IF;
            cap := least(cap, 1);
          END IF;

          IF (SELECT count(*) FROM llm_proxy_request_slots WHERE key_id = api_id) >= cap
            THEN RETURN false;
          END IF;
          INSERT INTO llm_proxy_request_slots(id,key_id,owner_node,owner_boot)
            VALUES (slot_id,api_id,owner_name,boot);
          RETURN true;
        END
        $$
        """,
        "DROP FUNCTION llm_proxy_admit(text,text,text,bigint,text)"
      )
    end
  end
end
