-- Demo purchases earn 1 point per AED spent, whatever the offer's rate (TECH-10898).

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
  pts := spend;   -- 1 point per AED spent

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

-- Purchases already made follow the same rule.
update public.pulse_earnings set points = spend_aed where points <> spend_aed;
