-- =============================================================================
-- GLOBALSWIPE v3.1 – MONITORING QUERIES
-- =============================================================================
-- Kør: psql -U <user> -d <database> -f db/scripts/monitoring.sql
-- =============================================================================

\echo '========================================'
\echo 'SYSTEM HEALTH'
\echo '========================================'
SELECT * FROM system_health;

\echo ''
\echo '========================================'
\echo 'DAILY REVENUE (last 30 days)'
\echo '========================================'
SELECT *
FROM daily_revenue
WHERE date >= CURRENT_DATE - INTERVAL '30 days'
ORDER BY date DESC, kind, account_code;

\echo ''
\echo '========================================'
\echo 'ANOMALIES (open)'
\echo '========================================'
SELECT id, detected_at, severity, category, description
FROM anomalies
WHERE resolved_at IS NULL
ORDER BY detected_at DESC
LIMIT 20;

\echo ''
\echo '========================================'
\echo 'EVENTS (latest pending/failed)'
\echo '========================================'
SELECT id, event_type, status, retry_count, created_at, last_error
FROM events
WHERE status IN ('pending', 'retry', 'failed')
ORDER BY created_at DESC
LIMIT 20;

\echo ''
\echo '========================================'
\echo 'LATEST ORDERS'
\echo '========================================'
SELECT
    id,
    status,
    send_amount_dkk,
    receive_amount_usd,
    total_dkk_charged,
    created_at,
    updated_at
FROM transfer_orders
ORDER BY created_at DESC
LIMIT 20;

\echo ''
\echo '========================================'
\echo 'DAILY VOLUME (last 30 days)'
\echo '========================================'
SELECT
    date(created_at) AS order_date,
    COUNT(*) AS order_count,
    COUNT(*) FILTER (WHERE status = 'SETTLED') AS settled_count,
    SUM(send_amount_dkk) AS total_send_dkk,
    SUM(total_dkk_charged) AS total_charged_dkk
FROM transfer_orders
WHERE created_at >= CURRENT_DATE - INTERVAL '30 days'
GROUP BY date(created_at)
ORDER BY order_date DESC;

\echo ''
\echo '========================================'
\echo 'TABLE SIZES'
\echo '========================================'
SELECT * FROM get_table_sizes()
ORDER BY total_size_mb DESC
LIMIT 20;

\echo ''
\echo '========================================'
\echo 'UNMATCHED CLEARING POSITIONS'
\echo '========================================'
SELECT * FROM unmatched_clearing_positions;
