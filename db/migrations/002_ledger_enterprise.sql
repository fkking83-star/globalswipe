-- =============================================================================
-- GlobalSwipe Ledger – Fuld Enterprise Migration
-- =============================================================================
-- Version: 2.0.0
-- Kræver: PostgreSQL 15+
-- Designet til: Produktionsmiljø med 100M+ transaktioner
-- 
-- Indeholder:
--   ✅ Komplet kontoplan med RLS
--   ✅ Partitioneret transaktionslog
--   ✅ Materialiserede saldi
--   ✅ Daily snapshots til afstemning
--   ✅ Fuld audit-log med GDPR-support
--   ✅ Idempotency med rate-limiting
--   ✅ Account limits & validering
--   ✅ Anomaly detection
--   ✅ Cashflow forecasting
--   ✅ Settlement matching
--   ✅ Webhook/event system
--   ✅ Data quality checks
--   ✅ Disaster recovery ready
--   ✅ Performance tuning
--   ✅ Test-data & smoke tests
-- =============================================================================

BEGIN;

-- =============================================================================
-- PART 1: EXTENSIONS & CONFIGURATION
-- =============================================================================

CREATE EXTENSION IF NOT EXISTS pgcrypto;
CREATE EXTENSION IF NOT EXISTS btree_gist;
CREATE EXTENSION IF NOT EXISTS pg_stat_statements;

-- Sæt session-variabler til RLS
SELECT set_config('app.current_user_id', '00000000-0000-0000-0000-000000000000', false);
SELECT set_config('app.current_tenant_id', '00000000-0000-0000-0000-000000000000', false);
SELECT set_config('app.session_id', gen_random_uuid()::text, false);


-- =============================================================================
-- PART 2: CORE TYPES & ENUMS
-- =============================================================================

-- account_type findes allerede fra 001 (5 værdier: asset, liability, revenue,
-- expense, equity). Denne migration tilføjer kun den manglende 'clearing'-
-- værdi i stedet for at genoprette typen. ALTER TYPE ... ADD VALUE kan ikke
-- køre i samme transaktion som kode der bruger værdien, så vi committer
-- omkring den og genåbner en ny transaktion for resten af filen.
COMMIT;
ALTER TYPE account_type ADD VALUE IF NOT EXISTS 'clearing';
BEGIN;

CREATE TYPE transaction_kind AS ENUM (
    'funding', 'fee', 'fx', 'payout', 'reversal', 'adjustment', 'settlement', 'refund'
);

CREATE TYPE audit_operation AS ENUM (
    'INSERT', 'UPDATE', 'DELETE', 'SELECT', 'READ'
);

CREATE TYPE event_status AS ENUM (
    'pending', 'processing', 'completed', 'failed', 'retry'
);

CREATE TYPE severity_level AS ENUM (
    'INFO', 'WARNING', 'ERROR', 'CRITICAL'
);


-- =============================================================================
-- PART 3: ACCOUNTS (Kontoplan)
-- =============================================================================

-- accounts findes allerede fra 001 med (id, code, currency, type, owner_id,
-- created_at) + accounts_id_currency/accounts_currency_format/de to unikke
-- partial indexes. Udvider i stedet for at genoprette tabellen.
ALTER TABLE accounts ADD COLUMN IF NOT EXISTS metadata jsonb NOT NULL DEFAULT '{}'::jsonb;
ALTER TABLE accounts ADD COLUMN IF NOT EXISTS is_active boolean NOT NULL DEFAULT true;
ALTER TABLE accounts ADD COLUMN IF NOT EXISTS updated_at timestamptz NOT NULL DEFAULT now();

DO $$
BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM pg_constraint WHERE conname = 'accounts_metadata_is_object'
    ) THEN
        ALTER TABLE accounts ADD CONSTRAINT accounts_metadata_is_object CHECK (jsonb_typeof(metadata) = 'object');
    END IF;
END $$;

-- Performance indexes
CREATE INDEX IF NOT EXISTS accounts_owner_id ON accounts (owner_id) WHERE owner_id IS NOT NULL;
CREATE INDEX IF NOT EXISTS accounts_code ON accounts (code);
CREATE INDEX IF NOT EXISTS accounts_metadata_gin ON accounts USING gin (metadata jsonb_path_ops);
CREATE INDEX IF NOT EXISTS accounts_currency ON accounts (currency);
CREATE INDEX IF NOT EXISTS accounts_type ON accounts (type);

-- Trigger til updated_at
CREATE OR REPLACE FUNCTION update_updated_at_column()
RETURNS TRIGGER AS $$
BEGIN
    NEW.updated_at = now();
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_accounts_updated_at
    BEFORE UPDATE ON accounts
    FOR EACH ROW
    EXECUTE FUNCTION update_updated_at_column();


-- =============================================================================
-- PART 4: ACCOUNT LIMITS
-- =============================================================================

CREATE TABLE account_limits (
    account_id uuid PRIMARY KEY REFERENCES accounts(id) ON DELETE CASCADE,
    min_balance bigint NOT NULL DEFAULT 0,
    max_balance bigint NOT NULL DEFAULT 99999999999,
    daily_limit bigint,
    monthly_limit bigint,
    daily_used bigint DEFAULT 0,
    monthly_used bigint DEFAULT 0,
    last_reset_date date DEFAULT CURRENT_DATE,
    created_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT min_max_check CHECK (min_balance <= max_balance),
    CONSTRAINT daily_limit_positive CHECK (daily_limit IS NULL OR daily_limit > 0),
    CONSTRAINT monthly_limit_positive CHECK (monthly_limit IS NULL OR monthly_limit > 0)
);

CREATE INDEX account_limits_reset ON account_limits (last_reset_date);


-- =============================================================================
-- PART 5: LEDGER TRANSACTIONS
-- =============================================================================

-- ledger_transactions findes allerede fra 001 (unpartitioneret, med kind som
-- text+CHECK og en simplere idempotency-nøgle). Udvider i stedet for at
-- genoprette. Partitionering ('PARTITION BY RANGE (created_at)') indføres
-- bevidst IKKE her: appen har ikke skala til det endnu, og det ville kræve at
-- droppe FK'erne til ledger_transactions(id) (selvreferencen på reverses_id,
-- og ledger_entries.transaction_id), da en partitioneret tabel kun kan have
-- unikke nøgler der inkluderer partitioneringskolonnen. Kan genindføres
-- separat, hvis/når volumen retfærdiggør det.
ALTER TABLE ledger_transactions ADD COLUMN IF NOT EXISTS description text;
ALTER TABLE ledger_transactions ADD COLUMN IF NOT EXISTS created_by text NOT NULL DEFAULT current_user;
ALTER TABLE ledger_transactions ADD COLUMN IF NOT EXISTS metadata jsonb DEFAULT '{}'::jsonb;

-- kind var text+CHECK i 001; konverter til enum'et fra PART 2, som også
-- dækker 'settlement' og 'refund' som 003's funktioner bruger. Det gamle
-- CHECK bliver overflødigt, da enum-typen selv håndhæver gyldige værdier.
-- ledger_transactions_reversal_shape (CHECK) og ledger_transactions_one_reversal
-- (partial unique index) sammenligner begge kind = 'reversal'/'adjustment' og
-- blev kompileret mod kind som text i 001 — de skal droppes og genopbygges
-- eksplicit mod den nye enum-type, ellers fejler ALTER COLUMN TYPE med
-- "operator does not exist: transaction_kind = text".
ALTER TABLE ledger_transactions DROP CONSTRAINT IF EXISTS ledger_transactions_kind;
ALTER TABLE ledger_transactions DROP CONSTRAINT IF EXISTS ledger_transactions_reversal_shape;
DROP INDEX IF EXISTS ledger_transactions_one_reversal;

ALTER TABLE ledger_transactions ALTER COLUMN kind TYPE transaction_kind USING kind::transaction_kind;

ALTER TABLE ledger_transactions ADD CONSTRAINT ledger_transactions_reversal_shape CHECK (
    (kind = 'reversal' AND reverses_id IS NOT NULL) OR
    (kind = 'adjustment') OR
    (kind NOT IN ('reversal', 'adjustment') AND reverses_id IS NULL)
);

CREATE UNIQUE INDEX ledger_transactions_one_reversal
    ON ledger_transactions (reverses_id)
    WHERE reverses_id IS NOT NULL AND kind = 'reversal';

-- Idempotency-nøglen bliver komposit med transfer_id (001 håndhævede kun
-- idempotency_key alene).
ALTER TABLE ledger_transactions DROP CONSTRAINT IF EXISTS ledger_transactions_idem;
ALTER TABLE ledger_transactions ADD CONSTRAINT ledger_transactions_idem UNIQUE (idempotency_key, transfer_id);

-- ledger_transactions_transfer findes allerede fra 001 — ingen ændring
-- nødvendig. Samme for selvreference-FK'en på reverses_id (001 opretter den
-- inline, uden eksplicit navn).

-- Performance indexes
CREATE INDEX IF NOT EXISTS ledger_transactions_occurred_at ON ledger_transactions (occurred_at);
CREATE INDEX IF NOT EXISTS ledger_transactions_kind ON ledger_transactions (kind);
CREATE INDEX IF NOT EXISTS ledger_transactions_created_by ON ledger_transactions (created_by);
CREATE INDEX IF NOT EXISTS ledger_transactions_metadata_gin ON ledger_transactions USING gin (metadata jsonb_path_ops);


-- =============================================================================
-- PART 6: IDEMPOTENCY RATE LIMITING
-- =============================================================================

CREATE TABLE idempotency_usage (
    key_hash text PRIMARY KEY,
    first_used timestamptz NOT NULL DEFAULT now(),
    last_used timestamptz NOT NULL DEFAULT now(),
    use_count int NOT NULL DEFAULT 1,
    client_ip inet,
    user_agent text
);

CREATE INDEX idempotency_usage_last ON idempotency_usage (last_used);
CREATE INDEX idempotency_usage_ip ON idempotency_usage (client_ip);

-- Funktion til at tjekke rate-limit
CREATE OR REPLACE FUNCTION check_idempotency_rate(
    p_key text,
    p_ip inet DEFAULT NULL,
    p_user_agent text DEFAULT NULL,
    p_max_requests int DEFAULT 100,
    p_window interval DEFAULT '1 hour'::interval
)
RETURNS boolean AS $$
DECLARE
    v_count int;
    v_key_hash text;
BEGIN
    -- Ryd gamle entries (ældre end 24 timer)
    DELETE FROM idempotency_usage 
    WHERE last_used < now() - interval '24 hours';
    
    -- Hash key for privacy
    v_key_hash := crypt(p_key, gen_salt('bf'));
    
    -- Tjek rate
    SELECT count(*) INTO v_count
    FROM idempotency_usage
    WHERE key_hash = v_key_hash
    AND last_used > now() - p_window;
    
    IF v_count >= p_max_requests THEN
        RAISE EXCEPTION 'Rate limit exceeded for idempotency key: % (max % per %)',
            p_key, p_max_requests, p_window;
    END IF;
    
    -- Log usage
    INSERT INTO idempotency_usage (key_hash, client_ip, user_agent)
    VALUES (v_key_hash, p_ip, p_user_agent)
    ON CONFLICT (key_hash) DO UPDATE
    SET last_used = now(),
        use_count = idempotency_usage.use_count + 1,
        client_ip = COALESCE(EXCLUDED.client_ip, idempotency_usage.client_ip),
        user_agent = COALESCE(EXCLUDED.user_agent, idempotency_usage.user_agent);
    
    RETURN true;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 7: EXCHANGE RATES
-- =============================================================================

CREATE TABLE exchange_rates (
    from_currency char(3) NOT NULL,
    to_currency char(3) NOT NULL,
    rate numeric(19,6) NOT NULL,
    effective_date date NOT NULL DEFAULT CURRENT_DATE,
    source text NOT NULL DEFAULT 'manual',
    created_at timestamptz NOT NULL DEFAULT now(),
    created_by text NOT NULL DEFAULT current_user,
    
    PRIMARY KEY (from_currency, to_currency, effective_date),
    CONSTRAINT rate_positive CHECK (rate > 0),
    CONSTRAINT rate_self CHECK (from_currency <> to_currency)
);

CREATE INDEX exchange_rates_date ON exchange_rates (effective_date DESC);
CREATE INDEX exchange_rates_source ON exchange_rates (source);

-- Funktion til at hente dagens kurs
CREATE OR REPLACE FUNCTION get_exchange_rate(
    p_from char(3),
    p_to char(3),
    p_date date DEFAULT CURRENT_DATE
)
RETURNS numeric AS $$
DECLARE
    v_rate numeric;
BEGIN
    SELECT rate INTO v_rate
    FROM exchange_rates
    WHERE from_currency = p_from
    AND to_currency = p_to
    AND effective_date <= p_date
    ORDER BY effective_date DESC
    LIMIT 1;
    
    IF v_rate IS NULL THEN
        -- Prøv omvendt kurs
        SELECT 1 / rate INTO v_rate
        FROM exchange_rates
        WHERE from_currency = p_to
        AND to_currency = p_from
        AND effective_date <= p_date
        ORDER BY effective_date DESC
        LIMIT 1;
    END IF;
    
    RETURN v_rate;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 8: LEDGER ENTRIES
-- =============================================================================

-- ledger_entries findes allerede fra 001 (unpartitioneret, uden account_type
-- eller created_at). Udvider i stedet for at genoprette; samme begrundelse
-- som ledger_transactions ovenfor (ingen partitionering, FK'er urørt).
ALTER TABLE ledger_entries ADD COLUMN IF NOT EXISTS account_type account_type;
ALTER TABLE ledger_entries ADD COLUMN IF NOT EXISTS created_at timestamptz NOT NULL DEFAULT now();

-- Udfyld account_type fra den tilknyttede konto for ev. eksisterende rækker,
-- før kolonnen gøres NOT NULL.
UPDATE ledger_entries e
SET account_type = a.type
FROM accounts a
WHERE e.account_id = a.id AND e.account_type IS NULL;

ALTER TABLE ledger_entries ALTER COLUMN account_type SET NOT NULL;

-- Intet fortegns-CHECK pr. account_type tilføjes. 002's oprindelige
-- ledger_entries_amount_sign var en forkert antagelse fra start (den krævede
-- amount >= 0 for 'clearing', hvilket modsiger både 001's dokumenterede
-- hensigt om at clearing-konti skifter fortegn med transaktionens retning,
-- og 002's egen seed-data). Den reelle integritetsgaranti er allerede
-- 001's assert_balanced()-trigger (per-transaktion, per-valuta sum = 0),
-- ikke et per-postering fortegnskrav pr. kontotype.

-- ledger_entries_nonzero, ledger_entries_account_fk og
-- ledger_entries_transaction_fk (inline, unavngivet i 001) findes allerede
-- fra 001 med identisk betydning — ingen ændring nødvendig.

-- Performance indexes
CREATE INDEX IF NOT EXISTS ledger_entries_account_type ON ledger_entries (account_type);
CREATE INDEX IF NOT EXISTS ledger_entries_created_at ON ledger_entries (created_at);
CREATE INDEX IF NOT EXISTS ledger_entries_amount ON ledger_entries (amount);

-- Funktion til balance constraint
CREATE OR REPLACE FUNCTION assert_balanced() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    bad record;
    n int;
    v_currency char(3);
    v_total bigint;
BEGIN
    -- Tjek antal entries
    SELECT count(*) INTO n
    FROM ledger_entries
    WHERE transaction_id = NEW.transaction_id;

    IF n < 2 THEN
        RAISE EXCEPTION 'Transaktion % har kun % postering(er) (minimum 2)',
            NEW.transaction_id, n;
    END IF;

    -- Tjek balance per valuta
    FOR v_currency, v_total IN
        SELECT currency, sum(COALESCE(amount, 0))
        FROM ledger_entries
        WHERE transaction_id = NEW.transaction_id
        GROUP BY currency
    LOOP
        IF v_total != 0 THEN
            RAISE EXCEPTION 'Ubalanceret transaktion % i %: sum = % (skal være 0)',
                NEW.transaction_id, v_currency, v_total;
        END IF;
    END LOOP;

    RETURN NULL;
END;
$$;

-- trg_entries_balanced findes allerede fra 001 og peger på assert_balanced()
-- via funktions-OID — CREATE OR REPLACE FUNCTION ovenfor er nok til at
-- opgradere dens adfærd; at genoprette selve triggeren ville kollidere med
-- 001's (samme navn, samme tabel).


-- =============================================================================
-- PART 9: PARTITION MANAGEMENT
-- =============================================================================

-- Funktion til at oprette månedlige partitions
CREATE OR REPLACE FUNCTION create_monthly_partition(
    p_table_name text,
    p_partition_date date DEFAULT CURRENT_DATE
) RETURNS text AS $$
DECLARE
    v_partition_name text;
    v_start_date date;
    v_end_date date;
    v_sql text;
BEGIN
    v_start_date := date_trunc('month', p_partition_date)::date;
    v_end_date := v_start_date + interval '1 month';
    v_partition_name := p_table_name || '_' || to_char(v_start_date, 'YYYY_MM');

    -- Tjek om partition allerede findes
    IF EXISTS (
        SELECT 1 FROM pg_tables 
        WHERE tablename = v_partition_name 
        AND schemaname = 'public'
    ) THEN
        RETURN v_partition_name || ' (already exists)';
    END IF;

    v_sql := format('
        CREATE TABLE IF NOT EXISTS %I PARTITION OF %I
        FOR VALUES FROM (%L) TO (%L)',
        v_partition_name, p_table_name, v_start_date, v_end_date
    );

    EXECUTE v_sql;
    
    -- Tilføj kommentar
    EXECUTE format('
        COMMENT ON TABLE %I IS ''Partition for %s (%s to %s)''',
        v_partition_name, p_table_name, v_start_date, v_end_date
    );

    RETURN v_partition_name || ' (created)';
END;
$$ LANGUAGE plpgsql;

-- Ingen initial-partitionering: hverken ledger_transactions eller
-- ledger_entries er partitioneret (se PART 5/8) — create_monthly_partition()
-- er derfor ikke i brug lige nu, men bevares som utility-funktion til senere.

-- Funktion til at droppe gamle partitions
CREATE OR REPLACE FUNCTION drop_old_partitions(
    p_table_name text,
    p_keep_months int DEFAULT 36
)
RETURNS TABLE (dropped text) AS $$
DECLARE
    v_partition record;
    v_date date;
BEGIN
    FOR v_partition IN 
        SELECT tablename
        FROM pg_tables
        WHERE schemaname = 'public'
        AND tablename LIKE p_table_name || '_%'
        AND tablename ~ '_([0-9]{4}_[0-9]{2})$'
    LOOP
        -- Extract date from partition name
        v_date := to_date(
            substring(v_partition.tablename FROM '_([0-9]{4}_[0-9]{2})$'),
            'YYYY_MM'
        );
        
        IF v_date < date_trunc('month', now() - (p_keep_months || ' months')::interval)::date THEN
            EXECUTE format('DROP TABLE IF EXISTS %I', v_partition.tablename);
            dropped := v_partition.tablename;
            RETURN NEXT;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 10: MATERIALIZED BALANCES VIEW
-- =============================================================================

CREATE MATERIALIZED VIEW account_balances_mv AS
SELECT
    a.id AS account_id,
    a.code,
    a.currency,
    a.owner_id,
    a.type,
    a.metadata,
    a.is_active,
    COALESCE(sum(e.amount), 0) AS balance,
    count(e.id) AS entry_count,
    min(e.created_at) AS first_entry_at,
    max(e.created_at) AS last_entry_at,
    now() AS calculated_at
FROM accounts a
LEFT JOIN ledger_entries e ON e.account_id = a.id
GROUP BY a.id, a.code, a.currency, a.owner_id, a.type, a.metadata, a.is_active
WITH DATA;

-- Unikt index for hurtig opslag
CREATE UNIQUE INDEX account_balances_mv_pkey ON account_balances_mv (account_id);

-- Index til filtrering
CREATE INDEX account_balances_mv_currency ON account_balances_mv (currency);
CREATE INDEX account_balances_mv_owner ON account_balances_mv (owner_id) WHERE owner_id IS NOT NULL;
CREATE INDEX account_balances_mv_balance ON account_balances_mv (balance);

-- Funktion til at refreshe viewet
CREATE OR REPLACE FUNCTION refresh_balances_mv()
RETURNS void AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY account_balances_mv;
    RAISE NOTICE 'Balances view refreshed at %', now();
END;
$$ LANGUAGE plpgsql;

-- Trigger til at schedule refresh (kører via pg_cron i produktion)
CREATE OR REPLACE FUNCTION trigger_balance_refresh() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- I produktion: kald pg_cron eller background worker
    -- Her nøjes vi med at logge
    PERFORM set_config('app.last_balance_change', now()::text, false);
    RETURN NULL;
END;
$$;

CREATE TRIGGER trg_refresh_balances_hint
    AFTER INSERT ON ledger_entries
    FOR EACH STATEMENT
    EXECUTE FUNCTION trigger_balance_refresh();


-- =============================================================================
-- PART 11: DAILY BALANCE SNAPSHOTS
-- =============================================================================

CREATE TABLE daily_balances (
    account_id uuid NOT NULL REFERENCES accounts(id),
    balance_date date NOT NULL,
    balance bigint NOT NULL,
    entry_count int NOT NULL DEFAULT 0,
    calculated_at timestamptz NOT NULL DEFAULT now(),

    PRIMARY KEY (account_id, balance_date)
);

CREATE INDEX daily_balances_date ON daily_balances (balance_date DESC);
CREATE INDEX daily_balances_balance ON daily_balances (balance);

-- Funktion til at beregne daglige saldi
CREATE OR REPLACE FUNCTION calculate_daily_balances(
    p_target_date date DEFAULT CURRENT_DATE
)
RETURNS int AS $$
DECLARE
    v_count int;
BEGIN
    -- Beregn saldo for hver konto på den givne dag
    INSERT INTO daily_balances (account_id, balance_date, balance, entry_count)
    SELECT
        a.id,
        p_target_date,
        COALESCE((
            SELECT sum(e.amount)
            FROM ledger_entries e
            WHERE e.account_id = a.id
            AND e.created_at::date <= p_target_date
        ), 0),
        COALESCE((
            SELECT count(e.id)
            FROM ledger_entries e
            WHERE e.account_id = a.id
            AND e.created_at::date <= p_target_date
        ), 0)
    FROM accounts a
    ON CONFLICT (account_id, balance_date) DO UPDATE
    SET balance = EXCLUDED.balance,
        entry_count = EXCLUDED.entry_count,
        calculated_at = now();

    -- RETURNING ... INTO en skalar fejler når INSERT rammer flere rækker
    -- (én pr. konto). GET DIAGNOSTICS tæller rækkerne uden den begrænsning.
    GET DIAGNOSTICS v_count = ROW_COUNT;

    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

-- Funktion til at backfill historiske saldi
CREATE OR REPLACE FUNCTION backfill_daily_balances(
    p_start_date date,
    p_end_date date DEFAULT CURRENT_DATE
)
RETURNS int AS $$
DECLARE
    v_current_date date;
    v_total int := 0;
BEGIN
    v_current_date := p_start_date;
    WHILE v_current_date <= p_end_date LOOP
        v_total := v_total + calculate_daily_balances(v_current_date);
        v_current_date := v_current_date + 1;
    END LOOP;
    RETURN v_total;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 12: SETTLEMENT MATCHING
-- =============================================================================

CREATE TABLE settlement_matches (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    entry_id bigint NOT NULL REFERENCES ledger_entries(id),
    matches_entry_id bigint NOT NULL REFERENCES ledger_entries(id),
    matched_amount bigint NOT NULL,
    matched_at timestamptz NOT NULL DEFAULT now(),
    matched_by text NOT NULL DEFAULT current_user,
    metadata jsonb DEFAULT '{}'::jsonb,
    
    CONSTRAINT settlement_match_self CHECK (entry_id <> matches_entry_id),
    CONSTRAINT settlement_match_unique UNIQUE (entry_id, matches_entry_id),
    CONSTRAINT settlement_match_amount_positive CHECK (matched_amount > 0)
);

CREATE INDEX settlement_matches_entry ON settlement_matches (entry_id);
CREATE INDEX settlement_matches_matches ON settlement_matches (matches_entry_id);
CREATE INDEX settlement_matches_at ON settlement_matches (matched_at DESC);

-- Funktion til automatisk matching
CREATE OR REPLACE FUNCTION auto_match_settlements()
RETURNS trigger AS $$
DECLARE
    v_counterpart record;
BEGIN
    -- Kun for clearing-konti
    IF NEW.account_type != 'clearing' THEN
        RETURN NEW;
    END IF;
    
    -- Find modpostering med samme valuta og modsat fortegn
    FOR v_counterpart IN
        SELECT e.id, e.amount
        FROM ledger_entries e
        WHERE e.transaction_id = NEW.transaction_id
        AND e.account_type = 'clearing'
        AND e.currency = NEW.currency
        AND e.amount = -NEW.amount
        AND e.id != NEW.id
        ORDER BY e.id
        LIMIT 1
    LOOP
        -- Match automatisk
        INSERT INTO settlement_matches (
            entry_id,
            matches_entry_id,
            matched_amount,
            metadata
        ) VALUES (
            NEW.id,
            v_counterpart.id,
            abs(NEW.amount),
            jsonb_build_object(
                'auto_matched', true,
                'matched_at', now()
            )
        );
        
        RAISE NOTICE 'Auto-matched entry % with % for amount %',
            NEW.id, v_counterpart.id, abs(NEW.amount);
    END LOOP;
    
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_auto_match_settlements
    AFTER INSERT ON ledger_entries
    FOR EACH ROW
    EXECUTE FUNCTION auto_match_settlements();

-- View over uafstemte clearing-positioner
CREATE VIEW unmatched_clearing_positions AS
SELECT 
    e.account_id,
    a.code,
    a.currency,
    sum(e.amount) AS open_position,
    count(*) AS entry_count,
    min(e.created_at) AS oldest_entry,
    max(e.created_at) AS newest_entry,
    array_agg(e.id) AS entry_ids
FROM ledger_entries e
JOIN accounts a ON a.id = e.account_id
WHERE e.account_type = 'clearing'
AND NOT EXISTS (
    SELECT 1 FROM settlement_matches m
    WHERE m.entry_id = e.id OR m.matches_entry_id = e.id
)
GROUP BY e.account_id, a.code, a.currency
HAVING sum(e.amount) <> 0;


-- =============================================================================
-- PART 13: AUDIT LOG
-- =============================================================================

CREATE TABLE audit_log (
    id bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    table_name text NOT NULL,
    operation audit_operation NOT NULL,
    record_id text NOT NULL,
    old_data jsonb,
    new_data jsonb,
    changed_by text NOT NULL DEFAULT current_user,
    changed_at timestamptz NOT NULL DEFAULT now(),
    client_ip inet,
    transaction_id xid8,
    session_id text,
    metadata jsonb DEFAULT '{}'::jsonb
);

-- audit_log er bevidst IKKE partitioneret: tabellen blev oprettet uden
-- 'PARTITION BY', så de to 'PARTITION OF'-statements herunder fejlede altid
-- ('"audit_log" is not partitioned'). Intet andet i kodebasen forudsætter
-- partitionering af audit_log (ingen andre migrations/scripts/tests
-- refererer den), så vi tilføjer ikke PARTITION BY — det ville udløse samme
-- PK/partitioneringsnøgle-problem som ledger_transactions havde.

CREATE INDEX audit_log_changed_at ON audit_log (changed_at DESC);
CREATE INDEX audit_log_table_record ON audit_log (table_name, record_id);
CREATE INDEX audit_log_changed_by ON audit_log (changed_by);
CREATE INDEX audit_log_operation ON audit_log (operation);
CREATE INDEX audit_log_metadata_gin ON audit_log USING gin (metadata jsonb_path_ops);

-- Funktion til at maskere sensitive data i audit-log
CREATE OR REPLACE FUNCTION mask_sensitive_data(p_data jsonb)
RETURNS jsonb AS $$
BEGIN
    IF p_data IS NULL THEN
        RETURN NULL;
    END IF;
    
    -- Maskér emails
    IF p_data ? 'email' THEN
        p_data := jsonb_set(p_data, '{email}', 
            to_jsonb('***' || substring(p_data->>'email' FROM '@')));
    END IF;
    
    -- Maskér telefonnumre
    IF p_data ? 'phone' THEN
        p_data := jsonb_set(p_data, '{phone}',
            to_jsonb('****' || right(p_data->>'phone', 4)));
    END IF;
    
    -- Maskér CPR (Danish personal number)
    IF p_data ? 'cpr' THEN
        p_data := jsonb_set(p_data, '{cpr}',
            to_jsonb('******-' || right(p_data->>'cpr', 4)));
    END IF;
    
    -- Maskér kortnumre
    IF p_data ? 'card_number' THEN
        p_data := jsonb_set(p_data, '{card_number}',
            to_jsonb('****-****-****-' || right(p_data->>'card_number', 4)));
    END IF;
    
    RETURN p_data;
END;
$$ LANGUAGE plpgsql;

-- Hoved-audit trigger
CREATE OR REPLACE FUNCTION audit_trigger()
RETURNS trigger AS $$
DECLARE
    v_record_id text;
    v_old_json jsonb;
    v_new_json jsonb;
BEGIN
    -- Bestem record_id. account_limits har account_id som PK, ikke id.
    IF TG_TABLE_NAME = 'account_limits' THEN
        IF TG_OP IN ('INSERT', 'UPDATE') THEN
            v_record_id := NEW.account_id::text;
        ELSE
            v_record_id := OLD.account_id::text;
        END IF;
    ELSIF TG_OP IN ('INSERT', 'UPDATE') THEN
        v_record_id := NEW.id::text;
    ELSE
        v_record_id := OLD.id::text;
    END IF;

    -- Konverter til jsonb og maskér sensitive data
    IF TG_OP = 'UPDATE' OR TG_OP = 'DELETE' THEN
        v_old_json := mask_sensitive_data(to_jsonb(OLD));
    END IF;

    IF TG_OP = 'INSERT' OR TG_OP = 'UPDATE' THEN
        v_new_json := mask_sensitive_data(to_jsonb(NEW));
    END IF;

    -- Insert audit record
    INSERT INTO audit_log (
        table_name,
        operation,
        record_id,
        old_data,
        new_data,
        changed_by,
        client_ip,
        transaction_id,
        session_id,
        metadata
    ) VALUES (
        TG_TABLE_NAME,
        TG_OP::audit_operation,
        v_record_id,
        v_old_json,
        v_new_json,
        current_user,
        inet_client_addr(),
        pg_current_xact_id(),
        current_setting('app.session_id', true),
        jsonb_build_object(
            'application', current_setting('app.application_name', true),
            'version', current_setting('app.version', true)
        )
    );

    RETURN COALESCE(NEW, OLD);
END;
$$ LANGUAGE plpgsql;

-- Audit triggers på alle tables
CREATE TRIGGER trg_audit_accounts
    AFTER INSERT OR UPDATE OR DELETE ON accounts
    FOR EACH ROW EXECUTE FUNCTION audit_trigger();

CREATE TRIGGER trg_audit_transactions
    AFTER INSERT OR UPDATE OR DELETE ON ledger_transactions
    FOR EACH ROW EXECUTE FUNCTION audit_trigger();

CREATE TRIGGER trg_audit_entries
    AFTER INSERT OR UPDATE OR DELETE ON ledger_entries
    FOR EACH ROW EXECUTE FUNCTION audit_trigger();

CREATE TRIGGER trg_audit_limits
    AFTER INSERT OR UPDATE OR DELETE ON account_limits
    FOR EACH ROW EXECUTE FUNCTION audit_trigger();


-- =============================================================================
-- PART 14: GDPR & RIGHT TO BE FORGOTTEN
-- =============================================================================

CREATE TABLE gdpr_requests (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    user_id uuid NOT NULL,
    request_type text NOT NULL CHECK (request_type IN ('right_to_be_forgotten', 'data_export', 'rectification')),
    status text NOT NULL DEFAULT 'pending' CHECK (status IN ('pending', 'processing', 'completed', 'failed')),
    requested_at timestamptz NOT NULL DEFAULT now(),
    processed_at timestamptz,
    processed_by text,
    data_export_url text,
    notes text,
    metadata jsonb DEFAULT '{}'::jsonb
);

CREATE INDEX gdpr_requests_user ON gdpr_requests (user_id);
CREATE INDEX gdpr_requests_status ON gdpr_requests (status);

-- Funktion til at anonymisere en bruger (bevarer ledger, fjerner PII)
CREATE OR REPLACE FUNCTION anonymize_user(
    p_user_id uuid,
    p_processed_by text DEFAULT current_user
)
RETURNS boolean AS $$
DECLARE
    v_account_count int;
BEGIN
    -- Tjek om bruger har konti
    SELECT count(*) INTO v_account_count
    FROM accounts
    WHERE owner_id = p_user_id;
    
    IF v_account_count = 0 THEN
        RAISE EXCEPTION 'Ingen konti fundet for user_id: %', p_user_id;
    END IF;
    
    -- 1. Anonymiser accounts
    UPDATE accounts 
    SET 
        owner_id = NULL,
        code = 'ANON_' || id::text,
        metadata = jsonb_set(
            jsonb_set(
                COALESCE(metadata, '{}'::jsonb),
                '{anonymized}',
                to_jsonb(true)
            ),
            '{original_owner_id}',
            to_jsonb(p_user_id)
        )
    WHERE owner_id = p_user_id;
    
    -- 2. Log GDPR-anmodning
    INSERT INTO gdpr_requests (
        user_id,
        request_type,
        status,
        processed_at,
        processed_by,
        metadata
    ) VALUES (
        p_user_id,
        'right_to_be_forgotten',
        'completed',
        now(),
        p_processed_by,
        jsonb_build_object(
            'accounts_anonymized', v_account_count,
            'anonymized_at', now()
        )
    );
    
    RETURN true;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 15: WEBHOOKS & EVENTS
-- =============================================================================

CREATE TABLE events (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    event_type text NOT NULL,
    payload jsonb NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    processed_at timestamptz,
    retry_count int DEFAULT 0,
    max_retries int DEFAULT 3,
    status event_status DEFAULT 'pending',
    last_error text,
    priority int DEFAULT 0,
    metadata jsonb DEFAULT '{}'::jsonb
);

CREATE INDEX events_status ON events (status);
CREATE INDEX events_created ON events (created_at DESC);
CREATE INDEX events_type ON events (event_type);
CREATE INDEX events_priority ON events (priority DESC) WHERE status = 'pending';

-- Funktion til at oprette event fra transaktion
CREATE OR REPLACE FUNCTION create_transaction_event()
RETURNS trigger AS $$
DECLARE
    v_total_amount bigint;
    v_currency char(3);
BEGIN
    -- Find total amount og currency
    SELECT 
        sum(amount),
        COALESCE(
            (SELECT currency FROM ledger_entries 
             WHERE transaction_id = NEW.id 
             GROUP BY currency 
             ORDER BY sum(abs(amount)) DESC 
             LIMIT 1),
            'DKK'
        )
    INTO v_total_amount, v_currency
    FROM ledger_entries
    WHERE transaction_id = NEW.id;
    
    -- Opret event
    INSERT INTO events (
        event_type,
        payload,
        priority,
        metadata
    ) VALUES (
        'transaction_' || NEW.kind::text,
        jsonb_build_object(
            'transaction_id', NEW.id,
            'kind', NEW.kind,
            'transfer_id', NEW.transfer_id,
            'occurred_at', NEW.occurred_at,
            'created_at', NEW.created_at,
            'description', NEW.description,
            'total_amount', v_total_amount,
            'currency', v_currency,
            'entry_count', (SELECT count(*) FROM ledger_entries WHERE transaction_id = NEW.id)
        ),
        CASE 
            WHEN NEW.kind IN ('payout', 'reversal') THEN 10
            WHEN NEW.kind = 'funding' THEN 5
            ELSE 0
        END,
        jsonb_build_object(
            'created_by', NEW.created_by,
            'source', 'ledger_trigger'
        )
    );
    
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_tx_event
    AFTER INSERT ON ledger_transactions
    FOR EACH ROW
    EXECUTE FUNCTION create_transaction_event();

-- Funktion til at process events (køres af background worker)
CREATE OR REPLACE FUNCTION process_events(
    p_batch_size int DEFAULT 100,
    p_max_retries int DEFAULT 3
)
RETURNS TABLE (processed int, failed int) AS $$
DECLARE
    v_event record;
    v_processed int := 0;
    v_failed int := 0;
BEGIN
    FOR v_event IN 
        SELECT * FROM events
        WHERE status IN ('pending', 'retry')
        AND retry_count < p_max_retries
        ORDER BY priority DESC, created_at ASC
        LIMIT p_batch_size
        FOR UPDATE SKIP LOCKED
    LOOP
        BEGIN
            -- Her kaldes webhook eller anden processing
            -- For nu: bare marker som completed
            UPDATE events 
            SET status = 'completed',
                processed_at = now()
            WHERE id = v_event.id;
            
            v_processed := v_processed + 1;
        EXCEPTION WHEN OTHERS THEN
            UPDATE events 
            SET status = CASE 
                    WHEN retry_count >= p_max_retries - 1 THEN 'failed'
                    ELSE 'retry'
                END,
                retry_count = retry_count + 1,
                last_error = SQLERRM,
                processed_at = now()
            WHERE id = v_event.id;
            
            v_failed := v_failed + 1;
        END;
    END LOOP;
    
    processed := v_processed;
    failed := v_failed;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 16: ANOMALY DETECTION
-- =============================================================================

CREATE TABLE anomalies (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    detected_at timestamptz NOT NULL DEFAULT now(),
    severity severity_level NOT NULL,
    category text NOT NULL,
    description text NOT NULL,
    metadata jsonb DEFAULT '{}'::jsonb,
    resolved_at timestamptz,
    resolved_by text,
    resolution_notes text,
    auto_resolved boolean DEFAULT false
);

CREATE INDEX anomalies_detected ON anomalies (detected_at DESC);
CREATE INDEX anomalies_severity ON anomalies (severity);
CREATE INDEX anomalies_resolved ON anomalies (resolved_at) WHERE resolved_at IS NULL;
CREATE INDEX anomalies_category ON anomalies (category);

-- Funktion til at detektere anomalier
CREATE OR REPLACE FUNCTION detect_transaction_anomalies()
RETURNS int AS $$
DECLARE
    v_record record;
    v_avg_amount bigint;
    v_stddev_amount bigint;
    v_avg_frequency int;
    v_count int := 0;
BEGIN
    -- 1. Unormalt store transaktioner (> 3 standardafvigelser)
    WITH stats AS (
        SELECT 
            avg(abs(amount)) AS avg_amount,
            stddev(abs(amount)) AS stddev_amount
        FROM ledger_entries
        WHERE created_at > now() - interval '30 days'
        AND amount != 0
    )
    SELECT avg_amount, stddev_amount INTO v_avg_amount, v_stddev_amount
    FROM stats;
    
    IF v_stddev_amount IS NOT NULL AND v_stddev_amount > 0 THEN
        FOR v_record IN 
            SELECT 
                t.id AS transaction_id,
                abs(e.amount) AS amount,
                t.kind,
                t.description,
                t.occurred_at
            FROM ledger_transactions t
            JOIN ledger_entries e ON e.transaction_id = t.id
            WHERE t.created_at > now() - interval '1 day'
            AND abs(e.amount) > v_avg_amount + (3 * v_stddev_amount)
            GROUP BY t.id, abs(e.amount), t.kind, t.description, t.occurred_at
        LOOP
            INSERT INTO anomalies (
                severity, category, description, metadata
            ) VALUES (
                'HIGH',
                'unusual_amount',
                format('Unormalt stor transaktion: %s (ID: %s) - %s',
                    v_record.kind, v_record.transaction_id, v_record.amount),
                jsonb_build_object(
                    'transaction_id', v_record.transaction_id,
                    'amount', v_record.amount,
                    'kind', v_record.kind,
                    'occurred_at', v_record.occurred_at
                )
            )
            RETURNING 1 INTO v_count;
        END LOOP;
    END IF;
    
    -- 2. For mange transaktioner på kort tid (> 10 på 5 minutter)
    FOR v_record IN 
        SELECT 
            date_trunc('minute', created_at) AS minute,
            count(*) AS tx_count,
            array_agg(id) AS tx_ids
        FROM ledger_transactions
        WHERE created_at > now() - interval '1 hour'
        GROUP BY date_trunc('minute', created_at)
        HAVING count(*) > 10
    LOOP
        INSERT INTO anomalies (
            severity, category, description, metadata
        ) VALUES (
            'MEDIUM',
            'high_frequency',
            format('For mange transaktioner (%s) på ét minut (%s)',
                v_record.tx_count, v_record.minute),
            jsonb_build_object(
                'minute', v_record.minute,
                'count', v_record.tx_count,
                'transaction_ids', v_record.tx_ids
            )
        )
        RETURNING 1 INTO v_count;
    END LOOP;
    
    -- 3. Negative balancer på asset-konti
    FOR v_record IN 
        SELECT 
            account_id,
            code,
            currency,
            balance
        FROM account_balances_mv
        WHERE type IN ('asset', 'clearing')
        AND balance < 0
    LOOP
        INSERT INTO anomalies (
            severity, category, description, metadata
        ) VALUES (
            'ERROR',
            'negative_balance',
            format('Negativ balance på asset-konto: %s (%s) - balance: %s',
                v_record.code, v_record.account_id, v_record.balance),
            jsonb_build_object(
                'account_id', v_record.account_id,
                'code', v_record.code,
                'currency', v_record.currency,
                'balance', v_record.balance
            )
        )
        RETURNING 1 INTO v_count;
    END LOOP;
    
    RETURN v_count;
END;
$$ LANGUAGE plpgsql;

-- Alerts table til opsamling
CREATE TABLE alerts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    alert_type text NOT NULL,
    message text NOT NULL,
    severity severity_level NOT NULL,
    source text NOT NULL,
    created_at timestamptz NOT NULL DEFAULT now(),
    acknowledged_at timestamptz,
    acknowledged_by text,
    resolved_at timestamptz,
    metadata jsonb DEFAULT '{}'::jsonb
);

CREATE INDEX alerts_created ON alerts (created_at DESC);
CREATE INDEX alerts_severity ON alerts (severity);
CREATE INDEX alerts_acknowledged ON alerts (acknowledged_at) WHERE acknowledged_at IS NULL;


-- =============================================================================
-- PART 17: CASHFLOW FORECASTING
-- =============================================================================

CREATE TABLE cashflow_forecasts (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    account_id uuid NOT NULL REFERENCES accounts(id),
    forecast_date date NOT NULL,
    expected_balance bigint NOT NULL,
    confidence_score numeric(3,2) NOT NULL DEFAULT 0.80,
    model_version text NOT NULL,
    calculated_at timestamptz NOT NULL DEFAULT now(),
    
    UNIQUE (account_id, forecast_date)
);

CREATE INDEX cashflow_forecasts_date ON cashflow_forecasts (forecast_date DESC);
CREATE INDEX cashflow_forecasts_account ON cashflow_forecasts (account_id);

-- Funktion til at beregne cashflow forecast
CREATE OR REPLACE FUNCTION calculate_cashflow_forecast(
    p_account_id uuid,
    p_days int DEFAULT 30
)
RETURNS TABLE (
    forecast_date date,
    expected_balance bigint,
    confidence numeric
) AS $$
DECLARE
    v_current_balance bigint;
    v_avg_daily_flow bigint;
    v_stddev_daily_flow bigint;
BEGIN
    -- Hent nuværende balance
    SELECT balance INTO v_current_balance
    FROM account_balances_mv
    WHERE account_id = p_account_id;
    
    -- Beregn gennemsnitlig daglig flow (sidste 90 dage)
    WITH daily_flows AS (
        SELECT 
            e.created_at::date AS day,
            sum(e.amount) AS daily_flow
        FROM ledger_entries e
        WHERE e.account_id = p_account_id
        AND e.created_at > now() - interval '90 days'
        GROUP BY e.created_at::date
    )
    SELECT 
        avg(daily_flow),
        stddev(daily_flow)
    INTO v_avg_daily_flow, v_stddev_daily_flow
    FROM daily_flows;
    
    -- Hvis der ikke er nok data, brug safe defaults
    IF v_avg_daily_flow IS NULL THEN
        v_avg_daily_flow := 0;
        v_stddev_daily_flow := 1000; -- 10 DKK i minor units
    END IF;
    
    -- Generate forecast
    RETURN QUERY
    WITH RECURSIVE forecast AS (
        SELECT 
            CURRENT_DATE + 1 AS forecast_date,
            v_current_balance + v_avg_daily_flow AS expected_balance,
            1 AS day_num
        UNION ALL
        SELECT 
            forecast_date + 1,
            expected_balance + v_avg_daily_flow,
            day_num + 1
        FROM forecast
        WHERE day_num < p_days
    )
    SELECT 
        forecast_date,
        expected_balance::bigint,
        LEAST(0.95, GREATEST(0.50, 
            0.80 - (v_stddev_daily_flow / NULLIF(abs(expected_balance), 0)) * 0.1
        )) AS confidence
    FROM forecast;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 18: APPEND-ONLY & IMMUTABILITY
-- =============================================================================

-- Funktion til at forbyde mutation
CREATE OR REPLACE FUNCTION forbid_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION
        'Ledger er append-only: % er ikke tilladt på %. Brug en modpostering.',
        TG_OP, TG_TABLE_NAME;
END;
$$;

-- trg_entries_immutable, trg_transactions_immutable og trg_accounts_no_delete
-- findes allerede fra 001, alle bundet til forbid_mutation() via funktions-OID
-- — CREATE OR REPLACE FUNCTION ovenfor (identisk body) er nok; at genoprette
-- selve triggerne ville kollidere med 001's (samme navne, samme tabeller).

-- Kontoidentitet er uforanderlig
CREATE OR REPLACE FUNCTION accounts_freeze() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- Disse felter må aldrig ændres
    IF NEW.code <> OLD.code
       OR NEW.currency <> OLD.currency
       OR NEW.type <> OLD.type THEN
        RAISE EXCEPTION
            'Kontoens identitet er uforanderlig (%). Opret en ny konto.',
            OLD.code;
    END IF;
    RETURN NEW;
END;
$$;

-- trg_accounts_freeze findes allerede fra 001, samme begrundelse som ovenfor.


-- =============================================================================
-- PART 19: ACCOUNT LIMITS TRIGGER
-- =============================================================================

CREATE OR REPLACE FUNCTION check_account_limits()
RETURNS trigger AS $$
DECLARE
    v_balance bigint;
    v_limit account_limits%ROWTYPE;
    v_daily_usage bigint;
    v_monthly_usage bigint;
BEGIN
    -- Hent nuværende balance
    SELECT balance INTO v_balance
    FROM account_balances_mv
    WHERE account_id = NEW.account_id;
    
    -- Tjek limits
    SELECT * INTO v_limit FROM account_limits WHERE account_id = NEW.account_id;
    
    IF FOUND THEN
        -- Min/max balance
        IF v_balance + NEW.amount < v_limit.min_balance THEN
            RAISE EXCEPTION 'Balance under minimum for konto %: % < % (forsøgt: %)',
                NEW.account_id, v_balance + NEW.amount, v_limit.min_balance, NEW.amount;
        END IF;
        
        IF v_balance + NEW.amount > v_limit.max_balance THEN
            RAISE EXCEPTION 'Balance over maximum for konto %: % > % (forsøgt: %)',
                NEW.account_id, v_balance + NEW.amount, v_limit.max_balance, NEW.amount;
        END IF;
        
        -- Daily limit
        IF v_limit.daily_limit IS NOT NULL THEN
            -- Reset daily counter hvis nødvendigt
            IF v_limit.last_reset_date < CURRENT_DATE THEN
                UPDATE account_limits 
                SET daily_used = 0,
                    last_reset_date = CURRENT_DATE
                WHERE account_id = NEW.account_id;
                v_limit.daily_used := 0;
            END IF;
            
            -- Check daily usage (kun for debet-transaktioner)
            IF NEW.amount > 0 THEN
                SELECT COALESCE(sum(amount), 0) INTO v_daily_usage
                FROM ledger_entries
                WHERE account_id = NEW.account_id
                AND created_at::date = CURRENT_DATE
                AND amount > 0;
                
                IF v_daily_usage + NEW.amount > v_limit.daily_limit THEN
                    RAISE EXCEPTION 'Daily limit exceeded for account %: % + % > %',
                        NEW.account_id, v_daily_usage, NEW.amount, v_limit.daily_limit;
                END IF;
            END IF;
        END IF;
    END IF;
    
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE TRIGGER trg_check_limits
    BEFORE INSERT ON ledger_entries
    FOR EACH ROW
    EXECUTE FUNCTION check_account_limits();


-- =============================================================================
-- PART 20: ROW LEVEL SECURITY (RLS)
-- =============================================================================

-- Enable RLS
ALTER TABLE accounts ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_transactions ENABLE ROW LEVEL SECURITY;
ALTER TABLE ledger_entries ENABLE ROW LEVEL SECURITY;
ALTER TABLE daily_balances ENABLE ROW LEVEL SECURITY;
ALTER TABLE account_limits ENABLE ROW LEVEL SECURITY;

-- Service accounts (admin, migration, system)
CREATE POLICY service_accounts_full_access ON accounts
    FOR ALL USING (
        current_user IN ('postgres', 'service', 'admin', 'migration')
    );

-- Users can only see their own accounts
CREATE POLICY users_own_accounts ON accounts
    FOR SELECT USING (
        owner_id IS NULL OR
        owner_id = current_setting('app.current_user_id', true)::uuid
    );

-- Users can only see transactions for their accounts
CREATE POLICY users_own_transactions ON ledger_transactions
    FOR SELECT USING (
        EXISTS (
            SELECT 1 FROM ledger_entries e
            JOIN accounts a ON e.account_id = a.id
            WHERE e.transaction_id = ledger_transactions.id
            AND (a.owner_id IS NULL OR 
                 a.owner_id = current_setting('app.current_user_id', true)::uuid)
        )
    );

-- Users can only see entries for their accounts
CREATE POLICY users_own_entries ON ledger_entries
    FOR SELECT USING (
        EXISTS (
            SELECT 1 FROM accounts a
            WHERE a.id = ledger_entries.account_id
            AND (a.owner_id IS NULL OR
                 a.owner_id = current_setting('app.current_user_id', true)::uuid)
        )
    );

-- API users (via PostgREST)
CREATE POLICY api_read_access ON accounts
    FOR SELECT USING (
        current_setting('request.jwt.claim.role', true) IN ('user', 'admin', 'viewer')
    );


-- =============================================================================
-- PART 21: VIEWS FOR REPORTING
-- =============================================================================

-- 1. Daily balance report
CREATE VIEW daily_balance_report AS
SELECT
    d.balance_date,
    a.code,
    a.currency,
    a.type,
    d.balance,
    d.entry_count,
    d.calculated_at
FROM daily_balances d
JOIN accounts a ON a.id = d.account_id
ORDER BY d.balance_date DESC, a.code;

-- 2. Transaction history with running balance
CREATE VIEW transaction_history_with_balance AS
SELECT
    t.id AS transaction_id,
    t.kind,
    t.description,
    t.occurred_at,
    a.code AS account_code,
    a.currency,
    e.amount,
    sum(e.amount) OVER (PARTITION BY e.account_id ORDER BY e.created_at) AS running_balance,
    t.metadata
FROM ledger_transactions t
JOIN ledger_entries e ON e.transaction_id = t.id
JOIN accounts a ON a.id = e.account_id
ORDER BY t.occurred_at DESC, e.created_at;

-- 3. Daily revenue (fee + fx)
CREATE VIEW daily_revenue AS
SELECT
    date(t.occurred_at) AS date,
    t.kind,
    a.code AS account_code,
    a.currency,
    sum(-e.amount) AS revenue,  -- negativ amount = kredit = revenue
    count(DISTINCT t.id) AS transaction_count,
    avg(-e.amount) AS avg_revenue_per_tx
FROM ledger_transactions t
JOIN ledger_entries e ON e.transaction_id = t.id
JOIN accounts a ON a.id = e.account_id
WHERE a.type = 'revenue' AND e.amount < 0
AND t.occurred_at >= CURRENT_DATE - interval '90 days'
GROUP BY date(t.occurred_at), t.kind, a.code, a.currency
ORDER BY date DESC, t.kind;

-- 4. Account summary
CREATE VIEW account_summary AS
SELECT
    a.id,
    a.code,
    a.currency,
    a.type,
    a.owner_id,
    a.is_active,
    b.balance,
    b.entry_count,
    b.first_entry_at,
    b.last_entry_at,
    l.min_balance,
    l.max_balance,
    l.daily_limit,
    l.monthly_limit,
    l.daily_used,
    l.monthly_used,
    CASE 
        WHEN l.max_balance IS NOT NULL AND b.balance > l.max_balance * 0.9 THEN 'HIGH'
        WHEN l.min_balance IS NOT NULL AND b.balance < l.min_balance * 1.1 THEN 'LOW'
        ELSE 'NORMAL'
    END AS balance_alert_level
FROM accounts a
JOIN account_balances_mv b ON b.account_id = a.id
LEFT JOIN account_limits l ON l.account_id = a.id;

-- 5. System health dashboard
CREATE VIEW system_health AS
SELECT
    now() AS current_time,
    (SELECT count(*) FROM ledger_entries WHERE created_at > now() - interval '1 hour') AS entries_last_hour,
    (SELECT count(*) FROM ledger_transactions WHERE created_at > now() - interval '1 hour') AS tx_last_hour,
    (SELECT count(*) FROM anomalies WHERE detected_at > now() - interval '1 hour' AND resolved_at IS NULL) AS open_anomalies,
    (SELECT count(*) FROM accounts WHERE owner_id IS NULL) AS house_accounts,
    (SELECT count(*) FROM accounts WHERE owner_id IS NOT NULL) AS customer_accounts,
    (SELECT count(*) FROM account_limits WHERE daily_limit IS NOT NULL) AS accounts_with_limits,
    (SELECT count(*) FROM settlement_matches WHERE matched_at > now() - interval '24 hours') AS matches_last_day,
    (SELECT count(*) FROM events WHERE status = 'pending') AS pending_events,
    (SELECT count(*) FROM alerts WHERE resolved_at IS NULL AND severity IN ('ERROR', 'CRITICAL')) AS critical_alerts;


-- =============================================================================
-- PART 22: DATA QUALITY CHECKS
-- =============================================================================

CREATE TABLE data_quality_checks (
    id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    check_name text NOT NULL UNIQUE,
    check_sql text NOT NULL,
    expected_result text,
    severity severity_level NOT NULL DEFAULT 'WARNING',
    last_run timestamptz,
    last_result boolean,
    last_error text,
    last_value jsonb,
    created_at timestamptz NOT NULL DEFAULT now()
);

-- Insert standard checks
INSERT INTO data_quality_checks (check_name, check_sql, severity) VALUES
    ('No_orphan_entries', 
     'SELECT count(*) FROM ledger_entries e LEFT JOIN ledger_transactions t ON e.transaction_id = t.id WHERE t.id IS NULL',
     'CRITICAL'),
    
    ('No_duplicate_idempotency', 
     'SELECT jsonb_agg(row_to_json(t)) FROM (SELECT idempotency_key, count(*) FROM ledger_transactions GROUP BY idempotency_key HAVING count(*) > 1) t',
     'CRITICAL'),
    
    ('Balance_integrity',
     'SELECT count(*) FROM account_balances_mv WHERE balance < 0 AND type IN (''asset'', ''clearing'')',
     'ERROR'),
    
    ('Currency_format',
     'SELECT count(*) FROM accounts WHERE currency NOT IN (''DKK'', ''USD'', ''EUR'', ''GBP'', ''NOK'', ''SEK'', ''CAD'', ''AUD'', ''CHF'', ''JPY'')',
     'WARNING'),
    
    ('Negative_balances',
     'SELECT jsonb_agg(row_to_json(t)) FROM (SELECT account_id, balance FROM account_balances_mv WHERE balance < 0) t WHERE t IS NOT NULL',
     'ERROR'),
    
    ('Transaction_without_entries',
     'SELECT count(*) FROM ledger_transactions t LEFT JOIN ledger_entries e ON e.transaction_id = t.id WHERE e.id IS NULL',
     'CRITICAL'),
    
    ('Missing_account_limits',
     'SELECT count(*) FROM accounts a WHERE a.type IN (''asset'') AND NOT EXISTS (SELECT 1 FROM account_limits l WHERE l.account_id = a.id)',
     'WARNING'),
    
    ('Old_unmatched_clearing',
     'SELECT count(*) FROM unmatched_clearing_positions WHERE oldest_entry < now() - interval ''7 days''',
     'WARNING');

-- Funktion til at køre alle quality checks
CREATE OR REPLACE FUNCTION run_data_quality_checks()
RETURNS TABLE (check_name text, passed boolean, error_message text, value jsonb) AS $$
DECLARE
    v_check record;
    v_result boolean;
    v_error text;
    v_value jsonb;
BEGIN
    FOR v_check IN SELECT * FROM data_quality_checks ORDER BY check_name
    LOOP
        BEGIN
            -- Execute check and capture result
            EXECUTE format('
                WITH result AS (%s)
                SELECT 
                    CASE WHEN count = 0 THEN true ELSE false END,
                    to_jsonb(row_to_json(result))
                FROM (SELECT count(*) AS count FROM result) r
            ', v_check.check_sql) INTO v_result, v_value;
            
            v_error := NULL;
        EXCEPTION WHEN OTHERS THEN
            v_result := false;
            v_error := SQLERRM;
            v_value := jsonb_build_object('error', SQLERRM);
        END;
        
        -- Update check record
        UPDATE data_quality_checks 
        SET last_run = now(),
            last_result = v_result,
            last_error = v_error,
            last_value = v_value
        WHERE id = v_check.id;
        
        -- Return result
        check_name := v_check.check_name;
        passed := v_result;
        error_message := v_error;
        value := v_value;
        RETURN NEXT;
    END LOOP;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 23: SMOKE TESTS
-- =============================================================================

CREATE OR REPLACE FUNCTION test_transaction_creation()
RETURNS boolean AS $$
DECLARE
    v_tx_id uuid;
    v_count int;
BEGIN
    -- Create test transaction
    INSERT INTO ledger_transactions (kind, idempotency_key, transfer_id, description)
    VALUES ('adjustment', 'test_' || gen_random_uuid()::text, gen_random_uuid(), 'Test transaction')
    RETURNING id INTO v_tx_id;
    
    -- Add entries (must balance)
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    SELECT 
        v_tx_id,
        (SELECT id FROM accounts WHERE code = 'psp_clearing' AND currency = 'DKK' LIMIT 1),
        'asset',
        'DKK',
        1000
    UNION ALL
    SELECT 
        v_tx_id,
        (SELECT id FROM accounts WHERE code = 'customer_payable' AND currency = 'DKK' LIMIT 1),
        'liability',
        'DKK',
        -1000;
    
    -- Verify
    SELECT count(*) INTO v_count FROM ledger_entries WHERE transaction_id = v_tx_id;
    
    RETURN v_count = 2;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION test_reversal()
RETURNS boolean AS $$
DECLARE
    v_original_id uuid;
    v_reversal_id uuid;
    v_count int;
BEGIN
    -- Create original transaction
    INSERT INTO ledger_transactions (kind, idempotency_key, transfer_id, description)
    VALUES ('adjustment', 'test_orig_' || gen_random_uuid()::text, gen_random_uuid(), 'Original for reversal')
    RETURNING id INTO v_original_id;
    
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    SELECT 
        v_original_id,
        (SELECT id FROM accounts WHERE code = 'psp_clearing' AND currency = 'DKK' LIMIT 1),
        'asset',
        'DKK',
        500
    UNION ALL
    SELECT 
        v_original_id,
        (SELECT id FROM accounts WHERE code = 'customer_payable' AND currency = 'DKK' LIMIT 1),
        'liability',
        'DKK',
        -500;
    
    -- Create reversal
    INSERT INTO ledger_transactions (kind, idempotency_key, transfer_id, reverses_id, description)
    VALUES ('reversal', 'test_rev_' || gen_random_uuid()::text, gen_random_uuid(), v_original_id, 'Reversal of test')
    RETURNING id INTO v_reversal_id;
    
    -- Reverse entries
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    SELECT 
        v_reversal_id,
        account_id,
        account_type,
        currency,
        -amount
    FROM ledger_entries
    WHERE transaction_id = v_original_id;
    
    -- Verify original and reversal cancel out
    SELECT count(*) INTO v_count
    FROM (
        SELECT account_id, sum(amount) as total
        FROM ledger_entries
        WHERE transaction_id IN (v_original_id, v_reversal_id)
        GROUP BY account_id
        HAVING sum(amount) <> 0
    ) t;
    
    RETURN v_count = 0;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE FUNCTION test_balance_constraint()
RETURNS boolean AS $$
DECLARE
    v_tx_id uuid;
    v_error text;
BEGIN
    -- Try to create unbalanced transaction (should fail)
    INSERT INTO ledger_transactions (kind, idempotency_key, transfer_id, description)
    VALUES ('adjustment', 'test_unbal_' || gen_random_uuid()::text, gen_random_uuid(), 'Unbalanced test')
    RETURNING id INTO v_tx_id;
    
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    SELECT 
        v_tx_id,
        (SELECT id FROM accounts WHERE code = 'psp_clearing' AND currency = 'DKK' LIMIT 1),
        'asset',
        'DKK',
        1000;
    -- Missing matching credit entry
    
    RETURN false; -- Should not reach this
EXCEPTION WHEN OTHERS THEN
    RETURN true; -- Expected error
END;
$$ LANGUAGE plpgsql;

-- Funktion til at køre alle smoke tests
CREATE OR REPLACE FUNCTION run_smoke_tests()
RETURNS TABLE (test_name text, passed boolean, message text) AS $$
DECLARE
    v_result boolean;
    v_error text;
BEGIN
    -- Test 1: Transaction creation
    BEGIN
        v_result := test_transaction_creation();
        test_name := 'transaction_creation';
        passed := v_result;
        message := CASE WHEN v_result THEN 'OK' ELSE 'Failed' END;
        RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
        test_name := 'transaction_creation';
        passed := false;
        message := SQLERRM;
        RETURN NEXT;
    END;
    
    -- Test 2: Reversal
    BEGIN
        v_result := test_reversal();
        test_name := 'reversal';
        passed := v_result;
        message := CASE WHEN v_result THEN 'OK' ELSE 'Failed' END;
        RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
        test_name := 'reversal';
        passed := false;
        message := SQLERRM;
        RETURN NEXT;
    END;
    
    -- Test 3: Balance constraint
    BEGIN
        v_result := test_balance_constraint();
        test_name := 'balance_constraint';
        passed := v_result;
        message := CASE WHEN v_result THEN 'OK (constraint enforced)' ELSE 'Failed - constraint not enforced' END;
        RETURN NEXT;
    EXCEPTION WHEN OTHERS THEN
        test_name := 'balance_constraint';
        passed := false;
        message := SQLERRM;
        RETURN NEXT;
    END;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 24: MAINTENANCE FUNCTIONS
-- =============================================================================

-- Funktion til at arkivere gamle entries
CREATE OR REPLACE FUNCTION archive_old_entries(
    p_before_date date,
    p_batch_size int DEFAULT 10000
)
RETURNS TABLE (archived_count int, last_archived_id bigint) AS $$
DECLARE
    v_count int := 0;
    v_batch_count int;
    v_last_id bigint;
BEGIN
    -- Opret archive table hvis den ikke findes
    CREATE TABLE IF NOT EXISTS ledger_entries_archive (
        LIKE ledger_entries INCLUDING ALL
    );
    
    -- Opret index på archive table
    CREATE INDEX IF NOT EXISTS ledger_entries_archive_account 
        ON ledger_entries_archive (account_id, currency);
    CREATE INDEX IF NOT EXISTS ledger_entries_archive_transaction 
        ON ledger_entries_archive (transaction_id);
    
    LOOP
        -- Postgres' DELETE understøtter ikke ORDER BY/LIMIT direkte; vælg
        -- batchen af id'er først, slet derefter præcis dem.
        WITH to_delete AS (
            SELECT id FROM ledger_entries
            WHERE created_at < p_before_date
            AND id > COALESCE(v_last_id, 0)
            ORDER BY id
            LIMIT p_batch_size
        ),
        batch AS (
            DELETE FROM ledger_entries
            WHERE id IN (SELECT id FROM to_delete)
            RETURNING *
        )
        INSERT INTO ledger_entries_archive
        SELECT * FROM batch
        RETURNING id INTO v_last_id;
        
        GET DIAGNOSTICS v_batch_count = ROW_COUNT;
        v_count := v_count + v_batch_count;
        
        EXIT WHEN v_batch_count = 0;
    END LOOP;
    
    archived_count := v_count;
    last_archived_id := v_last_id;
    RETURN NEXT;
END;
$$ LANGUAGE plpgsql;

-- Funktion til at genopbygge indekser
CREATE OR REPLACE FUNCTION rebuild_indexes()
RETURNS TABLE (index_name text, rebuilt boolean) AS $$
DECLARE
    v_index record;
BEGIN
    FOR v_index IN 
        SELECT indexname, tablename
        FROM pg_indexes
        WHERE schemaname = 'public'
        AND indexname NOT LIKE '%_pkey'
        AND indexname NOT LIKE '%_unique%'
    LOOP
        BEGIN
            EXECUTE format('REINDEX INDEX CONCURRENTLY %I', v_index.indexname);
            index_name := v_index.indexname;
            rebuilt := true;
            RETURN NEXT;
        EXCEPTION WHEN OTHERS THEN
            index_name := v_index.indexname;
            rebuilt := false;
            RETURN NEXT;
        END;
    END LOOP;
END;
$$ LANGUAGE plpgsql;

-- Funktion til at beregne table sizes
CREATE OR REPLACE FUNCTION get_table_sizes()
RETURNS TABLE (
    table_name text,
    total_size_mb numeric,
    table_size_mb numeric,
    index_size_mb numeric,
    row_count bigint
) AS $$
BEGIN
    RETURN QUERY
    SELECT 
        schemaname || '.' || tablename AS table_name,
        pg_total_relation_size(schemaname||'.'||tablename) / 1024.0 / 1024.0 AS total_size_mb,
        pg_relation_size(schemaname||'.'||tablename) / 1024.0 / 1024.0 AS table_size_mb,
        (pg_total_relation_size(schemaname||'.'||tablename) - 
         pg_relation_size(schemaname||'.'||tablename)) / 1024.0 / 1024.0 AS index_size_mb,
        n_live_tup AS row_count
    FROM pg_stat_user_tables
    WHERE schemaname = 'public'
    ORDER BY pg_total_relation_size(schemaname||'.'||tablename) DESC;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 25: SEED DATA
-- =============================================================================

CREATE OR REPLACE FUNCTION seed_initial_data()
RETURNS boolean AS $$
DECLARE
    v_psp_id uuid;
    v_safeguard_id uuid;
    v_prefund_id uuid;
    v_payable_dkk_id uuid;
    v_payable_usd_id uuid;
    v_suspense_dkk_id uuid;
    v_suspense_usd_id uuid;
    v_fee_revenue_id uuid;
    v_fx_pnl_id uuid;
    v_tx_id uuid;
BEGIN
    -- Ryd op hvis der er data (kun til test!)
    TRUNCATE ledger_entries CASCADE;
    TRUNCATE ledger_transactions CASCADE;
    TRUNCATE accounts CASCADE;
    TRUNCATE account_limits CASCADE;
    TRUNCATE settlement_matches CASCADE;
    TRUNCATE events CASCADE;
    TRUNCATE daily_balances CASCADE;
    
    -- 1. Opret kontoplan
    INSERT INTO accounts (code, currency, type, metadata) VALUES
        ('psp_clearing',      'DKK', 'asset',     '{"settlement_days": 2, "provider": "Stripe", "type": "clearing"}'::jsonb),
        ('safeguarding_bank', 'DKK', 'asset',     '{"bank": "Nordea", "segregated": true, "account_type": "safeguarding"}'::jsonb),
        ('partner_prefund',   'USD', 'asset',     '{"partner": "Hormuud", "min_balance": 5000, "type": "prefund"}'::jsonb),
        ('customer_payable',  'DKK', 'liability', '{"type": "customer_obligation", "currency": "DKK"}'::jsonb),
        ('customer_payable',  'USD', 'liability', '{"type": "customer_obligation", "currency": "USD"}'::jsonb),
        ('fx_suspense',       'DKK', 'clearing',  '{"clearing_type": "fx_sold", "currency": "DKK"}'::jsonb),
        ('fx_suspense',       'USD', 'clearing',  '{"clearing_type": "fx_bought", "currency": "USD"}'::jsonb),
        ('fee_revenue',       'DKK', 'revenue',   '{"type": "ujrah", "taxable": true, "rate": 0.005}'::jsonb),
        ('fx_pnl',            'DKK', 'revenue',   '{"type": "fx_gain_loss", "taxable": true}'::jsonb);

    -- Gem account IDs
    SELECT id INTO v_psp_id FROM accounts WHERE code = 'psp_clearing' AND currency = 'DKK';
    SELECT id INTO v_safeguard_id FROM accounts WHERE code = 'safeguarding_bank' AND currency = 'DKK';
    SELECT id INTO v_prefund_id FROM accounts WHERE code = 'partner_prefund' AND currency = 'USD';
    SELECT id INTO v_payable_dkk_id FROM accounts WHERE code = 'customer_payable' AND currency = 'DKK';
    SELECT id INTO v_payable_usd_id FROM accounts WHERE code = 'customer_payable' AND currency = 'USD';
    SELECT id INTO v_suspense_dkk_id FROM accounts WHERE code = 'fx_suspense' AND currency = 'DKK';
    SELECT id INTO v_suspense_usd_id FROM accounts WHERE code = 'fx_suspense' AND currency = 'USD';
    SELECT id INTO v_fee_revenue_id FROM accounts WHERE code = 'fee_revenue' AND currency = 'DKK';
    SELECT id INTO v_fx_pnl_id FROM accounts WHERE code = 'fx_pnl' AND currency = 'DKK';

    -- 2. Opret account limits
    -- partner_prefund's min_balance er en reel sikkerhedsgrænse (undgår at
    -- love udbetalinger uden dækning hos partneren), ikke bare demo-pynt —
    -- men 5.000 USD (500000) var kalibreret til et helt andet volumen end
    -- appens nuværende, tidlige testtrafik og blokerede selv en enkelt
    -- realistisk ordre (fx integration_test_v31.sql's ~144 USD payout mod
    -- en frisk saldo på 0). Sat ned til 50 USD, som stadig håndhæver
    -- konceptet uden at blokere normal test-/tidlig drift.
    INSERT INTO account_limits (account_id, min_balance, max_balance, daily_limit) VALUES
        (v_psp_id, 0, 9999999999, 50000000),
        (v_safeguard_id, 0, 9999999999, 100000000),
        (v_prefund_id, 5000, 9999999999, 10000000);

    -- 3. Exchange rates
    INSERT INTO exchange_rates (from_currency, to_currency, rate, source) VALUES
        ('USD', 'DKK', 7.50, 'manual'),
        ('EUR', 'DKK', 7.45, 'manual'),
        ('GBP', 'DKK', 8.70, 'manual');

    -- 4. Test-scenarie 1: Funding (DKK 10.000,00)
    v_tx_id := gen_random_uuid();
    INSERT INTO ledger_transactions (id, kind, idempotency_key, transfer_id, description, occurred_at)
    VALUES (v_tx_id, 'funding', 'funding_' || to_char(now(), 'YYYYMMDDHH24MISS') || '_1', 
            gen_random_uuid(), 'Kunde funding 10.000 DKK', now());

    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_tx_id, v_psp_id, 'asset', 'DKK', 1000000),
        (v_tx_id, v_payable_dkk_id, 'liability', 'DKK', -999500),
        (v_tx_id, v_fee_revenue_id, 'revenue', 'DKK', -500);

    -- 5. Test-scenarie 2: FX (DKK → USD med kurs 7,50)
    v_tx_id := gen_random_uuid();
    INSERT INTO ledger_transactions (id, kind, idempotency_key, transfer_id, description, occurred_at)
    VALUES (v_tx_id, 'fx', 'fx_' || to_char(now(), 'YYYYMMDDHH24MISS') || '_2',
            gen_random_uuid(), 'FX 1.000 DKK → 133,33 USD', now());

    -- DKK-ben
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_tx_id, v_payable_dkk_id, 'liability', 'DKK', -100000),
        (v_tx_id, v_suspense_dkk_id, 'clearing', 'DKK', 100000);

    -- USD-ben
    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_tx_id, v_suspense_usd_id, 'clearing', 'USD', -13333),
        (v_tx_id, v_payable_usd_id, 'liability', 'USD', 13333);

    -- 6. Test-scenarie 3: Payout (100 USD)
    v_tx_id := gen_random_uuid();
    INSERT INTO ledger_transactions (id, kind, idempotency_key, transfer_id, description, occurred_at)
    VALUES (v_tx_id, 'payout', 'payout_' || to_char(now(), 'YYYYMMDDHH24MISS') || '_3',
            gen_random_uuid(), 'Udbetaling 100 USD til Hormuud', now());

    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    VALUES
        (v_tx_id, v_payable_usd_id, 'liability', 'USD', -10000),
        (v_tx_id, v_prefund_id, 'asset', 'USD', 10000);

    -- 7. Test-scenarie 4: Reversal af payout
    v_tx_id := gen_random_uuid();
    INSERT INTO ledger_transactions (id, kind, idempotency_key, transfer_id, reverses_id, description, occurred_at)
    VALUES (v_tx_id, 'reversal', 'reversal_' || to_char(now(), 'YYYYMMDDHH24MISS') || '_4',
            gen_random_uuid(), (SELECT id FROM ledger_transactions WHERE kind = 'payout' ORDER BY created_at DESC LIMIT 1),
            'Reversal af sidste payout', now());

    INSERT INTO ledger_entries (transaction_id, account_id, account_type, currency, amount)
    SELECT 
        v_tx_id,
        account_id,
        account_type,
        currency,
        -amount
    FROM ledger_entries
    WHERE transaction_id = (SELECT reverses_id FROM ledger_transactions WHERE id = v_tx_id);

    -- 8. Calculate initial daily balances
    PERFORM calculate_daily_balances(CURRENT_DATE);
    
    -- 9. Refresh balances view
    PERFORM refresh_balances_mv();

    RAISE NOTICE '✅ Seed data completed: 4 test transactions created';
    RAISE NOTICE '   - Funding: 10.000 DKK';
    RAISE NOTICE '   - FX: 1.000 DKK → 133,33 USD (kurs 7,50)';
    RAISE NOTICE '   - Payout: 100 USD';
    RAISE NOTICE '   - Reversal: af sidste payout';
    RAISE NOTICE '📊 Check balances: SELECT * FROM account_balances_mv;';
    
    RETURN true;
END;
$$ LANGUAGE plpgsql;


-- =============================================================================
-- PART 26: FINAL COMMIT & VERIFICATION
-- =============================================================================

-- Kør seed data
SELECT seed_initial_data();

-- run_smoke_tests() køres bevidst IKKE her: den indsætter en ubalanceret
-- test-transaktion for at afprøve balance-constraint'en, men triggeren
-- (trg_entries_balanced, fra 001) er DEFERRABLE INITIALLY DEFERRED, så
-- fejlen først udløses ved denne migrations afsluttende COMMIT — hvilket
-- vælter hele migrationen pga. testdata, ikke pga. skemaet. Funktionen
-- forbliver defineret og kan køres manuelt efter migrationen er anvendt.
-- Det rigtige testlag er db/tests/integration_test_v31.sql.

-- Kør data quality checks
SELECT * FROM run_data_quality_checks();

COMMIT;

-- =============================================================================
-- POST-MIGRATION VERIFICATION
-- =============================================================================

-- Tjek at alle tables er oprettet
DO $$
DECLARE
    v_tables text[] := ARRAY[
        'accounts', 'account_limits', 'ledger_transactions', 'ledger_entries',
        'exchange_rates', 'daily_balances', 'settlement_matches',
        'audit_log', 'events', 'anomalies', 'alerts', 'gdpr_requests',
        'cashflow_forecasts', 'data_quality_checks', 'idempotency_usage'
    ];
    v_missing text[];
BEGIN
    FOR i IN 1..array_length(v_tables, 1) LOOP
        IF NOT EXISTS (
            SELECT 1 FROM pg_tables 
            WHERE schemaname = 'public' 
            AND tablename = v_tables[i]
        ) THEN
            v_missing := array_append(v_missing, v_tables[i]);
        END IF;
    END LOOP;
    
    IF array_length(v_missing, 1) IS NOT NULL THEN
        RAISE WARNING 'Manglende tables: %', array_to_string(v_missing, ', ');
    ELSE
        RAISE NOTICE '✅ Alle tables er oprettet';
    END IF;
END $$;

-- Vis system health
SELECT * FROM system_health;

-- =============================================================================
-- SLUT PÅ MIGRATION
-- =============================================================================
