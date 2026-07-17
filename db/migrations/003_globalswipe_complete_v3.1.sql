-- =============================================================================
-- GLOBALSWIPE COMPLETE v3.1 – PRODUKTIONSKLAR (IDEMPOTENT)
-- =============================================================================
-- Version: 3.1.0
-- Kræver: PostgreSQL 15+
-- Forudsætning: 001_ledger.sql og 002_ledger_enterprise.sql er kørt
-- 
-- INDEHOLDER:
--   1-10: Priser, ordrer, ledger integration (idempotent)
--   11: get_order_balance_delta() – hjælpefunktion til test
-- =============================================================================
BEGIN;
-- =============================================================================
-- PART 1: BASE DATA – LANDE & VALUTAER
-- =============================================================================
CREATE TABLE IF NOT EXISTS countries (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    iso_code VARCHAR(2) NOT NULL UNIQUE,
    name VARCHAR(100) NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW()
);
CREATE TABLE IF NOT EXISTS currencies (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    code VARCHAR(3) NOT NULL UNIQUE,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    CONSTRAINT currency_code_check CHECK (code ~ '^[A-Z]{3}$')
);
CREATE TABLE IF NOT EXISTS corridors (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    pay_in_country_id UUID REFERENCES countries(id),
    pay_out_country_id UUID REFERENCES countries(id),
    pay_in_currency_id UUID REFERENCES currencies(id),
    pay_out_currency_id UUID REFERENCES currencies(id),
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE(pay_in_country_id, pay_out_country_id)
);
CREATE INDEX IF NOT EXISTS countries_iso ON countries (iso_code);
CREATE INDEX IF NOT EXISTS currencies_code ON currencies (code);
CREATE INDEX IF NOT EXISTS corridors_in ON corridors (pay_in_country_id);
CREATE INDEX IF NOT EXISTS corridors_out ON corridors (pay_out_country_id);
-- =============================================================================
-- PART 2: BETALINGSMETODER & SURCHARGE
-- =============================================================================
CREATE TABLE IF NOT EXISTS payment_methods (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    method_code VARCHAR(50) NOT NULL UNIQUE,
    display_name VARCHAR(100) NOT NULL,
    surcharge_percentage NUMERIC(5,4) NOT NULL DEFAULT 0.0000,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    CONSTRAINT surcharge_check CHECK (surcharge_percentage >= 0 AND surcharge_percentage < 1)
);
INSERT INTO payment_methods (method_code, display_name, surcharge_percentage) VALUES 
    ('BANK_INSTANT', 'Bank Straksoverførsel (Open Banking)', 0.0000),
    ('CARD_CREDIT', 'Visa / Mastercard (Stripe)', 0.0150),
    ('MOBILE_PAY', 'MobilePay', 0.0000)
ON CONFLICT (method_code) DO NOTHING;
-- =============================================================================
-- PART 3: SPREAD CONFIG
-- =============================================================================
CREATE TABLE IF NOT EXISTS spread_configs (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    pay_in_currency_id UUID REFERENCES currencies(id),
    pay_out_currency_id UUID REFERENCES currencies(id),
    spread_percentage NUMERIC(5,4) NOT NULL,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW(),
    UNIQUE(pay_in_currency_id, pay_out_currency_id),
    CONSTRAINT spread_positive CHECK (spread_percentage > 0 AND spread_percentage < 1)
);
-- Funktion til updated_at (hvis ikke allerede findes)
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = NOW();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;
-- IDEMPOTENT trigger
DROP TRIGGER IF EXISTS trg_spread_updated_at ON spread_configs;
CREATE TRIGGER trg_spread_updated_at
    BEFORE UPDATE ON spread_configs
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();
-- =============================================================================
-- PART 4: FEE STRUCTURES (med UNIQUE constraint)
-- =============================================================================
CREATE TABLE IF NOT EXISTS fee_structures (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    corridor_id UUID REFERENCES corridors(id) ON DELETE CASCADE,
    payment_method_id UUID REFERENCES payment_methods(id),
    fee_type VARCHAR(20) DEFAULT 'FLAT',
    flat_fee NUMERIC(10,2) NOT NULL,
    min_amount NUMERIC(10,2) NOT NULL DEFAULT 0,
    max_amount NUMERIC(10,2) NOT NULL DEFAULT 999999999.99,
    is_active BOOLEAN DEFAULT TRUE,
    created_at TIMESTAMPTZ DEFAULT NOW(),
    updated_at TIMESTAMPTZ DEFAULT NOW(),
    CONSTRAINT fee_positive CHECK (flat_fee >= 0),
    CONSTRAINT fee_range CHECK (min_amount <= max_amount)
);
-- Tilføj UNIQUE constraint hvis den ikke findes
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint 
        WHERE conname = 'fee_structures_unique'
    ) THEN
        ALTER TABLE fee_structures ADD CONSTRAINT fee_structures_unique UNIQUE (corridor_id, payment_method_id);
    END IF;
END;
$$;
CREATE INDEX IF NOT EXISTS fee_structures_corridor ON fee_structures (corridor_id);
CREATE INDEX IF NOT EXISTS fee_structures_method ON fee_structures (payment_method_id);
-- IDEMPOTENT trigger
DROP TRIGGER IF EXISTS trg_fee_updated_at ON fee_structures;
CREATE TRIGGER trg_fee_updated_at
    BEFORE UPDATE ON fee_structures
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();
-- =============================================================================
-- PART 5: LIVE RATES ENGINE
-- =============================================================================
CREATE TABLE IF NOT EXISTS live_rates (
    id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    corridor_id UUID NOT NULL REFERENCES corridors(id) ON DELETE CASCADE UNIQUE,
    thunes_mid_rate NUMERIC(12,8) NOT NULL,
    target_spread_pct NUMERIC(5,4) NOT NULL,
    effective_rate NUMERIC(12,8) NOT NULL,
    flat_fee_dkk NUMERIC(10,2) NOT NULL,
    updated_at TIMESTAMPTZ DEFAULT NOW(),
    CONSTRAINT rate_positive CHECK (thunes_mid_rate > 0 AND effective_rate > 0),
    CONSTRAINT rate_spread_positive CHECK (target_spread_pct >= 0 AND target_spread_pct < 1)
);
CREATE INDEX IF NOT EXISTS live_rates_corridor ON live_rates (corridor_id);
CREATE INDEX IF NOT EXISTS live_rates_updated ON live_rates (updated_at DESC);
-- =============================================================================
-- PART 6: TRANSFER ORDERS
-- =============================================================================
DO $$
BEGIN
    IF NOT EXISTS (SELECT 1 FROM pg_tables WHERE tablename = 'transfer_orders') THEN
        CREATE TABLE transfer_orders (
            id UUID PRIMARY KEY DEFAULT gen_random_uuid(),
            customer_id UUID NOT NULL,
            corridor_id UUID NOT NULL REFERENCES corridors(id),
            payment_method_id UUID NOT NULL REFERENCES payment_methods(id),
            
            -- Kundens input
            send_amount_dkk NUMERIC(12,2) NOT NULL,
            receive_amount_usd NUMERIC(12,2),
            
            -- Beregnede værdier
            exchange_rate_used NUMERIC(12,8) NOT NULL,
            flat_fee_dkk NUMERIC(10,2) NOT NULL,
            surcharge_dkk NUMERIC(10,2) NOT NULL DEFAULT 0,
            total_dkk_charged NUMERIC(12,2) NOT NULL,
            
            -- Status
            status VARCHAR(20) DEFAULT 'PENDING' CHECK (status IN ('PENDING', 'AUTHORIZED', 'SETTLED', 'REVERSED', 'FAILED')),
            
            -- Ledger relation (primary tx = fx tx)
            transaction_id UUID REFERENCES ledger_transactions(id),
            
            -- Metadata (gemmer alle 3 tx IDs)
            metadata JSONB DEFAULT '{}'::JSONB,
            created_at TIMESTAMPTZ DEFAULT NOW(),
            updated_at TIMESTAMPTZ DEFAULT NOW(),
            
            CONSTRAINT send_amount_positive CHECK (send_amount_dkk > 0),
            CONSTRAINT receive_amount_positive CHECK (receive_amount_usd IS NULL OR receive_amount_usd > 0),
            CONSTRAINT total_charged_positive CHECK (total_dkk_charged > 0)
        );
        CREATE INDEX transfer_orders_customer ON transfer_orders (customer_id);
        CREATE INDEX transfer_orders_status ON transfer_orders (status);
        CREATE INDEX transfer_orders_created ON transfer_orders (created_at DESC);
        CREATE INDEX transfer_orders_transaction ON transfer_orders (transaction_id);
        CREATE INDEX transfer_orders_corridor ON transfer_orders (corridor_id);
    END IF;
END;
$$;
-- IDEMPOTENT trigger
DROP TRIGGER IF EXISTS trg_orders_updated_at ON transfer_orders;
CREATE TRIGGER trg_orders_updated_at
    BEFORE UPDATE ON transfer_orders
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();
-- =============================================================================
-- PART 7: PRISBEREGNINGS-VIEW
-- =============================================================================
CREATE OR REPLACE VIEW v_calculate_transfers AS
SELECT 
    c.id AS corridor_id,
    co_in.iso_code AS send_country,
    co_out.iso_code AS receive_country,
    cur_in.code AS send_currency,
    cur_out.code AS receive_currency,
    pm.method_code AS payment_method,
    pm.surcharge_percentage AS stripe_card_surcharge_pct,
    r.thunes_mid_rate,
    r.target_spread_pct,
    r.effective_rate AS client_exchange_rate,
    COALESCE(fs.flat_fee, r.flat_fee_dkk) AS applied_flat_fee,
    -- Eksempel for 1000 DKK
    ROUND(1000.00 * r.effective_rate, 2) AS receive_amount_for_1000_dkk,
    ROUND(1000.00 + COALESCE(fs.flat_fee, r.flat_fee_dkk) + (1000.00 * pm.surcharge_percentage), 2) AS total_charge_for_1000_dkk
FROM corridors c
JOIN countries co_in ON c.pay_in_country_id = co_in.id
JOIN countries co_out ON c.pay_out_country_id = co_out.id
JOIN currencies cur_in ON c.pay_in_currency_id = cur_in.id
JOIN currencies cur_out ON c.pay_out_currency_id = cur_out.id
JOIN live_rates r ON r.corridor_id = c.id
CROSS JOIN payment_methods pm
LEFT JOIN fee_structures fs ON fs.corridor_id = c.id AND fs.payment_method_id = pm.id AND fs.is_active = TRUE
WHERE c.is_active = TRUE
AND pm.is_active = TRUE;
-- =============================================================================
-- PART 8: PRISBEREGNER FUNKTION
-- =============================================================================
CREATE OR REPLACE FUNCTION calculate_transfer_price(
    p_send_amount_dkk NUMERIC,
    p_corridor_id UUID,
    p_payment_method_id UUID
)
RETURNS TABLE (
    send_amount_dkk NUMERIC(12,2),
    exchange_rate NUMERIC(12,8),
    flat_fee_dkk NUMERIC(10,2),
    surcharge_dkk NUMERIC(10,2),
    total_dkk_charged NUMERIC(12,2),
    receive_amount_usd NUMERIC(12,2)
) AS $$
DECLARE
    v_rate NUMERIC(12,8);
    v_flat_fee NUMERIC(10,2);
    v_surcharge_pct NUMERIC(5,4);
    v_surcharge_amount NUMERIC(10,2);
    v_receive_amount NUMERIC(12,2);
BEGIN
    -- Hent effektiv kurs
    SELECT effective_rate INTO v_rate
    FROM live_rates
    WHERE corridor_id = p_corridor_id;
    
    IF v_rate IS NULL THEN
        RAISE EXCEPTION 'No rate found for corridor: %', p_corridor_id;
    END IF;
    
    -- Hent flat fee
    SELECT COALESCE(fs.flat_fee, r.flat_fee_dkk) INTO v_flat_fee
    FROM live_rates r
    LEFT JOIN fee_structures fs ON fs.corridor_id = r.corridor_id 
        AND fs.payment_method_id = p_payment_method_id
        AND fs.is_active = TRUE
    WHERE r.corridor_id = p_corridor_id;
    
    IF v_flat_fee IS NULL THEN
        RAISE EXCEPTION 'No fee found for corridor: % and payment method: %', 
            p_corridor_id, p_payment_method_id;
    END IF;
    
    -- Hent surcharge
    SELECT surcharge_percentage INTO v_surcharge_pct
    FROM payment_methods
    WHERE id = p_payment_method_id;
    
    -- Beregn
    v_surcharge_amount := p_send_amount_dkk * COALESCE(v_surcharge_pct, 0);
    v_receive_amount := ROUND(p_send_amount_dkk * v_rate, 2);
    
    -- Returner
    send_amount_dkk := p_send_amount_dkk;
    exchange_rate := v_rate;
    flat_fee_dkk := v_flat_fee;
    surcharge_dkk := v_surcharge_amount;
    total_dkk_charged := p_send_amount_dkk + v_flat_fee + v_surcharge_amount;
    receive_amount_usd := v_receive_amount;
    
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;
-- =============================================================================
-- PART 9: ORDER → LEDGER FUNKTION (V3 – TABLE RETURN)
-- =============================================================================
CREATE OR REPLACE FUNCTION create_ledger_from_order(
    p_order_id UUID
)
RETURNS TABLE (
    step TEXT,
    tx_id UUID
) AS $$
DECLARE
    v_order RECORD;
    v_funding_tx UUID;
    v_fx_tx UUID;
    v_payout_tx UUID;
    
    -- Accounts
    v_account_psp UUID;
    v_account_payable_dkk UUID;
    v_account_payable_usd UUID;
    v_account_fee_revenue UUID;
    v_account_suspense_dkk UUID;
    v_account_suspense_usd UUID;
    v_account_prefund UUID;
    
    -- Amounts (minor units = ×100)
    v_amount_minor BIGINT;
    v_fee_minor BIGINT;
    v_surcharge_minor BIGINT;
    v_amount_usd_minor BIGINT;
BEGIN
    -- Hent order med lås
    SELECT * INTO v_order
    FROM transfer_orders
    WHERE id = p_order_id
    AND status = 'PENDING'
    FOR UPDATE;
    
    IF NOT FOUND THEN
        RAISE EXCEPTION 'Order not found or not pending: %', p_order_id;
    END IF;
    
    -- VALIDER: total skal matche (med tolerance)
    IF ABS(v_order.total_dkk_charged - (v_order.send_amount_dkk + v_order.flat_fee_dkk + v_order.surcharge_dkk)) > 0.001 THEN
        RAISE EXCEPTION 'Order total mismatch: % != % + % + % (diff: %)',
            v_order.total_dkk_charged,
            v_order.send_amount_dkk,
            v_order.flat_fee_dkk,
            v_order.surcharge_dkk,
            ABS(v_order.total_dkk_charged - (v_order.send_amount_dkk + v_order.flat_fee_dkk + v_order.surcharge_dkk));
    END IF;
    
    -- VALIDER: receive_amount skal matche rate (med tolerance)
    IF ABS(v_order.receive_amount_usd - (v_order.send_amount_dkk * v_order.exchange_rate_used)) > 0.01 THEN
        RAISE EXCEPTION 'Receive amount mismatch: % != % × % (diff: %)',
            v_order.receive_amount_usd,
            v_order.send_amount_dkk,
            v_order.exchange_rate_used,
            ABS(v_order.receive_amount_usd - (v_order.send_amount_dkk * v_order.exchange_rate_used));
    END IF;
    
    -- Hent account IDs (med NULL-check)
    SELECT id INTO v_account_psp FROM accounts WHERE code = 'psp_clearing' AND currency = 'DKK' LIMIT 1;
    SELECT id INTO v_account_payable_dkk FROM accounts WHERE code = 'customer_payable' AND currency = 'DKK' LIMIT 1;
    SELECT id INTO v_account_payable_usd FROM accounts WHERE code = 'customer_payable' AND currency = 'USD' LIMIT 1;
    SELECT id INTO v_account_fee_revenue FROM accounts WHERE code = 'fee_revenue' AND currency = 'DKK' LIMIT 1;
    SELECT id INTO v_account_suspense_dkk FROM accounts WHERE code = 'fx_suspense' AND currency = 'DKK' LIMIT 1;
    SELECT id INTO v_account_suspense_usd FROM accounts WHERE code = 'fx_suspense' AND currency = 'USD' LIMIT 1;
    SELECT id INTO v_account_prefund FROM accounts WHERE code = 'partner_prefund' AND currency = 'USD' LIMIT 1;
    
    -- Tjek at alle accounts findes
    IF v_account_psp IS NULL THEN
        RAISE EXCEPTION 'Account psp_clearing/DKK not found – run 002 seed first';
    END IF;
    IF v_account_payable_dkk IS NULL THEN
        RAISE EXCEPTION 'Account customer_payable/DKK not found – run 002 seed first';
    END IF;
    IF v_account_payable_usd IS NULL THEN
        RAISE EXCEPTION 'Account customer_payable/USD not found – run 002 seed first';
    END IF;
    IF v_account_fee_revenue IS NULL THEN
        RAISE EXCEPTION 'Account fee_revenue/DKK not found – run 002 seed first';
    END IF;
    IF v_account_suspense_dkk IS NULL THEN
        RAISE EXCEPTION 'Account fx_suspense/DKK not found – run 002 seed first';
    END IF;
    IF v_account_suspense_usd IS NULL THEN
        RAISE EXCEPTION 'Account fx_suspense/USD not found – run 002 seed first';
    END IF;
    IF v_account_prefund IS NULL THEN
        RAISE EXCEPTION 'Account partner_prefund/USD not found – run 002 seed first';
    END IF;
    
    -- Konverter til minor units (2 decimaler = ×100)
    v_amount_minor := (v_order.send_amount_dkk * 100)::BIGINT;
    v_fee_minor := (v_order.flat_fee_dkk * 100)::BIGINT;
    v_surcharge_minor := (v_order.surcharge_dkk * 100)::BIGINT;
    v_amount_usd_minor := (v_order.receive_amount_usd * 100)::BIGINT;
    
    -- ========================================
    -- STEP 1: FUNDING
    -- ========================================
    INSERT INTO ledger_transactions (
        kind,
        idempotency_key,
        transfer_id,
        description,
        metadata
    ) VALUES (
        'funding',
        'order_funding_' || p_order_id::TEXT || '_' || TO_CHAR(NOW(), 'YYYYMMDDHH24MISS'),
        p_order_id,
        'Funding for order ' || p_order_id::TEXT,
        JSONB_BUILD_OBJECT('order_id', p_order_id, 'step', 'funding')
    ) RETURNING id INTO v_funding_tx;
    
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_funding_tx, v_account_psp, 'asset', 'DKK', v_amount_minor + v_fee_minor + v_surcharge_minor),
        (v_funding_tx, v_account_payable_dkk, 'liability', 'DKK', -v_amount_minor),
        (v_funding_tx, v_account_fee_revenue, 'revenue', 'DKK', -v_fee_minor);
    
    IF v_surcharge_minor > 0 THEN
        INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
        VALUES (v_funding_tx, v_account_fee_revenue, 'revenue', 'DKK', -v_surcharge_minor);
    END IF;
    
    -- ========================================
    -- STEP 2: FX
    -- ========================================
    INSERT INTO ledger_transactions (
        kind,
        idempotency_key,
        transfer_id,
        description,
        metadata
    ) VALUES (
        'fx',
        'order_fx_' || p_order_id::TEXT || '_' || TO_CHAR(NOW(), 'YYYYMMDDHH24MISS'),
        p_order_id,
        'FX for order ' || p_order_id::TEXT,
        JSONB_BUILD_OBJECT(
            'order_id', p_order_id,
            'step', 'fx',
            'rate', v_order.exchange_rate_used
        )
    ) RETURNING id INTO v_fx_tx;
    
    -- DKK-ben
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_fx_tx, v_account_payable_dkk, 'liability', 'DKK', -v_amount_minor),
        (v_fx_tx, v_account_suspense_dkk, 'clearing', 'DKK', v_amount_minor);
    
    -- USD-ben
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_fx_tx, v_account_suspense_usd, 'clearing', 'USD', v_amount_usd_minor),
        (v_fx_tx, v_account_payable_usd, 'liability', 'USD', -v_amount_usd_minor);
    
    -- ========================================
    -- STEP 3: PAYOUT
    -- ========================================
    INSERT INTO ledger_transactions (
        kind,
        idempotency_key,
        transfer_id,
        description,
        metadata
    ) VALUES (
        'payout',
        'order_payout_' || p_order_id::TEXT || '_' || TO_CHAR(NOW(), 'YYYYMMDDHH24MISS'),
        p_order_id,
        'Payout for order ' || p_order_id::TEXT,
        JSONB_BUILD_OBJECT('order_id', p_order_id, 'step', 'payout')
    ) RETURNING id INTO v_payout_tx;
    
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_payout_tx, v_account_payable_usd, 'liability', 'USD', -v_amount_usd_minor),
        (v_payout_tx, v_account_prefund, 'asset', 'USD', v_amount_usd_minor);
    
    -- ========================================
    -- Opdater order (med metadata || for at bevare eksisterende)
    -- ========================================
    UPDATE transfer_orders 
    SET 
        transaction_id = v_fx_tx,
        status = 'SETTLED',
        metadata = COALESCE(metadata, '{}'::JSONB) || JSONB_BUILD_OBJECT(
            'funding_tx_id', v_funding_tx,
            'fx_tx_id', v_fx_tx,
            'payout_tx_id', v_payout_tx
        ),
        updated_at = NOW()
    WHERE id = p_order_id;
    
    -- Refresh balances
    BEGIN
        PERFORM refresh_balances_mv();
    EXCEPTION WHEN OTHERS THEN
        RAISE NOTICE 'Balance refresh skipped: %', SQLERRM;
    END;
    
    -- Returner 3 rækker (ÉN række per transaction)
    step := 'funding';
    tx_id := v_funding_tx;
    RETURN NEXT;
    
    step := 'fx';
    tx_id := v_fx_tx;
    RETURN NEXT;
    
    step := 'payout';
    tx_id := v_payout_tx;
    RETURN NEXT;
    
    RETURN;
END;
$$ LANGUAGE plpgsql;
-- =============================================================================
-- PART 10: SEED DATA
-- =============================================================================
CREATE OR REPLACE FUNCTION seed_pricing_data()
RETURNS BOOLEAN AS $$
DECLARE
    v_dk_id UUID;
    v_so_id UUID;
    v_dkk_id UUID;
    v_usd_id UUID;
    v_corridor_id UUID;
BEGIN
    -- 1. Lande
    INSERT INTO countries (iso_code, name) VALUES
        ('DK', 'Denmark'),
        ('SO', 'Somalia'),
        ('GB', 'United Kingdom'),
        ('NO', 'Norway'),
        ('SE', 'Sweden'),
        ('FI', 'Finland'),
        ('IS', 'Iceland')
    ON CONFLICT (iso_code) DO NOTHING;
    SELECT id INTO v_dk_id FROM countries WHERE iso_code = 'DK';
    SELECT id INTO v_so_id FROM countries WHERE iso_code = 'SO';
    -- 2. Valutaer
    INSERT INTO currencies (code) VALUES
        ('DKK'), ('USD'), ('GBP'), ('NOK'), ('SEK'), ('EUR'), ('ISK')
    ON CONFLICT (code) DO NOTHING;
    SELECT id INTO v_dkk_id FROM currencies WHERE code = 'DKK';
    SELECT id INTO v_usd_id FROM currencies WHERE code = 'USD';
    -- 3. Korridor
    INSERT INTO corridors (pay_in_country_id, pay_out_country_id, pay_in_currency_id, pay_out_currency_id)
    SELECT v_dk_id, v_so_id, v_dkk_id, v_usd_id
    WHERE NOT EXISTS (SELECT 1 FROM corridors)
    RETURNING id INTO v_corridor_id;
    IF v_corridor_id IS NULL THEN
        SELECT id INTO v_corridor_id FROM corridors 
        WHERE pay_in_country_id = v_dk_id AND pay_out_country_id = v_so_id;
    END IF;
    -- 4. Spread config
    INSERT INTO spread_configs (pay_in_currency_id, pay_out_currency_id, spread_percentage)
    SELECT v_dkk_id, v_usd_id, 0.0224
    ON CONFLICT (pay_in_currency_id, pay_out_currency_id) DO NOTHING;
    -- 5. Fee structures
    INSERT INTO fee_structures (corridor_id, payment_method_id, flat_fee, min_amount, max_amount)
    SELECT 
        v_corridor_id,
        pm.id,
        9.00, 0, 5000.00
    FROM payment_methods pm
    WHERE v_corridor_id IS NOT NULL
    AND NOT EXISTS (
        SELECT 1 FROM fee_structures fs 
        WHERE fs.corridor_id = v_corridor_id 
        AND fs.payment_method_id = pm.id
    );
    -- 6. Live rates
    INSERT INTO live_rates (corridor_id, thunes_mid_rate, target_spread_pct, effective_rate, flat_fee_dkk)
    SELECT 
        v_corridor_id, 
        0.1470, 
        sc.spread_percentage, 
        ROUND(0.1470 * (1 - sc.spread_percentage), 8), 
        9.00
    FROM spread_configs sc
    WHERE sc.pay_in_currency_id = v_dkk_id 
    AND sc.pay_out_currency_id = v_usd_id
    AND v_corridor_id IS NOT NULL
    ON CONFLICT (corridor_id) DO NOTHING;
    RAISE NOTICE '✅ Pricing data seeded successfully!';
    RAISE NOTICE '   - Effective rate: 0.1470 × (1 - 0.0224) = 0.1437072';
    RAISE NOTICE '   - Receive for 1000 DKK: 143.71 USD';
    RAISE NOTICE '   - Fee: 9.00 DKK';
    
    RETURN TRUE;
END;
$$ LANGUAGE plpgsql;
-- Kør seed
SELECT seed_pricing_data();
-- =============================================================================
-- PART 11: HJÆLPEFUNKTION TIL BALANCE-DELTAS
-- =============================================================================
CREATE OR REPLACE FUNCTION get_order_balance_delta(
    p_order_id UUID
)
RETURNS TABLE (
    code TEXT,
    currency CHAR(3),
    delta_major NUMERIC
) AS $$
BEGIN
    RETURN QUERY
    SELECT 
        a.code,
        a.currency,
        COALESCE(SUM(e.amount), 0) / 100.0 AS delta_major
    FROM ledger_entries e
    JOIN ledger_transactions t ON t.id = e.transaction_id
    JOIN accounts a ON a.id = e.account_id
    WHERE t.transfer_id = p_order_id
    GROUP BY a.id, a.code, a.currency
    ORDER BY a.code, a.currency;
END;
$$ LANGUAGE plpgsql;
-- =============================================================================
-- PART 12: VERIFIKATION
-- =============================================================================
DO $$
DECLARE
    v_count INT;
BEGIN
    SELECT COUNT(*) INTO v_count FROM corridors;
    
    RAISE NOTICE '========================================';
    RAISE NOTICE '003_globalswipe_complete_v3.1.sql færdig!';
    RAISE NOTICE '========================================';
    RAISE NOTICE '✅ Korridorer: %', v_count;
    RAISE NOTICE '✅ Tjek priser: SELECT * FROM v_calculate_transfers;';
    RAISE NOTICE '✅ Beregn pris: SELECT * FROM calculate_transfer_price(1000, corridor_id, payment_method_id);';
    RAISE NOTICE '✅ Bogfør order: SELECT * FROM create_ledger_from_order(order_id);';
    RAISE NOTICE '✅ Balance delta: SELECT * FROM get_order_balance_delta(order_id);';
    RAISE NOTICE '========================================';
END $$;
COMMIT;
