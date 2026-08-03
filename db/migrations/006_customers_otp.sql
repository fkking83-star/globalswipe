-- =============================================================================
-- GLOBALSWIPE – CUSTOMERS + OTP LOGIN
-- =============================================================================
-- Version: 3.1.2
-- Forudsætning: 002 (eller 001), 003, 004, 005 er kørt
--
-- Formål: giver telefon+OTP-login en rigtig kunde-identitet at udstede JWT for.
-- Ingen FK fra transfer_orders.customer_id til customers.id tilføjes her –
-- det ville kræve backfill af eksisterende testdata og er ikke nødvendigt for
-- at lukke auth-hullet i API'et.
-- =============================================================================

BEGIN;

CREATE TABLE IF NOT EXISTS customers (
    id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    phone      TEXT UNIQUE NOT NULL,
    created_at TIMESTAMPTZ NOT NULL DEFAULT NOW(),
    updated_at TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE TABLE IF NOT EXISTS otp_codes (
    id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
    phone       TEXT NOT NULL,
    code_hash   TEXT NOT NULL,
    expires_at  TIMESTAMPTZ NOT NULL,
    consumed_at TIMESTAMPTZ,
    attempts    INT NOT NULL DEFAULT 0,
    created_at  TIMESTAMPTZ NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS otp_codes_phone_active
    ON otp_codes (phone)
    WHERE consumed_at IS NULL;

COMMIT;

\echo ''
\echo '========================================'
\echo '✅ MIGRATION 006 COMPLETE'
\echo '========================================'
\echo 'Created: customers, otp_codes'
