-- Earning follows the bank (Mastercard demo meeting, 14 Dec 2026). No more random amounts:
--   1. Shop now in the wallet opens the offer's link and records an In progress purchase with no amount and no points.
--   2. The bank uploads the transaction (LuneHub, Transaction simulation page) with the amount typed in. That settles
--      the purchase: spend = the amount, 1 point per AED, and the points join the balance.
-- An upload with no click before it (a card-linked offer) makes a settled purchase straight away.
-- A customer can buy from the same offer again, so (customer, offer) is unique only while a purchase is open.

alter table public.pulse_earnings
  add column if not exists status     text not null default 'settled',
  add column if not exists source     text not null default 'click',
  add column if not exists settled_at timestamptz;

alter table public.pulse_earnings drop constraint if exists pulse_earnings_status_check;
alter table public.pulse_earnings add constraint pulse_earnings_status_check check (status in ('in_progress', 'settled'));
alter table public.pulse_earnings drop constraint if exists pulse_earnings_source_check;
alter table public.pulse_earnings add constraint pulse_earnings_source_check check (source in ('click', 'bank_upload'));

alter table public.pulse_earnings alter column spend_aed drop not null;
update public.pulse_earnings set settled_at = created_at where status = 'settled' and settled_at is null;
alter table public.pulse_earnings drop constraint if exists pulse_earnings_settled_spend_check;
alter table public.pulse_earnings add constraint pulse_earnings_settled_spend_check
  check (status <> 'settled' or (spend_aed is not null and settled_at is not null));

alter table public.pulse_earnings drop constraint if exists pulse_earnings_customer_ref_offer_id_key;
create unique index if not exists pulse_earnings_one_open_per_offer
  on public.pulse_earnings (customer_ref, offer_id) where status = 'in_progress';

grant select, insert, update on public.pulse_earnings to service_role;

-- Shop now: an In progress purchase, or the open one for this offer.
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
begin
  perform pg_advisory_xact_lock(hashtext('pulse_redemptions:' || ref));

  select * into earlier from public.pulse_earnings
   where customer_ref = ref and offer_id = p->>'offer_id' and status = 'in_progress';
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

  insert into public.pulse_earnings
    (reference, customer_ref, bank_name, offer_id, offer_kind, offer_title, brand_name, partner_name,
     spend_aed, reward_pct, points, status, source)
  values
    ('LUNE-EARN-' || gen_random_uuid(), ref, bank, o.id, o.kind, o.title, coalesce(b.name, o.brand_id), pname,
     null, coalesce(o.reward_pct, 0), 0, 'in_progress', 'click')
  returning * into created;

  return jsonb_build_object('earning', to_jsonb(created), 'replayed', false);
end;
$$;

revoke all on function public.pulse_earning_create(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_earning_create(jsonb) to service_role;

-- The bank's transaction upload: settles the customer's open purchase for the offer, or records a settled one.
create or replace function public.pulse_earning_settle(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  hourly_cap constant integer := 500;
  ref     text := p->>'customer_ref';
  spend   integer;
  bank    text;
  open    public.pulse_earnings;
  created public.pulse_earnings;
  o       public.pulse_offers;
  b       public.pulse_brands;
  pname   text;
begin
  if coalesce(p->>'spend_aed', '') !~ '^[0-9]{1,6}$' then
    raise exception 'spend_aed must be a whole number of AED';
  end if;
  spend := (p->>'spend_aed')::integer;
  if spend < 1 or spend > 100000 then
    raise exception 'spend_aed must be between 1 and 100,000';
  end if;

  perform pg_advisory_xact_lock(hashtext('pulse_redemptions:' || ref));

  select * into open from public.pulse_earnings
   where customer_ref = ref and offer_id = p->>'offer_id' and status = 'in_progress';
  if found then
    update public.pulse_earnings
       set spend_aed = spend, points = spend, status = 'settled', settled_at = now()   -- 1 point per AED spent
     where id = open.id
    returning * into created;
    return jsonb_build_object('earning', to_jsonb(created), 'clicked', true);
  end if;

  select * into o from public.pulse_offers
   where id = p->>'offer_id' and kind in ('clo', 'affiliate', 'promo') and coalesce(enabled, true);
  if not found then
    raise exception 'Offer % is not available for earning', p->>'offer_id';
  end if;

  if (select count(*) from public.pulse_earnings where created_at > now() - interval '1 hour') >= hourly_cap then
    raise exception 'The demo has reached its limit of % purchases an hour, try again later', hourly_cap;
  end if;

  -- The customer's bank, from what the wallet sent before.
  bank := coalesce(nullif(p->>'bank_name', ''),
    (select bank_name from public.pulse_earnings where customer_ref = ref order by created_at desc limit 1),
    (select bank_name from public.pulse_redemptions where customer_ref = ref order by created_at desc limit 1),
    'Nova Bank');

  select * into b from public.pulse_brands where id = o.brand_id;
  select name into pname from public.pulse_partners where id = o.partner_id;

  insert into public.pulse_earnings
    (reference, customer_ref, bank_name, offer_id, offer_kind, offer_title, brand_name, partner_name,
     spend_aed, reward_pct, points, status, source, settled_at)
  values
    ('LUNE-EARN-' || gen_random_uuid(), ref, bank, o.id, o.kind, o.title, coalesce(b.name, o.brand_id), pname,
     spend, coalesce(o.reward_pct, 0), spend, 'settled', 'bank_upload', now())
  returning * into created;

  return jsonb_build_object('earning', to_jsonb(created), 'clicked', false);
end;
$$;

revoke all on function public.pulse_earning_settle(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_earning_settle(jsonb) to service_role;
