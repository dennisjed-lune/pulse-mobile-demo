# cosmo Edge Function

Cosmo Points sandbox redemption for the demo pages (TECH-10886). Cosmo does not allow browser calls from
github.io, so the wallet, Pulse Admin and LuneHub call this function, and it calls Cosmo.

* Project: `ycdtuebjuczbgizlergv` (Dennis's Supabase).
* Secrets: `COSMO_CLIENT_ID`, `COSMO_CLIENT_SECRET` (Cosmo sandbox). Set with `supabase secrets set`.
* Orders: `public.pulse_redemptions`, reachable only by the service role. Created by `migrations/20261214060000_pulse_redemptions.sql`.
* Every wallet customer starts with 48,350 demo points. Earning is not simulated.

Deploy:

```sh
for f in supabase/migrations/*.sql; do supabase db query --remote=ycdtuebjuczbgizlergv -f "$f"; done   # once per new file, in order
supabase functions deploy cosmo --project-ref ycdtuebjuczbgizlergv --no-verify-jwt
```
