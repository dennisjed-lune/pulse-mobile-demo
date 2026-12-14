-- LuneHub's Transaction Simulation lists wallet customers who only have activations (a new customer from ?new has the 2 card
-- offers the wallet switches on for them). The cosmo function reads pulse_activations for that, read-only (TECH-10911).
grant select on public.pulse_activations to service_role;
