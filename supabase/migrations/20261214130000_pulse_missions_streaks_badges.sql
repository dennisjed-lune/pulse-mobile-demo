-- Missions, streaks and badges come from Supabase (TECH-10898, 14 Dec 2026).
-- Lune creates a rule in Pulse Admin ("Offered to bank"), the bank accepts it in LuneHub ("Selected"), and the wallet
-- shows the selected rules with the customer's progress. The rules live in the programme's data as "game"; each has a
-- metric the database can count from the customer's settled purchases and activations. Completing a rule credits its
-- points once (per calendar month for a monthly mission) into pulse_rewards, and those points count in the balance.

-- 1. The Nova Rewards rules (were hard-coded in Pulse Admin and LuneHub). Only added where there is no game list yet.
update public.pulse_programmes set data = data || jsonb_build_object('game', '[
  {"id": "five-a-month", "type": "Mission", "name": "Five a month", "budget": "5,000,000", "used": 62, "trig": "Card transaction",
   "crit": "5 purchases at participating merchants in a calendar month", "reward": "500 points", "points": 500,
   "from": "01 Nov 2026", "to": "31 Jan 2027", "st": "Selected", "rows": "LAF-205", "done": 6120,
   "metric": {"kind": "purchases_month", "target": 5}},
  {"id": "weekly-regular", "type": "Streak", "name": "Weekly regular", "budget": "1,500,000", "used": 40, "trig": "Card transaction",
   "crit": "A purchase every week for 4 weeks in a row. One missed week is allowed. A second missed week resets the streak", "reward": "250 points at week 4", "points": 250,
   "from": "01 Nov 2026", "to": "28 Feb 2027", "st": "Selected", "rows": "LAF-206", "done": 2380,
   "metric": {"kind": "weekly_streak", "target": 4, "misses": 1}},
  {"id": "coffee-lover", "type": "Badge", "name": "Coffee lover", "budget": "500,000", "used": 38, "trig": "Card transaction",
   "crit": "10 purchases at coffee shops in 90 days", "reward": "Badge and 100 points", "points": 100,
   "from": "01 Oct 2026", "to": "31 Dec 2026", "st": "Selected", "rows": "LAF-207", "done": 1915,
   "metric": {"kind": "brands", "match": "coffee|dunkin|starbucks|costa|tim hortons", "days": 90, "target": 10}},
  {"id": "go-digital", "type": "Mission", "name": "Go digital", "budget": "1,000,000", "used": 0, "trig": "Digital engagement",
   "crit": "Log in to the bank app and activate 3 offers in 30 days", "reward": "200 points", "points": 200,
   "from": "01 Dec 2026", "to": "31 Mar 2027", "st": "Offered to bank", "rows": "LAF-205 LAF-210", "done": 0,
   "metric": {"kind": "offers_activated", "days": 30, "target": 3}}
]'::jsonb)
 where id = 'nova' and not (data ? 'game');
update public.pulse_programmes_seed set data = data || jsonb_build_object('game', '[
  {"id": "five-a-month", "type": "Mission", "name": "Five a month", "budget": "5,000,000", "used": 62, "trig": "Card transaction",
   "crit": "5 purchases at participating merchants in a calendar month", "reward": "500 points", "points": 500,
   "from": "01 Nov 2026", "to": "31 Jan 2027", "st": "Selected", "rows": "LAF-205", "done": 6120,
   "metric": {"kind": "purchases_month", "target": 5}},
  {"id": "weekly-regular", "type": "Streak", "name": "Weekly regular", "budget": "1,500,000", "used": 40, "trig": "Card transaction",
   "crit": "A purchase every week for 4 weeks in a row. One missed week is allowed. A second missed week resets the streak", "reward": "250 points at week 4", "points": 250,
   "from": "01 Nov 2026", "to": "28 Feb 2027", "st": "Selected", "rows": "LAF-206", "done": 2380,
   "metric": {"kind": "weekly_streak", "target": 4, "misses": 1}},
  {"id": "coffee-lover", "type": "Badge", "name": "Coffee lover", "budget": "500,000", "used": 38, "trig": "Card transaction",
   "crit": "10 purchases at coffee shops in 90 days", "reward": "Badge and 100 points", "points": 100,
   "from": "01 Oct 2026", "to": "31 Dec 2026", "st": "Selected", "rows": "LAF-207", "done": 1915,
   "metric": {"kind": "brands", "match": "coffee|dunkin|starbucks|costa|tim hortons", "days": 90, "target": 10}},
  {"id": "go-digital", "type": "Mission", "name": "Go digital", "budget": "1,000,000", "used": 0, "trig": "Digital engagement",
   "crit": "Log in to the bank app and activate 3 offers in 30 days", "reward": "200 points", "points": 200,
   "from": "01 Dec 2026", "to": "31 Mar 2027", "st": "Offered to bank", "rows": "LAF-205 LAF-210", "done": 0,
   "metric": {"kind": "offers_activated", "days": 30, "target": 3}}
]'::jsonb)
 where id = 'nova' and not (data ? 'game');

-- 2. Rewards credited for completed rules.
create table if not exists public.pulse_rewards (
  id           bigint generated always as identity primary key,
  reference    text not null unique,
  customer_ref text not null check (customer_ref ~ '^WALLET-[A-F0-9]{16}$'),
  bank_name    text not null default 'Nova Bank',
  programme_id text not null,
  rule_id      text not null,
  rule_type    text not null,
  rule_name    text not null,
  period       text not null,
  points       integer not null check (points >= 0),
  created_at   timestamptz not null default now(),
  unique (customer_ref, rule_id, period)
);
alter table public.pulse_rewards enable row level security;
revoke all on public.pulse_rewards from anon, authenticated;
grant select, insert on public.pulse_rewards to service_role;

create or replace function public.pulse_bonus_points(ref text)
returns integer language sql stable security definer set search_path = public as $$
  select coalesce(sum(points), 0)::integer from public.pulse_rewards where customer_ref = ref
$$;
revoke all on function public.pulse_bonus_points(text) from public, anon, authenticated;
grant execute on function public.pulse_bonus_points(text) to service_role;

-- 3. Progress on every selected rule, crediting the ones just completed.
create or replace function public.pulse_game_sync(p jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  ref    text := p->>'customer_ref';
  prog   public.pulse_programmes;
  r      jsonb;
  m      jsonb;
  kind   text;
  target integer;
  done   integer;
  per    text;
  bank   text;
  now_d  timestamp := now() at time zone 'Asia/Dubai';   -- Dubai local time
  wk     date;
  misses integer;
  allowed integer;
  got    public.pulse_rewards;
  out_rules jsonb := '[]'::jsonb;
  credited  jsonb := '[]'::jsonb;
begin
  if coalesce(ref, '') !~ '^WALLET-[A-F0-9]{16}$' then raise exception 'customer_ref must be a wallet id'; end if;
  perform pg_advisory_xact_lock(hashtext('pulse_redemptions:' || ref));
  select * into prog from public.pulse_programmes where id = coalesce(nullif(p->>'programme_id', ''), 'nova');
  if not found or jsonb_typeof(prog.data->'game') <> 'array' then
    return jsonb_build_object('rules', '[]'::jsonb, 'credited', '[]'::jsonb);
  end if;
  bank := coalesce(nullif(p->>'bank_name', ''),
    (select bank_name from public.pulse_earnings where customer_ref = ref order by created_at desc limit 1), 'Nova Bank');

  for r in select * from jsonb_array_elements(prog.data->'game') loop
    continue when r->>'st' is distinct from 'Selected';
    m := r->'metric'; kind := m->>'kind'; target := greatest(1, coalesce((m->>'target')::integer, 1)); done := null; per := 'once';

    if kind = 'purchases_month' then
      per := to_char(now_d, 'YYYY-MM');
      select count(*) into done from public.pulse_earnings
       where customer_ref = ref and status = 'settled' and to_char(settled_at at time zone 'Asia/Dubai', 'YYYY-MM') = per;
    elsif kind = 'brands' then
      select count(*) into done from public.pulse_earnings
       where customer_ref = ref and status = 'settled' and brand_name ~* (m->>'match')
         and settled_at > now() - make_interval(days => coalesce((m->>'days')::integer, 90));
    elsif kind = 'offers_activated' then
      select count(distinct o) into done from (
        select offer_id o from public.pulse_activations where customer = ref and at > now() - make_interval(days => coalesce((m->>'days')::integer, 30))
        union
        select offer_id from public.pulse_earnings where customer_ref = ref and created_at > now() - make_interval(days => coalesce((m->>'days')::integer, 30))
      ) x;
    elsif kind = 'weekly_streak' then   -- weeks in a row with a settled purchase, back from this week; one missed week allowed
      done := 0; misses := 0; allowed := coalesce((m->>'misses')::integer, 0);
      wk := date_trunc('week', now_d)::date;
      for i in 0 .. 52 loop
        if exists (select 1 from public.pulse_earnings where customer_ref = ref and status = 'settled'
                    and date_trunc('week', settled_at at time zone 'Asia/Dubai')::date = wk - i * 7) then
          done := done + 1;
        elsif i > 0 then   -- the current week can still come
          misses := misses + 1;
          exit when misses > allowed;
        end if;
        exit when done >= target;
      end loop;
    end if;

    got := null;
    if done is not null and done >= target then
      insert into public.pulse_rewards (reference, customer_ref, bank_name, programme_id, rule_id, rule_type, rule_name, period, points)
      values ('LUNE-BONUS-' || gen_random_uuid(), ref, bank, prog.id, r->>'id', r->>'type', r->>'name', per, coalesce((r->>'points')::integer, 0))
      on conflict (customer_ref, rule_id, period) do nothing
      returning * into got;
      if got.id is not null then credited := credited || to_jsonb(got); end if;
    end if;

    out_rules := out_rules || jsonb_build_object(
      'id', r->>'id', 'type', r->>'type', 'name', r->>'name', 'crit', r->>'crit', 'reward', r->>'reward',
      'points', coalesce((r->>'points')::integer, 0), 'to', r->>'to', 'tracked', done is not null,
      'done', least(coalesce(done, 0), target), 'target', target,
      'completed', exists (select 1 from public.pulse_rewards w where w.customer_ref = ref and w.rule_id = r->>'id' and w.period = per));
  end loop;

  return jsonb_build_object('rules', out_rules, 'credited', credited);
end;
$$;
revoke all on function public.pulse_game_sync(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_game_sync(jsonb) to service_role;

-- 4. Rewards count in the balance a transfer or a gift card can spend.
CREATE OR REPLACE FUNCTION public.pulse_redemption_create(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
  select coalesce(sum(points), 0) + public.pulse_bonus_points(ref) into earned from public.pulse_earnings where customer_ref = ref;   -- earned includes mission, streak and badge rewards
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
$function$;

CREATE OR REPLACE FUNCTION public.pulse_giftcard_order(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  start_points constant integer := 48350;   -- same start as the cosmo function
  hourly_cap   constant integer := 200;
  ref   text := p->>'customer_ref';
  idem  text := nullif(p->>'idempotency_key', '');
  oid   text := p->>'offer_id';
  val   integer := nullif(p->>'value_aed', '')::integer;
  bank  text := coalesce(nullif(p->>'bank_name', ''), 'Nova Bank');
  debit integer;
  bname text;
  bal   integer;
  r     pulse_redemptions;
  g     pulse_giftcards;
  replayed boolean := false;
begin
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

    insert into pulse_giftcards (reference_number, customer_ref, offer_id, brand, value_aed, code, order_no, created_at)
    values (r.reference_number, ref, oid, bname, val,
            upper(substr(md5(gen_random_uuid()::text), 1, 4) || '-' || substr(md5(gen_random_uuid()::text), 1, 4) || '-' ||
                  substr(md5(gen_random_uuid()::text), 1, 4)),
            r.cosmo_transaction_id, r.created_at);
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
