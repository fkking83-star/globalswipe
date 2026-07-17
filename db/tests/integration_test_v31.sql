-- =============================================================================
-- INTEGRATION TEST – GLOBALSWIPE COMPLETE v3.1
-- =============================================================================
-- Kør med: psql -U <user> -d <database> -f db/tests/integration_test_v31.sql
-- 
-- PASS/FAIL CHECKLIST:
--   ✅ Step 1: 3 pricing rows
--   ✅ Step 2: total_dkk_charged = 1009.00
--   ✅ Step 3: RETURNING id → one UUID, status PENDING
--   ✅ Step 4: 3 rows (funding, fx, payout)
--   ✅ Step 5: net_minor = 0 for each kind/currency
--   ✅ Step 6: 9 rows med korrekte accounts og fortegn
--   ✅ Step 7: Deltas matcher expected table
-- =============================================================================
\echo '========================================'
\echo 'STEP 1: Price catalog'
\echo '========================================'
SELECT * FROM v_calculate_transfers;
\echo ''
\echo '========================================'
\echo 'STEP 2: Price calculator (1000 DKK, BANK_INSTANT)'
\echo '========================================'
SELECT * FROM calculate_transfer_price(
    1000.00, 
    (SELECT id FROM corridors LIMIT 1),
    (SELECT id FROM payment_methods WHERE method_code = 'BANK_INSTANT')
);
\echo ''
\echo '========================================'
\echo 'STEP 3: Create order from calculator (RETURNING id)'
\echo '========================================'
WITH price AS (
    SELECT * FROM calculate_transfer_price(
        1000.00, 
        (SELECT id FROM corridors LIMIT 1),
        (SELECT id FROM payment_methods WHERE method_code = 'BANK_INSTANT')
    )
)
INSERT INTO transfer_orders (
    customer_id, corridor_id, payment_method_id,
    send_amount_dkk, receive_amount_usd, exchange_rate_used,
    flat_fee_dkk, surcharge_dkk, total_dkk_charged
)
SELECT 
    gen_random_uuid(),
    (SELECT id FROM corridors LIMIT 1),
    (SELECT id FROM payment_methods WHERE method_code = 'BANK_INSTANT'),
    send_amount_dkk,
    receive_amount_usd,
    exchange_rate,
    flat_fee_dkk,
    surcharge_dkk,
    total_dkk_charged
FROM price
RETURNING id AS order_id;
\gset
\echo 'Order created with ID: :order_id'
SELECT id, status, send_amount_dkk, receive_amount_usd, total_dkk_charged 
FROM transfer_orders 
WHERE id = :'order_id'::uuid;
\echo ''
\echo '========================================'
\echo 'STEP 4: Book order in ledger (3 transactions)'
\echo '========================================'
SELECT * FROM create_ledger_from_order(:'order_id'::uuid);
\echo ''
\echo '========================================'
\echo 'STEP 5: Per-kind, per-currency balance (net_minor = 0)'
\echo '========================================'
SELECT 
    t.kind, 
    e.currency, 
    SUM(e.amount) AS net_minor
FROM ledger_transactions t
JOIN ledger_entries e ON e.transaction_id = t.id
WHERE t.transfer_id = :'order_id'::uuid
GROUP BY t.id, t.kind, e.currency
ORDER BY t.kind, e.currency;
\echo ''
\echo '========================================'
\echo 'STEP 6: Detailed entry history (9 rows expected)'
\echo '========================================'
SELECT 
    t.kind,
    a.code AS account,
    a.currency,
    e.amount / 100.0 AS amount_major
FROM ledger_transactions t
JOIN ledger_entries e ON e.transaction_id = t.id
JOIN accounts a ON a.id = e.account_id
WHERE t.transfer_id = :'order_id'::uuid
ORDER BY t.created_at, a.code;
\echo ''
\echo '========================================'
\echo 'STEP 7: Balance delta (inkrementel effekt af denne order)'
\echo '========================================'
SELECT * FROM get_order_balance_delta(:'order_id'::uuid);
\echo ''
\echo '========================================'
\echo 'EXPECTED RESULTS FOR STEP 7'
\echo '========================================'
\echo 'code               | currency | delta_major'
\echo '-------------------+----------+------------'
\echo 'psp_clearing       | DKK      | +1009.00'
\echo 'fee_revenue        | DKK      | -9.00'
\echo 'customer_payable   | DKK      | -2000.00'
\echo 'fx_suspense        | DKK      | +1000.00'
\echo 'customer_payable   | USD      | -287.42'
\echo 'fx_suspense        | USD      | +143.71'
\echo 'partner_prefund    | USD      | +143.71'
\echo ''
\echo 'Note: Disse er DELTAS (inkrementelle ændringer)'
\echo 'Hvis 002 seed er kørt, indeholder balances også seed-data'
\echo '========================================'
\echo ''
\echo '========================================'
