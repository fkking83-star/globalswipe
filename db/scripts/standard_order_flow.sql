-- =============================================================================
-- GLOBALSWIPE v3.1 – STANDARD ORDER FLOW
-- =============================================================================
-- Version: 3.1.0
-- 
-- INDEHOLDER:
--   1. Prisberegning
--   2. Opret order (server-priced)
--   3. Bogfør i ledger (funding → fx → payout)
--   4. Balance deltas
--   5. Status check
--   6. GET handler (simplificeret – ledger kun når SETTLED)
--   7. Ledger inspection (summary + detail)
--   8. Invariant check (fx er primary)
-- =============================================================================
\echo ''
\echo 'STANDARD ORDER FLOW (1000 DKK, BANK_INSTANT)'
\echo '========================================'
-- 1. PRISBEREGNING
\echo 'STEP 1: Price calculation'
SELECT * FROM calculate_transfer_price(
    1000.00,
    (SELECT id FROM corridors LIMIT 1),
    (SELECT id FROM payment_methods WHERE method_code = 'BANK_INSTANT')
);
-- 2. OPRET ORDER
\echo ''
\echo 'STEP 2: Create order (PENDING)'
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
    send_amount_dkk, receive_amount_usd, exchange_rate,
    flat_fee_dkk, surcharge_dkk, total_dkk_charged
FROM price
RETURNING id AS order_id_std;
\gset
SELECT id, status, send_amount_dkk, receive_amount_usd, total_dkk_charged 
FROM transfer_orders 
WHERE id = :'order_id_std'::uuid;
-- 3. BOGFØR
\echo ''
\echo 'STEP 3: Book order (funding → fx → payout)'
SELECT * FROM create_ledger_from_order(:'order_id_std'::uuid);
-- 4. DELTAS
\echo ''
\echo 'STEP 4: Balance deltas'
SELECT * FROM get_order_balance_delta(:'order_id_std'::uuid);
-- 5. STATUS
\echo ''
\echo 'STEP 5: Order status after booking'
SELECT id, status, send_amount_dkk, receive_amount_usd, total_dkk_charged
FROM transfer_orders WHERE id = :'order_id_std'::uuid;
-- 6. GET HANDLER
\echo ''
\echo 'STEP 6: GET handler (full order with ledger)'
SELECT
    o.id,
    o.customer_id        AS "customerId",
    o.corridor_id        AS "corridorId",
    o.payment_method_id  AS "paymentMethodId",
    pm.method_code       AS "paymentMethod",
    o.send_amount_dkk    AS "sendAmountDkk",
    o.receive_amount_usd AS "receiveAmountUsd",
    o.exchange_rate_used AS "exchangeRateUsed",
    o.flat_fee_dkk       AS "flatFeeDkk",
    o.surcharge_dkk      AS "surchargeDkk",
    o.total_dkk_charged  AS "totalDkkCharged",
    o.status,
    o.transaction_id     AS "transactionId",
    o.created_at         AS "createdAt",
    o.updated_at         AS "updatedAt",
    CASE
        WHEN o.status = 'SETTLED' THEN
            JSONB_BUILD_OBJECT(
                'fundingTxId', o.metadata->>'funding_tx_id',
                'fxTxId',      o.metadata->>'fx_tx_id',
                'payoutTxId',  o.metadata->>'payout_tx_id'
            )
        ELSE NULL
    END AS ledger
FROM transfer_orders o
LEFT JOIN payment_methods pm ON pm.id = o.payment_method_id
WHERE o.id = :'order_id_std'::uuid;
-- 7. LEDGER INSPECTION
\echo ''
\echo 'STEP 7a: Summary (3 txs, total_amount = 0)'
SELECT 
    t.id AS tx_id, 
    t.kind, 
    t.description,
    COUNT(e.id) AS entry_count, 
    SUM(e.amount) AS total_amount
FROM ledger_transactions t
JOIN ledger_entries e ON e.transaction_id = t.id
WHERE t.transfer_id = :'order_id_std'::uuid
GROUP BY t.id, t.kind, t.description
ORDER BY t.created_at;
\echo ''
\echo 'STEP 7b: Detail entries (9 rows expected)'
SELECT 
    t.kind,
    a.code AS account,
    a.currency,
    e.amount / 100.0 AS amount_major
FROM ledger_transactions t
JOIN ledger_entries e ON e.transaction_id = t.id
JOIN accounts a ON a.id = e.account_id
WHERE t.transfer_id = :'order_id_std'::uuid
ORDER BY t.created_at, a.code;
-- 8. INVARIANT CHECK
\echo ''
\echo 'STEP 8: Invariant check (fx tx = primary tx)'
SELECT 
    o.transaction_id = o.metadata->>'fx_tx_id' AS fx_is_primary
FROM transfer_orders o 
WHERE id = :'order_id_std'::uuid;
\echo ''
\echo 'Standard order flow complete'
\echo 'Order ID: :order_id_std'
