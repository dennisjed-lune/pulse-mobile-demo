-- Purchases earn the offer's cashback, converted to points with the bank's programme (15 Dec 2026).
-- Cashback (AED) = spend x the offer's cashback %, within the cap per transaction and the cap per customer.
-- Points = cashback x the points per AED of the bank's live points programme (100 points = AED 1 when none).
-- Applied by hand in the SQL editor as pulse-store sql/019 (part 1).

-- Part 1 ---------------------------------------------------------------------------------

alter table public.pulse_earnings add column if not exists cashback_aed numeric;

create or replace function public.pulse_points_per_aed(p_bank text) returns numeric
language sql stable security definer set search_path = public as $$
  select coalesce((
    select case when pts > 0 and aed > 0 then pts / aed end
    from (
      select nullif(replace(substring(e from '([0-9][0-9.,]*)\s*points'), ',', ''), '')::numeric as pts,
             coalesce(nullif(replace(substring(e from 'AED\s*([0-9][0-9.,]*)'), ',', ''), '')::numeric, 1) as aed
      from (
        select p.data->'pts'->>'earn' as e
        from public.pulse_programmes p
        where p.bank = p_bank and p.data->>'cur' = 'points' and coalesce(p.data->>'st', '') = 'Live'
        order by p.sort, p.id
        limit 1
      ) x
    ) y
  ), 100);
$$;

create or replace function public.pulse_cashback_aed(o public.pulse_offers, p_ref text, p_spend numeric) returns numeric
language plpgsql stable security definer set search_path = public as $$
declare cb numeric; cap_tx numeric; got numeric;
begin
  cb := round(p_spend * coalesce(o.reward_pct, 0) / 100, 2);
  cap_tx := nullif(o.meta->>'capTx', '')::numeric;
  if cap_tx > 0 then cb := least(cb, cap_tx); end if;
  if o.kind = 'clo' and coalesce(o.cap, 0) > 0 then
    select coalesce(sum(cashback_aed), 0) into got from public.pulse_earnings
     where customer_ref = p_ref and offer_id = o.id and status = 'settled';
    cb := least(cb, greatest(o.cap - got, 0));
  end if;
  return greatest(cb, 0);
end $$;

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
  cb      numeric;
  pts     integer;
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
    select * into o from public.pulse_offers where id = open.offer_id;
    cb := case when o.id is null then 0 else public.pulse_cashback_aed(o, ref, spend) end;
    pts := round(cb * public.pulse_points_per_aed(open.bank_name));
    update public.pulse_earnings
       set spend_aed = spend, cashback_aed = cb, points = pts, status = 'settled', settled_at = now()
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

  cb := public.pulse_cashback_aed(o, ref, spend);
  pts := round(cb * public.pulse_points_per_aed(bank));

  insert into public.pulse_earnings
    (reference, customer_ref, bank_name, offer_id, offer_kind, offer_title, brand_name, partner_name,
     spend_aed, reward_pct, cashback_aed, points, status, source, settled_at)
  values
    ('LUNE-EARN-' || gen_random_uuid(), ref, bank, o.id, o.kind, o.title, coalesce(b.name, o.brand_id), pname,
     spend, coalesce(o.reward_pct, 0), cb, pts, 'settled', 'bank_upload', now())
  returning * into created;

  return jsonb_build_object('earning', to_jsonb(created), 'clicked', false);
end;
$$;

revoke all on function public.pulse_earning_settle(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_earning_settle(jsonb) to service_role;
revoke all on function public.pulse_points_per_aed(text) from public, anon, authenticated;
revoke all on function public.pulse_cashback_aed(public.pulse_offers, text, numeric) from public, anon, authenticated;
