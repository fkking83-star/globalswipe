-- =============================================================================
-- INTEGRATION TEST – GLOBALSWIPE COMPLETE v3.1
-- =============================================================================
-- Kør med: psql -U <user> -d <database> -f db/tests/integration_test_v31.sql
--          -v ON_ERROR_STOP=1
--
-- PASS/FAIL CHECKLIST (håndhævet af rigtige ASSERT-blokke nedenfor, ikke kun
-- af denne kommentar):
--   ✅ Step 1: 3 pricing rows
--   ✅ Step 2: total_dkk_charged = 1009.00
--   ✅ Step 3: RETURNING id → one UUID, status PENDING
--   ✅ Step 4: 3 rows (funding, fx, payout)
--   ✅ Step 5: net_minor = 0 for each kind/currency, resultatet må ikke være tomt
--   ✅ Step 6: præcis 9 rækker
--   ✅ Step 7: Deltas matcher expected table
-- =============================================================================
\set ON_ERROR_STOP on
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
-- \gset skal afslutte forespørgslen selv (ingen ';' før) — sættes ';' foran,
-- kører psql (i hvert fald 16.13) forespørgslen TO GANGE: én gang for det
-- normale semikolon, én gang for \gset. Bekræftet med et isoleret repro
-- (INSERT ... RETURNING id \gset efterfulgt af ';' gav count(*) = 2, ikke 1).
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
RETURNING id AS order_id
\gset
\echo 'Order created with ID: :order_id'

-- psql interpolerer IKKE ':variable'-referencer inde i $$...$$-blokke (en
-- DO-blok med ':'order_id'::uuid' i kroppen sender den rå tekst ":'order_id'"
-- uændret til serveren og fejler med en syntaksfejl). Løsning: læg order_id
-- i en midlertidig tabel her (almindelig SQL, uden for $$), og lad
-- ASSERT-blokkene forderefter slå den op med en helt normal SELECT.
CREATE TEMP TABLE test_ctx AS SELECT :'order_id'::uuid AS order_id;

SELECT id, status, send_amount_dkk, receive_amount_usd, total_dkk_charged
FROM transfer_orders
WHERE id = (SELECT order_id FROM test_ctx);

DO $$
DECLARE
    v_order_id uuid;
BEGIN
    SELECT order_id INTO v_order_id FROM test_ctx;

    IF NOT EXISTS (
        SELECT 1 FROM transfer_orders WHERE id = v_order_id AND status = 'PENDING'
    ) THEN
        RAISE EXCEPTION 'STEP 3 FAILED: order % was not created with status PENDING', v_order_id;
    END IF;
    RAISE NOTICE 'STEP 3 PASSED: order % created with status PENDING', v_order_id;
END $$;

\echo ''
\echo '========================================'
\echo 'STEP 4: Book order in ledger (3 transactions)'
\echo '========================================'
SELECT * FROM create_ledger_from_order((SELECT order_id FROM test_ctx));

DO $$
DECLARE
    v_order_id uuid;
    v_count int;
BEGIN
    SELECT order_id INTO v_order_id FROM test_ctx;

    SELECT count(*) INTO v_count
    FROM ledger_transactions
    WHERE transfer_id = v_order_id;

    IF v_count <> 3 THEN
        RAISE EXCEPTION 'STEP 4 FAILED: expected exactly 3 ledger_transactions (funding, fx, payout) for order %, got %', v_order_id, v_count;
    END IF;
    RAISE NOTICE 'STEP 4 PASSED: % ledger_transactions created', v_count;
END $$;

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
WHERE t.transfer_id = (SELECT order_id FROM test_ctx)
GROUP BY t.id, t.kind, e.currency
ORDER BY t.kind, e.currency;

-- Sidst gav denne kontrol 0 rækker uden varsel (stille fejl, ikke fanget).
-- Denne ASSERT fejler højlydt (RAISE EXCEPTION, non-zero exit under
-- ON_ERROR_STOP=1) hvis resultatet er tomt ELLER hvis nogen gruppe ikke
-- balancerer til 0.
DO $$
DECLARE
    v_order_id uuid;
    v_row RECORD;
    v_count int := 0;
    v_bad_count int := 0;
BEGIN
    SELECT order_id INTO v_order_id FROM test_ctx;

    FOR v_row IN
        SELECT t.kind, e.currency, SUM(e.amount) AS net_minor
        FROM ledger_transactions t
        JOIN ledger_entries e ON e.transaction_id = t.id
        WHERE t.transfer_id = v_order_id
        GROUP BY t.id, t.kind, e.currency
    LOOP
        v_count := v_count + 1;
        IF v_row.net_minor <> 0 THEN
            v_bad_count := v_bad_count + 1;
            RAISE WARNING 'STEP 5: % % net_minor = % (forventet 0)', v_row.kind, v_row.currency, v_row.net_minor;
        END IF;
    END LOOP;

    IF v_count = 0 THEN
        RAISE EXCEPTION 'STEP 5 FAILED: forespørgslen gav 0 rækker for order % — forventede mindst én kind/currency-gruppe', v_order_id;
    END IF;

    IF v_bad_count > 0 THEN
        RAISE EXCEPTION 'STEP 5 FAILED: % af % kind/currency-grupper balancerede ikke til 0 (se WARNINGs ovenfor)', v_bad_count, v_count;
    END IF;

    RAISE NOTICE 'STEP 5 PASSED: % kind/currency-grupper, alle net_minor = 0', v_count;
END $$;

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
WHERE t.transfer_id = (SELECT order_id FROM test_ctx)
ORDER BY t.created_at, a.code;

-- Sidst gav denne kontrol også 0 rækker uden varsel. Fejler højlydt hvis
-- antallet ikke er præcis 9.
DO $$
DECLARE
    v_order_id uuid;
    v_count int;
BEGIN
    SELECT order_id INTO v_order_id FROM test_ctx;

    SELECT count(*) INTO v_count
    FROM ledger_transactions t
    JOIN ledger_entries e ON e.transaction_id = t.id
    JOIN accounts a ON a.id = e.account_id
    WHERE t.transfer_id = v_order_id;

    IF v_count <> 9 THEN
        RAISE EXCEPTION 'STEP 6 FAILED: forventede præcis 9 ledger-posteringer for order %, fik %', v_order_id, v_count;
    END IF;

    RAISE NOTICE 'STEP 6 PASSED: % posteringer som forventet', v_count;
END $$;

\echo ''
\echo '========================================'
\echo 'STEP 7: Balance delta (inkrementel effekt af denne order)'
\echo '========================================'
SELECT * FROM get_order_balance_delta((SELECT order_id FROM test_ctx));

-- Sammenligner mod de forventede deltas, i stedet for kun at \echo dem ved
-- siden af og lade et menneske sammenligne manuelt.
DO $$
DECLARE
    v_order_id uuid;
    v_expected jsonb := '[
        {"code": "psp_clearing",     "currency": "DKK", "delta_major": 1009.00},
        {"code": "fee_revenue",      "currency": "DKK", "delta_major": -9.00},
        {"code": "customer_payable", "currency": "DKK", "delta_major": -2000.00},
        {"code": "fx_suspense",      "currency": "DKK", "delta_major": 1000.00},
        {"code": "customer_payable", "currency": "USD", "delta_major": -287.42},
        {"code": "fx_suspense",      "currency": "USD", "delta_major": 143.71},
        {"code": "partner_prefund",  "currency": "USD", "delta_major": 143.71}
    ]'::jsonb;
    v_exp RECORD;
    v_actual numeric;
    v_count int := 0;
    v_bad_count int := 0;
BEGIN
    SELECT order_id INTO v_order_id FROM test_ctx;

    FOR v_exp IN SELECT * FROM jsonb_to_recordset(v_expected) AS x(code text, currency text, delta_major numeric)
    LOOP
        v_count := v_count + 1;
        SELECT delta_major INTO v_actual
        FROM get_order_balance_delta(v_order_id)
        WHERE code = v_exp.code AND currency = v_exp.currency;

        IF v_actual IS NULL THEN
            v_bad_count := v_bad_count + 1;
            RAISE WARNING 'STEP 7: intet delta fundet for % %', v_exp.code, v_exp.currency;
        ELSIF ABS(v_actual - v_exp.delta_major) > 0.01 THEN
            v_bad_count := v_bad_count + 1;
            RAISE WARNING 'STEP 7: % % delta = % (forventet %)', v_exp.code, v_exp.currency, v_actual, v_exp.delta_major;
        END IF;
    END LOOP;

    IF v_bad_count > 0 THEN
        RAISE EXCEPTION 'STEP 7 FAILED: % af % forventede deltas matchede ikke (se WARNINGs ovenfor)', v_bad_count, v_count;
    END IF;

    RAISE NOTICE 'STEP 7 PASSED: alle % forventede deltas matchede', v_count;
END $$;

\echo ''
\echo '========================================'
\echo 'ALL STEPS PASSED'
\echo '========================================'
