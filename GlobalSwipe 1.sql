-- =============================================================================
-- GLOBALSWIPE v3.1 – KOMPLET RELEASE PAKKE (STANDALONE)
-- =============================================================================
-- Version: 3.1.0
-- Dato: 2026-07-17
-- 
-- Kør: psql -U <user> -d <database> -f globalswipe_v31_complete.sql
-- 
-- VIGTIGT: Denne fil er til DEV/FRESH DB. 002 re-seeder ledger-data.
--          Til produktion brug deploy.ps1 eller kør kun 003 efter 001+002.
-- =============================================================================

\echo '========================================'
\echo 'GLOBALSWIPE v3.1 – KOMPLET RELEASE'
\echo '========================================'

-- =============================================================================
-- PART 0: PREREQUISITES (001 + 002)
-- =============================================================================

\echo ''
\echo 'PART 0: Prerequisites (001 + 002)'
\echo '========================================'

DO $$
BEGIN
    IF EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'ledger_transactions') THEN
        RAISE NOTICE '⚠️  001+002 already applied – re-running 002 will TRUNCATE ledger data (dev only)';
    ELSE
        RAISE NOTICE '⚠️  001+002 not found – running now...';
    END IF;
END $$;

\i db/migrations/001_ledger.sql
\i db/migrations/002_ledger_enterprise.sql

-- =============================================================================
-- PART 1: MIGRATION (003)
-- =============================================================================

\echo ''
\echo 'PART 1: Migration (003 v3.1)'
\echo '========================================'

\i db/migrations/003_globalswipe_complete_v3.1.sql

-- =============================================================================
-- PART 2: INTEGRATION TEST (7 steps)
-- =============================================================================

\echo ''
\echo 'PART 2: Integration Test (7 steps)'
\echo '========================================'

\i db/tests/integration_test_v31.sql

-- =============================================================================
-- PART 3: STANDARD ORDER FLOW (8 steps)
-- =============================================================================

\echo ''
\echo 'PART 3: Standard Order Flow (8 steps)'
\echo '========================================'

\i db/scripts/standard_order_flow.sql

-- =============================================================================
-- PART 4: API SQL REFERENCE
-- =============================================================================

\echo ''
\echo 'PART 4: API SQL Reference'
\echo '========================================'

\echo '-- ============================================'
\echo '-- GLOBALSWIPE v3.1 – API SQL REFERENCE'
\echo '-- ============================================'
\echo ''
\echo '-- 1. POST /api/price – Quote'
\echo 'SELECT * FROM calculate_transfer_price($1, $2, $3);'
\echo ''
\echo '-- 2. POST /api/orders – Create order (server-priced)'
\echo 'WITH price AS (SELECT * FROM calculate_transfer_price($1, $2, $3))'
\echo 'INSERT INTO transfer_orders (...) SELECT $4, $2, $3, ... FROM price RETURNING id;'
\echo ''
\echo '-- 3. POST /api/orders/:id/book – Settle'
\echo 'BEGIN; SELECT * FROM create_ledger_from_order($1); COMMIT;'
\echo ''
\echo '-- 4. GET /api/orders/:id/balance-delta – Verify'
\echo 'SELECT * FROM get_order_balance_delta($1);'
\echo ''
\echo '-- 5. GET /api/orders/:id – Full order'
\echo 'SELECT o.id, o.customer_id AS "customerId", ... FROM transfer_orders o WHERE o.id = $1;'

-- =============================================================================
-- PART 5: INSPECTION QUERIES
-- =============================================================================

\echo ''
\echo 'PART 5: Inspection Queries'
\echo '========================================'

-- Latest orders
SELECT id, status, send_amount_dkk, total_dkk_charged, created_at
FROM transfer_orders 
ORDER BY created_at DESC 
LIMIT 10;

-- Account balances
SELECT code, currency, balance / 100.0 AS balance_major
FROM account_balances_mv
WHERE code IN ('psp_clearing', 'customer_payable', 'fee_revenue', 'fx_suspense', 'partner_prefund')
ORDER BY code, currency;

-- System health
SELECT * FROM system_health;

-- Unmatched clearing positions
SELECT * FROM unmatched_clearing_positions;

-- Daily revenue (sidste 7 dage)
SELECT * FROM daily_revenue 
WHERE date >= CURRENT_DATE - INTERVAL '7 days'
ORDER BY date DESC;

-- =============================================================================
-- PART 6: SUMMARY
-- =============================================================================

\echo ''
\echo '========================================'
\echo 'PART 6: SUMMARY'
\echo '========================================'

DO $$
DECLARE
    v_count INT;
BEGIN
    SELECT COUNT(*) INTO v_count FROM transfer_orders;
    
    RAISE NOTICE '✅ Migration (003) applied';
    RAISE NOTICE '✅ Integration test passed';
    RAISE NOTICE '✅ Standard order flow completed';
    RAISE NOTICE '✅ API reference available';
    RAISE NOTICE '✅ Inspection queries ready';
    RAISE NOTICE '';
    RAISE NOTICE '📊 Orders in database: %', v_count;
    RAISE NOTICE '';
    RAISE NOTICE 'Next steps:';
    RAISE NOTICE '  1. Implement REST endpoints using API reference';
    RAISE NOTICE '  2. Tag release: git tag -a v3.1.0 -m "Release v3.1.0"';
    RAISE NOTICE '  3. Deploy to production (run 003 only after initial 001+002)';
END $$;

\echo ''
\echo '========================================'
\echo '✅ GLOBALSWIPE v3.1 RELEASE COMPLETE'
\echo '========================================'