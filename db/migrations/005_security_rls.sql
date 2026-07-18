-- =============================================================================
-- GLOBALSWIPE v3.1.1 – SIKKERHED (RLS + SECURITY EVENTS)
-- =============================================================================
-- Version: 3.1.1
-- Dato: 2026-07-18
-- Forudsætning: 001, 002, 003 er kørt
--
-- VIGTIGT:
--   - Superuser (postgres) BYPASSER altid RLS.
--   - API bør køre som DB-rollen "service" (oprettes her).
--   - Ledger policies bruger transfer_id (alle 3 txs), ikke kun transaction_id (fx).
-- =============================================================================

BEGIN;

-- =============================================================================
-- PART 1: SECURITY EVENTS TABLE
-- =============================================================================

CREATE TABLE IF NOT EXISTS security_events (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    event_type TEXT NOT NULL,
    user_id UUID,
    ip_address INET,
    user_agent TEXT,
    details JSONB DEFAULT '{}'::JSONB,
    created_at TIMESTAMPTZ DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS security_events_created ON security_events (created_at DESC);
CREATE INDEX IF NOT EXISTS security_events_type ON security_events (event_type);
CREATE INDEX IF NOT EXISTS security_events_user ON security_events (user_id) WHERE user_id IS NOT NULL;

-- =============================================================================
-- PART 2: LOG SECURITY EVENT
-- =============================================================================

CREATE OR REPLACE FUNCTION log_security_event(
    p_event_type TEXT,
    p_user_id UUID DEFAULT NULL,
    p_ip_address INET DEFAULT NULL,
    p_user_agent TEXT DEFAULT NULL,
    p_details JSONB DEFAULT '{}'::JSONB
)
RETURNS UUID AS $$
DECLARE
    v_event_id UUID;
BEGIN
    INSERT INTO security_events (
        event_type, user_id, ip_address, user_agent, details
    ) VALUES (
        p_event_type, p_user_id, p_ip_address, p_user_agent,
        COALESCE(p_details, '{}'::JSONB)
    )
    RETURNING id INTO v_event_id;

    RETURN v_event_id;
END;
$$ LANGUAGE plpgsql SECURITY DEFINER;

-- =============================================================================
-- PART 3: SERVICE ROLE (API bruger denne – ikke postgres superuser)
-- =============================================================================

DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service') THEN
        CREATE ROLE service LOGIN PASSWORD 'CHANGE_ME_IN_PRODUCTION';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'admin') THEN
        CREATE ROLE admin NOLOGIN;
    END IF;
    IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'migration') THEN
        CREATE ROLE migration NOLOGIN;
    END IF;
END $$;

DO $$
BEGIN
    EXECUTE format('GRANT CONNECT ON DATABASE %I TO service', current_database());
END $$;

GRANT USAGE ON SCHEMA public TO service;
GRANT SELECT, INSERT, UPDATE ON ALL TABLES IN SCHEMA public TO service;
GRANT USAGE, SELECT ON ALL SEQUENCES IN SCHEMA public TO service;
GRANT EXECUTE ON ALL FUNCTIONS IN SCHEMA public TO service;

ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT SELECT, INSERT, UPDATE ON TABLES TO service;
ALTER DEFAULT PRIVILEGES IN SCHEMA public
    GRANT EXECUTE ON FUNCTIONS TO service;

-- =============================================================================
-- PART 4: ENABLE RLS (+ FORCE for non-superuser owners)
-- =============================================================================

ALTER TABLE accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE transfer_orders ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE daily_balances ENABLE ROW LEVEL SECURITY;
ALTER TABLE security_events ENABLE ROW LEVEL SECURITY;

-- FORCE så table-owner (ikke-superuser) også er underlagt RLS
ALTER TABLE accounts FORCE ROW LEVEL SECURITY;
ALTER TABLE transfer_orders FORCE ROW LEVEL SECURITY;
ALTER TABLE ledger_transactions FORCE ROW LEVEL SECURITY;
ALTER TABLE ledger_entries FORCE ROW LEVEL SECURITY;
ALTER TABLE daily_balances FORCE ROW LEVEL SECURITY;
ALTER TABLE security_events FORCE ROW LEVEL SECURITY;

-- =============================================================================
-- PART 5: ACCOUNTS POLICIES (idempotent – 002 kan allerede have nogle)
-- =============================================================================

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'accounts' AND policyname = 'service_accounts_full_access'
    ) THEN
        CREATE POLICY service_accounts_full_access ON accounts
            FOR ALL
            USING (current_user IN ('postgres', 'service', 'admin', 'migration'));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'accounts' AND policyname = 'users_own_accounts'
    ) THEN
        CREATE POLICY users_own_accounts ON accounts
            FOR SELECT
            USING (
                owner_id IS NULL
                OR owner_id = NULLIF(current_setting('app.current_user_id', TRUE), '')::UUID
            );
    END IF;
END $$;

-- =============================================================================
-- PART 6: TRANSFER ORDERS POLICIES
-- =============================================================================

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'transfer_orders' AND policyname = 'service_orders_full_access'
    ) THEN
        CREATE POLICY service_orders_full_access ON transfer_orders
            FOR ALL
            USING (current_user IN ('postgres', 'service', 'admin', 'migration'))
            WITH CHECK (current_user IN ('postgres', 'service', 'admin', 'migration'));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'transfer_orders' AND policyname = 'users_own_orders'
    ) THEN
        CREATE POLICY users_own_orders ON transfer_orders
            FOR SELECT
            USING (
                customer_id = NULLIF(current_setting('app.current_user_id', TRUE), '')::UUID
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'transfer_orders' AND policyname = 'users_insert_orders'
    ) THEN
        CREATE POLICY users_insert_orders ON transfer_orders
            FOR INSERT
            WITH CHECK (
                customer_id = NULLIF(current_setting('app.current_user_id', TRUE), '')::UUID
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'transfer_orders' AND policyname = 'users_update_orders'
    ) THEN
        CREATE POLICY users_update_orders ON transfer_orders
            FOR UPDATE
            USING (
                customer_id = NULLIF(current_setting('app.current_user_id', TRUE), '')::UUID
            );
    END IF;
END $$;

-- =============================================================================
-- PART 7: LEDGER POLICIES (via transfer_id = order.id – alle 3 txs)
-- =============================================================================

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'ledger_transactions' AND policyname = 'service_ledger_tx_full_access'
    ) THEN
        CREATE POLICY service_ledger_tx_full_access ON ledger_transactions
            FOR ALL
            USING (current_user IN ('postgres', 'service', 'admin', 'migration'))
            WITH CHECK (current_user IN ('postgres', 'service', 'admin', 'migration'));
    END IF;

    -- Drop broken policy if someone applied draft that used transaction_id only
    IF EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'ledger_transactions' AND policyname = 'users_own_ledger_tx'
    ) THEN
        DROP POLICY users_own_ledger_tx ON ledger_transactions;
    END IF;

    CREATE POLICY users_own_ledger_tx ON ledger_transactions
        FOR SELECT
        USING (
            EXISTS (
                SELECT 1 FROM transfer_orders o
                WHERE o.id = ledger_transactions.transfer_id
                  AND o.customer_id = NULLIF(current_setting('app.current_user_id', TRUE), '')::UUID
            )
        );

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'ledger_entries' AND policyname = 'service_ledger_entries_full_access'
    ) THEN
        CREATE POLICY service_ledger_entries_full_access ON ledger_entries
            FOR ALL
            USING (current_user IN ('postgres', 'service', 'admin', 'migration'))
            WITH CHECK (current_user IN ('postgres', 'service', 'admin', 'migration'));
    END IF;

    IF EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'ledger_entries' AND policyname = 'users_own_ledger_entries'
    ) THEN
        DROP POLICY users_own_ledger_entries ON ledger_entries;
    END IF;

    CREATE POLICY users_own_ledger_entries ON ledger_entries
        FOR SELECT
        USING (
            EXISTS (
                SELECT 1
                FROM ledger_transactions t
                JOIN transfer_orders o ON o.id = t.transfer_id
                WHERE t.id = ledger_entries.transaction_id
                  AND o.customer_id = NULLIF(current_setting('app.current_user_id', TRUE), '')::UUID
            )
        );
END $$;

-- =============================================================================
-- PART 8: DAILY BALANCES + SECURITY EVENTS
-- =============================================================================

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'daily_balances' AND policyname = 'service_daily_balances_full_access'
    ) THEN
        CREATE POLICY service_daily_balances_full_access ON daily_balances
            FOR ALL
            USING (current_user IN ('postgres', 'service', 'admin', 'migration'));
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'daily_balances' AND policyname = 'users_own_daily_balances'
    ) THEN
        CREATE POLICY users_own_daily_balances ON daily_balances
            FOR SELECT
            USING (
                EXISTS (
                    SELECT 1 FROM accounts a
                    WHERE a.id = daily_balances.account_id
                      AND (
                          a.owner_id IS NULL
                          OR a.owner_id = NULLIF(current_setting('app.current_user_id', TRUE), '')::UUID
                      )
                )
            );
    END IF;

    IF NOT EXISTS (
        SELECT 1 FROM pg_policies
        WHERE tablename = 'security_events' AND policyname = 'service_security_events_full_access'
    ) THEN
        CREATE POLICY service_security_events_full_access ON security_events
            FOR ALL
            USING (current_user IN ('postgres', 'service', 'admin', 'migration'))
            WITH CHECK (current_user IN ('postgres', 'service', 'admin', 'migration'));
    END IF;
END $$;

-- =============================================================================
-- PART 9: SECURITY DASHBOARD VIEW
-- =============================================================================

CREATE OR REPLACE VIEW security_dashboard AS
SELECT
    COUNT(*) AS total_events,
    COUNT(*) FILTER (WHERE created_at > NOW() - INTERVAL '1 hour') AS events_last_hour,
    COUNT(*) FILTER (WHERE event_type = 'failed_auth') AS failed_auth_attempts,
    COUNT(*) FILTER (WHERE event_type = 'suspicious_activity') AS suspicious_events,
    COUNT(*) FILTER (WHERE event_type = 'rate_limit_exceeded') AS rate_limit_exceeded,
    COUNT(*) FILTER (WHERE event_type IN ('api_key_invalid', 'api_key_missing')) AS invalid_api_keys
FROM security_events;

GRANT SELECT ON security_dashboard TO service;

COMMIT;

-- =============================================================================
-- POST-MIGRATION VERIFICATION (psql)
-- =============================================================================

\echo ''
\echo '========================================'
\echo 'RLS STATUS'
\echo '========================================'

SELECT
    tablename,
    rowsecurity AS rls_enabled
FROM pg_tables
WHERE schemaname = 'public'
  AND tablename IN (
      'accounts', 'transfer_orders', 'ledger_transactions',
      'ledger_entries', 'daily_balances', 'security_events'
  )
ORDER BY tablename;

\echo ''
\echo '========================================'
\echo 'RLS POLICIES'
\echo '========================================'

SELECT tablename, policyname, cmd
FROM pg_policies
WHERE tablename IN (
    'accounts', 'transfer_orders', 'ledger_transactions',
    'ledger_entries', 'daily_balances', 'security_events'
)
ORDER BY tablename, policyname;

\echo ''
\echo '========================================'
\echo '✅ SECURITY MIGRATION 005 COMPLETE'
\echo '========================================'
\echo 'Created: security_events, log_security_event(), RLS policies'
\echo 'Created role: service (CHANGE PASSWORD!)'
\echo 'ALTER ROLE service PASSWORD ''<strong-password>'';'
\echo 'API .env: DB_USER=service'
\echo 'Check: SELECT * FROM security_dashboard;'
\echo '========================================'
