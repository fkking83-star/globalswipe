-- GlobalSwipe — ledger, fase 1
-- Kræver Postgres 11+ (EXECUTE FUNCTION i trigger-syntaks).
--
-- Designprincipper:
--   1. Beløb i minor units som bigint. Debet = positiv, kredit = negativ.
--   2. Balance håndhæves PER VALUTA per transaktion, ikke på tværs.
--   3. Append-only. UPDATE/DELETE rejser exception.
--   4. Idempotency key med unique constraint på transaktionen.
--
-- Pass-through model: ingen kundesaldi i fase 1. customer_payable er
-- en husstandskonto, der repræsenterer den samlede uafsluttede forpligtelse.
--
-- Denne fil er en initial migration. Den kører én gang mod en tom database.
-- Kører den mod en database med data, SKAL den fejle. Tilføj ikke ON CONFLICT
-- til seed'en for at "gøre den idempotent" — det skjuler en sync-fejl.

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TYPE account_type AS ENUM (
    'asset', 'liability', 'revenue', 'expense', 'equity'
);


-- ---------------------------------------------------------------------------
-- Kontoplan
-- ---------------------------------------------------------------------------

CREATE TABLE accounts (
    id          uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    code        text         NOT NULL,
    currency    char(3)      NOT NULL,
    type        account_type NOT NULL,
    owner_id    uuid,                       -- NULL = husstandskonto
    created_at  timestamptz  NOT NULL DEFAULT now(),

    -- Bærende: muliggør composite FK fra ledger_entries, så en postering
    -- aldrig kan få en anden valuta end den konto, den peger på.
    -- Fjern den ikke. ledger_entries hænger på den.
    CONSTRAINT accounts_id_currency UNIQUE (id, currency),

    CONSTRAINT accounts_currency_format CHECK (currency ~ '^[A-Z]{3}$')
);

-- Unikhed via to partial indexes i stedet for UNIQUE NULLS NOT DISTINCT,
-- så skemaet ikke kræver Postgres 15.
CREATE UNIQUE INDEX accounts_unique_house
    ON accounts (code, currency) WHERE owner_id IS NULL;

CREATE UNIQUE INDEX accounts_unique_owned
    ON accounts (code, currency, owner_id) WHERE owner_id IS NOT NULL;

-- VIGTIGT for app-koden: med partial indexes kan Postgres ikke udlede
-- conflict target fra en almindelig kolonneliste. Prædikatet skal med.
--
--   Virker IKKE:
--     ON CONFLICT (code, currency, owner_id) DO NOTHING
--     ON CONFLICT ON CONSTRAINT accounts_unique_code DO NOTHING
--
--   Virker:
--     ON CONFLICT (code, currency) WHERE owner_id IS NULL DO NOTHING
--     ON CONFLICT (code, currency, owner_id) WHERE owner_id IS NOT NULL DO NOTHING


-- ---------------------------------------------------------------------------
-- Journalhoved
-- ---------------------------------------------------------------------------

CREATE TABLE ledger_transactions (
    id              uuid PRIMARY KEY DEFAULT gen_random_uuid(),
    transfer_id     uuid,                   -- FK til transfers tilføjes senere
    kind            text        NOT NULL,
    idempotency_key text        NOT NULL,
    reverses_id     uuid        REFERENCES ledger_transactions(id),
    occurred_at     timestamptz NOT NULL DEFAULT now(),
    created_at      timestamptz NOT NULL DEFAULT now(),

    CONSTRAINT ledger_transactions_idem UNIQUE (idempotency_key),

    CONSTRAINT ledger_transactions_kind CHECK (
        kind IN ('funding', 'fee', 'fx', 'payout', 'reversal', 'adjustment')
    ),

    -- En modpostering skal vide, hvad den modposterer. En adjustment MÅ
    -- pege på det, den korrigerer, men behøver ikke. Alt andet må ikke.
    CONSTRAINT ledger_transactions_reversal_shape CHECK (
        (kind = 'reversal' AND reverses_id IS NOT NULL)
        OR (kind = 'adjustment')
        OR (kind NOT IN ('reversal', 'adjustment') AND reverses_id IS NULL)
    )
);

-- En transaktion må kun modposteres én gang.
CREATE UNIQUE INDEX ledger_transactions_one_reversal
    ON ledger_transactions (reverses_id)
    WHERE reverses_id IS NOT NULL AND kind = 'reversal';

CREATE INDEX ledger_transactions_transfer
    ON ledger_transactions (transfer_id);


-- ---------------------------------------------------------------------------
-- Posteringer
-- ---------------------------------------------------------------------------

CREATE TABLE ledger_entries (
    id              bigint GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    transaction_id  uuid    NOT NULL REFERENCES ledger_transactions(id),
    account_id      uuid    NOT NULL,
    currency        char(3) NOT NULL,
    amount          bigint  NOT NULL,       -- minor units; debet +, kredit -

    CONSTRAINT ledger_entries_account_fk
        FOREIGN KEY (account_id, currency) REFERENCES accounts(id, currency),

    CONSTRAINT ledger_entries_nonzero CHECK (amount <> 0)
);

CREATE INDEX ledger_entries_account ON ledger_entries (account_id, currency);
CREATE INDEX ledger_entries_transaction ON ledger_entries (transaction_id);


-- ---------------------------------------------------------------------------
-- Balance-constraint: sum = 0 per valuta, tjekket ved COMMIT
-- ---------------------------------------------------------------------------

CREATE FUNCTION assert_balanced() RETURNS trigger
LANGUAGE plpgsql AS $$
DECLARE
    bad record;
    n   int;
BEGIN
    SELECT count(*) INTO n
      FROM ledger_entries
     WHERE transaction_id = NEW.transaction_id;

    IF n < 2 THEN
        RAISE EXCEPTION 'Transaktion % har kun % postering(er)',
            NEW.transaction_id, n;
    END IF;

    SELECT currency, sum(amount) AS total INTO bad
      FROM ledger_entries
     WHERE transaction_id = NEW.transaction_id
     GROUP BY currency
    HAVING sum(amount) <> 0
     LIMIT 1;

    IF FOUND THEN
        RAISE EXCEPTION 'Ubalanceret transaktion % i %: sum = %',
            NEW.transaction_id, bad.currency, bad.total;
    END IF;

    RETURN NULL;
END;
$$;

CREATE CONSTRAINT TRIGGER trg_entries_balanced
    AFTER INSERT ON ledger_entries
    DEFERRABLE INITIALLY DEFERRED
    FOR EACH ROW EXECUTE FUNCTION assert_balanced();


-- ---------------------------------------------------------------------------
-- Append-only
-- ---------------------------------------------------------------------------

CREATE FUNCTION forbid_mutation() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION
        'Ledger er append-only: % er ikke tilladt på %. Brug en modpostering.',
        TG_OP, TG_TABLE_NAME;
END;
$$;

CREATE TRIGGER trg_entries_immutable
    BEFORE UPDATE OR DELETE ON ledger_entries
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();

CREATE TRIGGER trg_transactions_immutable
    BEFORE UPDATE OR DELETE ON ledger_transactions
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();


-- ---------------------------------------------------------------------------
-- Kontoens identitet er uforanderlig
--
-- Uden dette kan code/currency/type ændres under fødderne på historikken.
-- Posteringerne siger stadig det samme, men de BETYDER noget andet, og
-- afstemning bagud bliver umulig. Andre kolonner (f.eks. et senere
-- is_active-flag) må gerne opdateres.
-- ---------------------------------------------------------------------------

CREATE FUNCTION accounts_freeze() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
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

CREATE TRIGGER trg_accounts_freeze
    BEFORE UPDATE ON accounts
    FOR EACH ROW EXECUTE FUNCTION accounts_freeze();

CREATE TRIGGER trg_accounts_no_delete
    BEFORE DELETE ON accounts
    FOR EACH ROW EXECUTE FUNCTION forbid_mutation();


-- ---------------------------------------------------------------------------
-- Saldi
--
-- View er fint indtil ~10M posteringer. Undtagelsen er partner_prefund:
-- den skal læses før hver udbetaling og få materialiseret saldo med
-- rækkelås. Optimér ikke resten før profileren siger til.
-- ---------------------------------------------------------------------------

CREATE VIEW account_balances AS
SELECT a.id AS account_id,
       a.code,
       a.currency,
       a.owner_id,
       a.type,
       coalesce(sum(e.amount), 0) AS balance
  FROM accounts a
  LEFT JOIN ledger_entries e ON e.account_id = a.id
 GROUP BY a.id, a.code, a.currency, a.owner_id, a.type;


-- ---------------------------------------------------------------------------
-- Kontoplan, fase 1: DKK ind via PSP, USD ud via EVC Plus
--
-- fee_revenue ER i DKK. Kunden betaler i DKK, gebyret opkræves på DKK-benet
-- før FX. En USD-konto her ville få composite FK'en til at afvise gebyr-
-- posteringen ved første overførsel.
--
-- fee_revenue og fx_pnl holdes adskilt med vilje: det er den opdeling,
-- Sharia-modellen står og falder med. Slå dem aldrig sammen.
--
-- Åbent punkt: fx_suspense er en clearing-konto, hvis fortegn skifter med
-- retningen. liability/asset er teknisk brugbart, men overvej en egen
-- 'clearing'-værdi i account_type, før en revisor ser den.
-- ---------------------------------------------------------------------------

INSERT INTO accounts (code, currency, type) VALUES
    ('psp_clearing',      'DKK', 'asset'),      -- hos PSP, ikke afregnet
    ('safeguarding_bank', 'DKK', 'asset'),      -- segregeret konto
    ('partner_prefund',   'USD', 'asset'),      -- float hos Hormuud
    ('customer_payable',  'DKK', 'liability'),  -- forpligtelse før FX
    ('customer_payable',  'USD', 'liability'),  -- forpligtelse efter FX
    ('fx_suspense',       'DKK', 'liability'),  -- solgt DKK, ikke afregnet
    ('fx_suspense',       'USD', 'asset'),      -- købt USD, ikke afregnet
    ('fee_revenue',       'DKK', 'revenue'),    -- ujrah — holdes adskilt
    ('fx_pnl',            'DKK', 'revenue');    -- FX-resultat — holdes adskilt

COMMIT;
