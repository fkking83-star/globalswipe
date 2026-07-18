-- =============================================================================
-- GLOBALSWIPE v3.1 – TILFØJ ALLE BETALINGSMETODER (IDEMPOTENT)
-- =============================================================================
-- Version: 3.1.1
-- Dato: 2026-07-18
-- Forudsætning: 003_globalswipe_complete_v3.1.sql
-- =============================================================================

BEGIN;

-- =============================================================================
-- PART 1: ALLE BETALINGSMETODER
-- =============================================================================

INSERT INTO payment_methods (method_code, display_name, surcharge_percentage) VALUES
    ('BANK_INSTANT', 'Bank Straksoverførsel (Open Banking)', 0.0000),
    ('CARD_CREDIT', 'Visa / Mastercard (Stripe)', 0.0150),
    ('MOBILE_PAY', 'MobilePay', 0.0000),
    ('APPLE_PAY', 'Apple Pay', 0.0100),
    ('GOOGLE_PAY', 'Google Pay', 0.0100),
    ('PAYPAL', 'PayPal', 0.0200),
    ('KLARNA', 'Klarna (Betal senere)', 0.0150),
    ('VIABILL', 'ViaBill (Faktura)', 0.0150),
    ('SWISH', 'Swish (Sverige)', 0.0000),
    ('VIPPS', 'Vipps (Norge)', 0.0000),
    ('P24', 'Przelewy24 (Polen)', 0.0050),
    ('IDEAL', 'iDEAL (Holland)', 0.0050),
    ('BANCONTACT', 'Bancontact (Belgien)', 0.0050),
    ('EPS', 'EPS (Østrig)', 0.0050),
    ('MULTIBANCO', 'Multibanco (Portugal)', 0.0050),
    ('TRUSTLY', 'Trustly (Open Banking)', 0.0000),
    ('REVOLUT', 'Revolut Pay', 0.0100),
    ('WISE', 'Wise (TransferWise)', 0.0050)
ON CONFLICT (method_code) DO NOTHING;

-- =============================================================================
-- PART 2: FEE STRUCTURES FOR ALLE METODER – ALLE KORRIDORER
-- =============================================================================

INSERT INTO fee_structures (corridor_id, payment_method_id, flat_fee, min_amount, max_amount)
SELECT
    c.id AS corridor_id,
    pm.id AS payment_method_id,
    CASE
        WHEN pm.method_code IN ('BANK_INSTANT', 'TRUSTLY', 'SWISH', 'VIPPS') THEN 5.00
        WHEN pm.method_code IN ('MOBILE_PAY') THEN 4.00
        WHEN pm.method_code IN ('APPLE_PAY', 'GOOGLE_PAY', 'REVOLUT') THEN 6.00
        WHEN pm.method_code IN ('PAYPAL', 'WISE') THEN 8.00
        WHEN pm.method_code IN ('CARD_CREDIT', 'KLARNA', 'VIABILL') THEN 9.00
        ELSE 7.00
    END AS flat_fee,
    0 AS min_amount,
    5000.00 AS max_amount
FROM corridors c
CROSS JOIN payment_methods pm
WHERE c.is_active = TRUE
  AND pm.is_active = TRUE
  AND NOT EXISTS (
      SELECT 1 FROM fee_structures fs
      WHERE fs.corridor_id = c.id
        AND fs.payment_method_id = pm.id
  );

-- =============================================================================
-- PART 3: OPDATERET SEED FUNKTION
-- =============================================================================

CREATE OR REPLACE FUNCTION seed_all_payment_methods()
RETURNS BOOLEAN AS $$
DECLARE
    v_count INT;
BEGIN
    SELECT COUNT(*) INTO v_count
    FROM payment_methods
    WHERE method_code NOT IN ('BANK_INSTANT', 'CARD_CREDIT', 'MOBILE_PAY');

    IF v_count > 0 THEN
        RAISE NOTICE '✅ Payment methods already seeded – ensuring fee structures';
    ELSE
        INSERT INTO payment_methods (method_code, display_name, surcharge_percentage) VALUES
            ('APPLE_PAY', 'Apple Pay', 0.0100),
            ('GOOGLE_PAY', 'Google Pay', 0.0100),
            ('PAYPAL', 'PayPal', 0.0200),
            ('KLARNA', 'Klarna (Betal senere)', 0.0150),
            ('VIABILL', 'ViaBill (Faktura)', 0.0150),
            ('SWISH', 'Swish (Sverige)', 0.0000),
            ('VIPPS', 'Vipps (Norge)', 0.0000),
            ('P24', 'Przelewy24 (Polen)', 0.0050),
            ('IDEAL', 'iDEAL (Holland)', 0.0050),
            ('BANCONTACT', 'Bancontact (Belgien)', 0.0050),
            ('EPS', 'EPS (Østrig)', 0.0050),
            ('MULTIBANCO', 'Multibanco (Portugal)', 0.0050),
            ('TRUSTLY', 'Trustly (Open Banking)', 0.0000),
            ('REVOLUT', 'Revolut Pay', 0.0100),
            ('WISE', 'Wise (TransferWise)', 0.0050)
        ON CONFLICT (method_code) DO NOTHING;
    END IF;

    INSERT INTO fee_structures (corridor_id, payment_method_id, flat_fee, min_amount, max_amount)
    SELECT
        c.id AS corridor_id,
        pm.id AS payment_method_id,
        CASE
            WHEN pm.method_code IN ('BANK_INSTANT', 'TRUSTLY', 'SWISH', 'VIPPS') THEN 5.00
            WHEN pm.method_code IN ('MOBILE_PAY') THEN 4.00
            WHEN pm.method_code IN ('APPLE_PAY', 'GOOGLE_PAY', 'REVOLUT') THEN 6.00
            WHEN pm.method_code IN ('PAYPAL', 'WISE') THEN 8.00
            WHEN pm.method_code IN ('CARD_CREDIT', 'KLARNA', 'VIABILL') THEN 9.00
            ELSE 7.00
        END AS flat_fee,
        0 AS min_amount,
        5000.00 AS max_amount
    FROM corridors c
    CROSS JOIN payment_methods pm
    WHERE c.is_active = TRUE
      AND pm.is_active = TRUE
      AND NOT EXISTS (
          SELECT 1 FROM fee_structures fs
          WHERE fs.corridor_id = c.id
            AND fs.payment_method_id = pm.id
      );

    RAISE NOTICE '✅ All payment methods seeded successfully!';
    RAISE NOTICE '   - Total methods: %', (SELECT COUNT(*) FROM payment_methods);
    RETURN TRUE;
END;
$$ LANGUAGE plpgsql;

SELECT seed_all_payment_methods();

COMMIT;

\echo ''
\echo '========================================'
\echo 'ALLE BETALINGSMETODER'
\echo '========================================'

SELECT
    method_code,
    display_name,
    surcharge_percentage * 100 AS surcharge_percent
FROM payment_methods
ORDER BY method_code;

\echo ''
\echo '========================================'
\echo '✅ MIGRATION 004 COMPLETE'
\echo '========================================'
