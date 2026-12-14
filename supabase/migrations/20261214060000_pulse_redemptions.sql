-- Wallet redemptions to Cosmo Points partners (TECH-10886).
-- Only the cosmo Edge Function reads and writes this table, with the service role.
-- The pages never touch it directly: RLS is on with no policies, and anon/authenticated get no grants.

create table if not exists public.pulse_redemptions (
  id                   bigint generated always as identity primary key,
  reference_number     text not null unique,
  customer_ref         text not null check (customer_ref ~ '^WALLET-[A-F0-9]{16}$'),
  idempotency_key      text check (length(idempotency_key) <= 64),
  bank_name            text not null default 'Nova Bank',
  supplier             text not null default 'cosmo',
  partner_key          text not null,
  cosmo_program_id     text not null,
  member_id            text not null check (length(member_id) between 1 and 64),
  destination_points   integer not null check (destination_points between 1 and 100000),
  debit_points         integer not null check (debit_points > 0),
  debit_value_subunits integer not null check (debit_value_subunits > 0),
  currency_code        text not null default 'AED',
  status               text not null default 'pending'
                       check (status in ('pending', 'submitting', 'completed', 'failed', 'unknown')),
  attempts             integer not null default 0,
  cosmo_transaction_id text,
  cosmo_total_points   integer,
  error_code           text,
  error_message        text,
  submitted_at         timestamptz,
  finished_at          timestamptz,
  created_at           timestamptz not null default now(),
  updated_at           timestamptz not null default now()
);

create index if not exists pulse_redemptions_customer_created on public.pulse_redemptions (customer_ref, created_at);
create unique index if not exists pulse_redemptions_customer_idem
  on public.pulse_redemptions (customer_ref, idempotency_key) where idempotency_key is not null;

alter table public.pulse_redemptions enable row level security;
revoke all on public.pulse_redemptions from anon, authenticated;
grant select, insert, update on public.pulse_redemptions to service_role;

-- Creates an order against the customer's demo balance, or returns the earlier order for the same idempotency key.
-- One customer at a time (advisory lock), so two quick taps cannot spend the same points twice.
create or replace function public.pulse_redemption_create(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  start_points constant integer := 48350;
  hourly_cap   constant integer := 200;
  ref     text := p->>'customer_ref';
  idem    text := nullif(p->>'idempotency_key', '');
  debit   integer := (p->>'debit_points')::integer;
  dest    integer := (p->>'destination_points')::integer;
  earlier public.pulse_redemptions;
  created public.pulse_redemptions;
  held    integer;
begin
  perform pg_advisory_xact_lock(hashtext('pulse_redemptions:' || ref));

  if idem is not null then
    select * into earlier from public.pulse_redemptions where customer_ref = ref and idempotency_key = idem;
    if found then
      if earlier.partner_key <> p->>'partner_key' or earlier.member_id <> p->>'member_id'
         or earlier.debit_points <> debit or earlier.destination_points <> dest then
        raise exception 'idempotency_key was already used for a different redemption';
      end if;
      return jsonb_build_object('order', to_jsonb(earlier), 'replayed', true);
    end if;
  end if;

  if (select count(*) from public.pulse_redemptions where created_at > now() - interval '1 hour') >= hourly_cap then
    raise exception 'The demo has reached its limit of % transfers an hour, try again later', hourly_cap;
  end if;

  select coalesce(sum(debit_points), 0) into held from public.pulse_redemptions
   where customer_ref = ref and status <> 'failed';
  if debit > start_points - held then
    raise exception 'Not enough points: % available, % needed', start_points - held, debit;
  end if;

  insert into public.pulse_redemptions
    (reference_number, customer_ref, idempotency_key, partner_key, cosmo_program_id, member_id,
     destination_points, debit_points, debit_value_subunits)
  values
    ('LUNE-DEMO-' || gen_random_uuid(), ref, idem, p->>'partner_key', p->>'cosmo_program_id', p->>'member_id',
     dest, debit, debit)
  returning * into created;

  return jsonb_build_object('order', to_jsonb(created), 'replayed', false);
end;
$$;

revoke all on function public.pulse_redemption_create(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_redemption_create(jsonb) to service_role;
