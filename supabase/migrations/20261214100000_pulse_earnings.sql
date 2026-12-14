-- Mock point earning for the demo (TECH-10898). Activating an offer in the wallet assumes the customer then
-- bought something there: a random spend of AED 100 to 500 (or the offer's minimum spend), earning the offer's
-- rate in points (12% back = 12 points per AED, 100 points = AED 1), capped by the offer's cap. One purchase per
-- offer per customer. Only the cosmo Edge Function reaches this table, with the service role.

create table if not exists public.pulse_earnings (
  id           bigint generated always as identity primary key,
  reference    text not null unique,
  customer_ref text not null check (customer_ref ~ '^WALLET-[A-F0-9]{16}$'),
  bank_name    text not null default 'Nova Bank',
  offer_id     text not null,
  offer_kind   text not null,
  offer_title  text not null,
  brand_name   text not null,
  partner_name text,
  spend_aed    integer not null check (spend_aed > 0),
  reward_pct   numeric not null,
  points       integer not null check (points >= 0),
  created_at   timestamptz not null default now(),
  unique (customer_ref, offer_id)
);

alter table public.pulse_earnings enable row level security;
revoke all on public.pulse_earnings from anon, authenticated;
grant select on public.pulse_earnings to service_role;

create or replace function public.pulse_earning_create(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  hourly_cap constant integer := 500;
  ref     text := p->>'customer_ref';
  bank    text := coalesce(nullif(p->>'bank_name', ''), 'Nova Bank');
  earlier public.pulse_earnings;
  created public.pulse_earnings;
  o       public.pulse_offers;
  b       public.pulse_brands;
  pname   text;
  spend   integer;
  pts     integer;
begin
  perform pg_advisory_xact_lock(hashtext('pulse_redemptions:' || ref));

  select * into earlier from public.pulse_earnings where customer_ref = ref and offer_id = p->>'offer_id';
  if found then
    return jsonb_build_object('earning', to_jsonb(earlier), 'replayed', true);
  end if;

  select * into o from public.pulse_offers
   where id = p->>'offer_id' and kind in ('clo', 'affiliate', 'promo') and coalesce(enabled, true);
  if not found then
    raise exception 'Offer % is not available for earning', p->>'offer_id';
  end if;

  if (select count(*) from public.pulse_earnings where created_at > now() - interval '1 hour') >= hourly_cap then
    raise exception 'The demo has reached its limit of % purchases an hour, try again later', hourly_cap;
  end if;

  select * into b from public.pulse_brands where id = o.brand_id;
  select name into pname from public.pulse_partners where id = o.partner_id;

  spend := greatest(coalesce(o.min_spend, 0)::integer, 100 + floor(random() * 401)::integer);
  pts := round(spend * coalesce(o.reward_pct, 0))::integer;
  if coalesce(o.cap, 0) > 0 then
    pts := least(pts, (o.cap * 100)::integer);
  end if;

  insert into public.pulse_earnings
    (reference, customer_ref, bank_name, offer_id, offer_kind, offer_title, brand_name, partner_name, spend_aed, reward_pct, points)
  values
    ('LUNE-EARN-' || gen_random_uuid(), ref, bank, o.id, o.kind, o.title, coalesce(b.name, o.brand_id), pname,
     spend, coalesce(o.reward_pct, 0), pts)
  returning * into created;

  return jsonb_build_object('earning', to_jsonb(created), 'replayed', false);
end;
$$;

revoke all on function public.pulse_earning_create(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_earning_create(jsonb) to service_role;

-- Redemption spends earned points too: the balance is 48,350 + earned - points held by orders.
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
  earned  integer;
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
  select coalesce(sum(points), 0) into earned from public.pulse_earnings where customer_ref = ref;
  if debit > start_points + earned - held then
    raise exception 'Not enough points: % available, % needed', start_points + earned - held, debit;
  end if;

  insert into public.pulse_redemptions
    (reference_number, customer_ref, idempotency_key, bank_name, partner_key, cosmo_program_id, member_id,
     destination_points, debit_points, debit_value_subunits)
  values
    ('LUNE-DEMO-' || gen_random_uuid(), ref, idem, coalesce(nullif(p->>'bank_name', ''), 'Nova Bank'), p->>'partner_key', p->>'cosmo_program_id', p->>'member_id',
     dest, debit, debit)
  returning * into created;

  return jsonb_build_object('order', to_jsonb(created), 'replayed', false);
end;
$$;

revoke all on function public.pulse_redemption_create(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_redemption_create(jsonb) to service_role;
