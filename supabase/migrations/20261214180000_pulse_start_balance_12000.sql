-- Every wallet customer starts with 12,000 points instead of 48,350 (demo review, 14 Dec 2026).
-- With the tier on the points balance, a new customer is Silver, 3,000 points from Gold.

CREATE OR REPLACE FUNCTION public.pulse_redemption_create(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  start_points constant integer := 12000;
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
  select coalesce(sum(points), 0) + public.pulse_bonus_points(ref) into earned from public.pulse_earnings where customer_ref = ref;   -- earned includes mission, streak and badge rewards
  if debit > start_points + earned - held then
    raise exception 'Not enough points: % available, % needed', start_points + earned - held, debit;
  end if;

  insert into public.pulse_redemptions
    (reference_number, customer_ref, idempotency_key, bank_name, partner_key, cosmo_program_id, member_id, member_email,
     destination_points, debit_points, debit_value_subunits)
  values
    ('LUNE-DEMO-' || gen_random_uuid(), ref, idem, coalesce(nullif(p->>'bank_name', ''), 'Nova Bank'), p->>'partner_key', p->>'cosmo_program_id', p->>'member_id', nullif(lower(trim(coalesce(p->>'member_email', ''))), ''),
     dest, debit, debit)
  returning * into created;

  return jsonb_build_object('order', to_jsonb(created), 'replayed', false);
end;
$function$;

CREATE OR REPLACE FUNCTION public.pulse_giftcard_order(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  start_points constant integer := 12000;   -- same start as the cosmo function
  hourly_cap   constant integer := 200;
  ref   text := p->>'customer_ref';
  idem  text := nullif(p->>'idempotency_key', '');
  oid   text := p->>'offer_id';
  val   integer := nullif(p->>'value_aed', '')::integer;
  bank  text := coalesce(nullif(p->>'bank_name', ''), 'Nova Bank');
  mail  text := nullif(lower(trim(coalesce(p->>'email', ''))), '');   -- where the customer wants the card sent
  debit integer;
  bname text;
  bal   integer;
  r     pulse_redemptions;
  g     pulse_giftcards;
  replayed boolean := false;
begin
  if mail is not null and (length(mail) > 254 or mail !~ '^[^@\s]+@[^@\s]+\.[^@\s]+$') then raise exception 'Enter a valid email address'; end if;
  if ref is null or ref !~ '^WALLET-[A-F0-9]{16}$' then
    raise exception 'customer_ref must be a wallet id, WALLET- followed by 16 hex characters';
  end if;
  select b.name into bname from pulse_offers o join pulse_brands b on b.id = o.brand_id
   where o.id = oid and o.kind = 'redemption' and o.partner_id = 'ygg';
  if bname is null then raise exception 'Gift card % is not in the catalogue', oid; end if;
  if val is null or val < 10 or val > 2000 then raise exception 'Card value must be AED 10 to AED 2,000'; end if;
  debit := val * 100;   -- 100 points = AED 1

  perform pg_advisory_xact_lock(hashtext('pulse_redemptions:' || ref));   -- same lock as Cosmo orders

  if idem is not null then
    select * into r from pulse_redemptions where customer_ref = ref and idempotency_key = idem;
    if found then replayed := true; end if;
  end if;

  if not replayed then
    if (select count(*) from pulse_redemptions where created_at > now() - interval '1 hour') >= hourly_cap then
      raise exception 'The demo has reached its limit of % orders an hour, try again later', hourly_cap;
    end if;
    select start_points
         + coalesce((select sum(points) from pulse_earnings where customer_ref = ref), 0) + pulse_bonus_points(ref)
         - coalesce((select sum(debit_points) from pulse_redemptions where customer_ref = ref and status <> 'failed'), 0)
      into bal;
    if debit > bal then raise exception 'Not enough points: % available, % needed', bal, debit; end if;

    insert into pulse_redemptions
      (reference_number, customer_ref, idempotency_key, bank_name, supplier, partner_key, cosmo_program_id, member_id,
       destination_points, debit_points, debit_value_subunits, status, attempts, submitted_at, finished_at)
    values
      ('LUNE-DEMO-' || gen_random_uuid(), ref, idem, bank, 'yougotagift', oid, oid, ref,
       val, debit, debit, 'completed', 1, now(), now())
    returning * into r;
    update pulse_redemptions set cosmo_transaction_id = 'YG-' || (70000 + r.id) where id = r.id returning * into r;

    insert into pulse_giftcards (reference_number, customer_ref, offer_id, brand, value_aed, code, order_no, created_at, email)
    values (r.reference_number, ref, oid, bname, val,
            upper(substr(md5(gen_random_uuid()::text), 1, 4) || '-' || substr(md5(gen_random_uuid()::text), 1, 4) || '-' ||
                  substr(md5(gen_random_uuid()::text), 1, 4)),
            r.cosmo_transaction_id, r.created_at, mail);
  end if;

  select * into g from pulse_giftcards where reference_number = r.reference_number;
  select start_points
       + coalesce((select sum(points) from pulse_earnings where customer_ref = ref), 0) + pulse_bonus_points(ref)
       - coalesce((select sum(debit_points) from pulse_redemptions where customer_ref = ref and status <> 'failed'), 0)
    into bal;
  return jsonb_build_object(
    'order', jsonb_build_object('id', r.id, 'reference_number', r.reference_number, 'supplier', r.supplier,
      'offer_id', g.offer_id, 'brand', g.brand, 'value_aed', g.value_aed, 'debit_points', r.debit_points,
      'code', g.code, 'order_no', g.order_no, 'status', r.status, 'created_at', r.created_at),
    'balance_points', bal, 'replayed', replayed);
end;
$function$;
