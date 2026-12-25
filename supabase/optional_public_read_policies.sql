-- OPTIONAL. Most deployments should NOT run this: the Predict.live server is the only client and the schema file already locks
-- every table to it. Run this only if you later let a browser read market data straight from Supabase (supabase-js with the
-- anon key). It opens read-only access to rows that are already public: prices, rounds, and the USDC predictions that are
-- public onchain anyway. It never opens users, sessions, nonces, settings, the ledger, feed status or the chain cursor.
--
-- Writes stay closed: no insert, update or delete policy exists for anon or authenticated.

do $$
declare
  t text;
begin
  foreach t in array array['predict_ticks', 'predict_rounds', 'predict_usdc_rounds', 'predict_usdc_predictions']
  loop
    execute format('grant select on table public.%I to anon, authenticated', t);
    execute format('drop policy if exists "public read %1$s" on public.%1$I', t);
    execute format('create policy "public read %1$s" on public.%1$I for select to anon, authenticated using (true)', t);
  end loop;
end $$;

-- If you also want a signed-in wallet to read ONLY its own off-chain rows (needs Supabase "Sign in with Ethereum", which puts the
-- wallet address in the JWT as user_metadata.wallet_address; this app does not use Supabase Auth, so this is a template):
--
-- grant select on table public.predict_predictions to authenticated;
-- create policy "own predictions" on public.predict_predictions for select to authenticated
--   using (address = lower(auth.jwt() -> 'user_metadata' ->> 'wallet_address'));
