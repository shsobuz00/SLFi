-- Predict.live schema for Supabase (PostgreSQL 15+).
--
-- What this is: the tables, indexes and Row Level Security the Predict.live server uses. It is a superset of what
-- server/predict/db.ts creates on start (same table and column names, a few extra integrity checks and helper indexes), so
-- you can run it once on a fresh Supabase project BEFORE the server's first start; the server's own
-- `create table if not exists` statements then find everything in place and change nothing.
--
-- How the app talks to this database: only the Predict.live Bun server connects, with the `postgres` role from your project's
-- connection string (DATABASE_URL). The browser never calls Supabase's API. So every table below gets RLS switched on with NO
-- policies: Supabase's public API roles (anon, authenticated) can read and write nothing, while the server's `postgres` role,
-- which owns the tables, is unaffected. Do not use `force row level security` here: it would lock the server out too.
--
-- Apply with the SQL editor, or `supabase db push`. It is safe to run twice.

-- ============================================================================================================================
-- Virtual points mode (kept for history; the USDC flow does not write to these, but the server still creates rounds in them)
-- ============================================================================================================================

create table if not exists public.predict_users (
  address        text        primary key,
  balance        bigint      not null check (balance >= 0),
  created_at     timestamptz not null default now(),
  last_refill_at timestamptz
);

create table if not exists public.predict_nonces (
  nonce      text        primary key,
  address    text        not null,
  expires_at timestamptz not null,
  used       boolean     not null default false
);
create index if not exists predict_nonces_expires_at on public.predict_nonces (expires_at);

create table if not exists public.predict_sessions (
  token_hash text        primary key,           -- sha256 of the bearer token; the token itself is never stored
  address    text        not null,
  created_at timestamptz not null default now(),
  expires_at timestamptz not null
);
create index if not exists predict_sessions_expires_at on public.predict_sessions (expires_at);
create index if not exists predict_sessions_address    on public.predict_sessions (address);

-- Price ticks recorded by the server once a second per asset. Used for round entry/exit prices and the chart history.
create table if not exists public.predict_ticks (
  id     bigserial     primary key,
  asset  text          not null check (asset in ('BTC', 'ETH')),
  ts     timestamptz   not null,
  price  numeric(20,8) not null check (price > 0),
  source text          not null,
  ok     boolean       not null                 -- false when the two exchanges disagreed or the price was stale
);
create index if not exists predict_ticks_asset_ts on public.predict_ticks (asset, ts desc);
create index if not exists predict_ticks_ts       on public.predict_ticks (ts);     -- pruning old ticks

create table if not exists public.predict_feed_status (
  source        text        primary key,
  ok            boolean     not null,
  last_ok_at    timestamptz,
  last_error    text,
  last_error_at timestamptz,
  updated_at    timestamptz not null default now()
);

create table if not exists public.predict_settings (
  key        text        primary key,           -- for example 'round_creation_paused'
  value      text        not null,
  updated_at timestamptz not null default now()
);

create table if not exists public.predict_rounds (
  id          bigserial     primary key,
  asset       text          not null check (asset in ('BTC', 'ETH')),
  duration_s  int           not null check (duration_s in (300, 600, 900)),
  idx         bigint        not null,           -- floor(unix seconds / duration_s): the round's epoch
  opens_at    timestamptz   not null,
  locks_at    timestamptz   not null,
  ends_at     timestamptz   not null,
  created_at  timestamptz   not null default now(),
  status      text          not null check (status in ('open', 'locked', 'settled', 'void')),
  entry_price numeric(20,8),
  entry_ts    timestamptz,
  exit_price  numeric(20,8),
  exit_ts     timestamptz,
  outcome     text          check (outcome in ('UP', 'DOWN', 'TIE')),
  pool_up     bigint        not null default 0 check (pool_up >= 0),
  pool_down   bigint        not null default 0 check (pool_down >= 0),
  bets_up     int           not null default 0,
  bets_down   int           not null default 0,
  fee_taken   bigint        not null default 0,
  void_reason text,
  locked_at   timestamptz,
  settled_at  timestamptz,
  unique (asset, duration_s, idx)
);
create index if not exists predict_rounds_status on public.predict_rounds (status, locks_at);

create table if not exists public.predict_predictions (
  id         bigserial   primary key,
  round_id   bigint      not null references public.predict_rounds (id),
  address    text        not null,
  side       text        not null check (side in ('UP', 'DOWN')),
  stake      bigint      not null check (stake > 0),
  status     text        not null default 'pending' check (status in ('pending', 'won', 'lost', 'refunded')),
  payout     bigint      not null default 0 check (payout >= 0),
  request_id uuid        not null,              -- client-generated; makes a double click idempotent
  created_at timestamptz not null default now(),
  settled_at timestamptz,
  unique (round_id, address),                   -- one prediction per wallet per round
  unique (address, request_id)
);
create index if not exists predict_predictions_address on public.predict_predictions (address, created_at desc);

-- Append-only record of every points movement. The unique key makes each credit or debit idempotent.
create table if not exists public.predict_ledger (
  id            bigserial   primary key,
  address       text        not null,
  delta         bigint      not null,
  balance_after bigint      not null check (balance_after >= 0),
  reason        text        not null,
  ref_type      text        not null,
  ref_id        bigint      not null,
  created_at    timestamptz not null default now(),
  unique (address, reason, ref_type, ref_id)
);
create index if not exists predict_ledger_address on public.predict_ledger (address, created_at desc);

-- ============================================================================================================================
-- Arc Testnet USDC mode: a mirror of the PredictEscrow contract, filled by the server's event indexer and settler.
-- The chain is the source of truth; these rows can be rebuilt from PREDICT_ESCROW_DEPLOY_BLOCK at any time.
-- Money columns hold raw token units (USDC has 6 decimals) as numeric(40,0), which fits a uint256.
-- ============================================================================================================================

create table if not exists public.predict_usdc_rounds (
  lane            smallint      not null check (lane between 0 and 5),   -- asset = lane / 3 (0 BTC, 1 ETH); duration = [300,600,900][lane % 3]
  idx             bigint        not null,
  asset           text          not null check (asset in ('BTC', 'ETH')),
  duration_s      int           not null check (duration_s in (300, 600, 900)),
  status          text          not null default 'open' check (status in ('open', 'locked', 'settled', 'refunded')),
  outcome         text          check (outcome in ('UP', 'DOWN')),
  refund_reason   text,                                                   -- none | no_opposition | tie | stale
  pool_up         numeric(40,0) not null default 0 check (pool_up >= 0),
  pool_down       numeric(40,0) not null default 0 check (pool_down >= 0),
  entry_price_e8  numeric(40,0),                                          -- price x 1e8, posted on chain by the operator
  exit_price_e8   numeric(40,0),
  fee_raw         numeric(40,0),
  payout_pool_raw numeric(40,0),
  lock_tx         text,
  settle_tx       text,
  attempts        int           not null default 0,                       -- operator retries
  last_error      text,
  last_error_at   timestamptz,
  created_at      timestamptz   not null default now(),
  updated_at      timestamptz   not null default now(),
  primary key (lane, idx)
);
create index if not exists predict_usdc_rounds_status on public.predict_usdc_rounds (status, idx);
create index if not exists predict_usdc_rounds_idx    on public.predict_usdc_rounds (idx);   -- "recent rounds" lookup

create table if not exists public.predict_usdc_predictions (
  id               bigserial     primary key,
  lane             smallint      not null check (lane between 0 and 5),
  idx              bigint        not null,
  address          text          not null,
  side             text          not null check (side in ('UP', 'DOWN')),
  amount_raw       numeric(40,0) not null check (amount_raw > 0),
  tx_hash          text          not null,
  log_index        int           not null,
  block_number     bigint        not null,
  block_time       timestamptz   not null,
  claimed          boolean       not null default false,
  claim_tx         text,
  claim_amount_raw numeric(40,0),
  created_at       timestamptz   not null default now(),
  unique (tx_hash, log_index),                  -- the same chain event is never indexed twice
  unique (lane, idx, address)                   -- the contract allows one prediction per wallet per round
);
create index if not exists predict_usdc_predictions_address on public.predict_usdc_predictions (address, block_time desc);
create index if not exists predict_usdc_predictions_round   on public.predict_usdc_predictions (lane, idx);

-- Where the indexer stopped reading the chain.
create table if not exists public.predict_chain_cursor (
  name       text        primary key,
  block      bigint      not null,
  updated_at timestamptz not null default now()
);

-- ============================================================================================================================
-- Row Level Security: on for every table, no policies, no API-role privileges.
-- Result: Supabase's anon and authenticated roles cannot see or change anything here. The server connects as `postgres`
-- (the table owner), which bypasses RLS, so nothing the app does is affected.
-- ============================================================================================================================

do $$
declare
  t text;
begin
  foreach t in array array[
    'predict_users', 'predict_nonces', 'predict_sessions', 'predict_ticks', 'predict_feed_status', 'predict_settings',
    'predict_rounds', 'predict_predictions', 'predict_ledger',
    'predict_usdc_rounds', 'predict_usdc_predictions', 'predict_chain_cursor'
  ]
  loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on table public.%I from anon, authenticated', t);
  end loop;
end $$;

-- The serial id sequences are reachable through the API roles unless revoked as well.
revoke all on all sequences in schema public from anon, authenticated;

comment on table public.predict_sessions is 'Admin sign-in sessions. Holds sha256 hashes only. Never expose through the API.';
comment on table public.predict_users     is 'Virtual points balances (retired mode). Server-only.';
comment on table public.predict_ledger    is 'Append-only points movements (retired mode). Server-only.';
