-- 016: gamification rules in the shared store (TECH-10898, 14 Dec 2026).
-- Pulse Admin creates a rule (Draft) and offers it to the bank (Offered to bank); LuneHub selects, declines or stops it
-- (Selected / Declined / Stopped); the wallet shows the Selected rules with the customer's progress and credits completed ones.
-- The client side is Dennis's (PS.saveGameRule, PS.gameRuleStatus, state.game_rules in Pulse Admin, LuneHub and the wallet).
-- Replaces the rules 20261214130000 put in the Nova Rewards programme data.

create sequence if not exists public.pulse_game_rule_seq start 5;

create table if not exists public.pulse_game_rules (
  id         text primary key,
  prog       text not null,
  data       jsonb not null,
  sort       integer not null default 0,
  updated_at timestamptz not null default now()
);
create table if not exists public.pulse_game_rules_seed (like public.pulse_game_rules including all);
alter table public.pulse_game_rules enable row level security;
alter table public.pulse_game_rules_seed enable row level security;
revoke all on public.pulse_game_rules, public.pulse_game_rules_seed from anon, authenticated;

insert into public.pulse_game_rules (id, prog, sort, data) values
  ('GR-1', 'nova', 1, '{"type": "Mission", "name": "Five a month", "trig": "Card transaction", "meas": "Number of purchases", "where": "Any participating merchant", "target": "5", "win": "In a calendar month", "crit": "5 purchases at participating merchants in a calendar month", "reward": "500 points", "pts": 500, "budget": 5000000, "used": 62, "from": "2026-11-01", "to": "2027-01-31", "st": "Selected", "rows": "LAF-205", "done": 6120, "cards": "All Nova Rewards cards", "tier": "All tiers", "badge": ""}'::jsonb),
  ('GR-2', 'nova', 2, '{"type": "Streak", "name": "Weekly regular", "trig": "Card transaction", "meas": "Number of purchases", "where": "Any participating merchant", "target": "", "win": "", "streak": {"per": "Week", "min": 1, "runs": 4, "grace": 1, "steps": ""}, "crit": "A purchase every week for 4 weeks in a row. One missed week is allowed. A second missed week resets the streak", "reward": "250 points at week 4", "pts": 250, "budget": 1500000, "used": 40, "from": "2026-11-01", "to": "2027-02-28", "st": "Selected", "rows": "LAF-206", "done": 2380, "cards": "All Nova Rewards cards", "tier": "All tiers", "badge": ""}'::jsonb),
  ('GR-3', 'nova', 3, '{"type": "Badge", "name": "Coffee lover", "trig": "Card transaction", "meas": "Number of purchases", "where": "Merchant: Coffee Planet", "target": "10", "win": "In 90 days", "crit": "10 purchases at Coffee Planet in 90 days", "reward": "Badge and 100 points", "pts": 100, "budget": 500000, "used": 38, "from": "2026-10-01", "to": "2026-12-31", "st": "Selected", "rows": "LAF-207", "done": 1915, "cards": "All Nova Rewards cards", "tier": "All tiers", "badge": "Coffee lover"}'::jsonb),
  ('GR-4', 'nova', 4, '{"type": "Mission", "name": "Go digital", "trig": "Digital engagement", "meas": "Offers activated", "where": "", "target": "3", "win": "In 30 days", "crit": "Activate 3 offers in 30 days", "reward": "200 points", "pts": 200, "budget": 1000000, "used": 0, "from": "2026-12-01", "to": "2027-03-31", "st": "Offered to bank", "rows": "LAF-205 LAF-210", "done": 0, "cards": "All Nova Rewards cards", "tier": "All tiers", "badge": ""}'::jsonb)
on conflict (id) do nothing;
insert into public.pulse_game_rules_seed (id, prog, sort, data) select id, prog, sort, data from public.pulse_game_rules on conflict (id) do nothing;

-- The rules now live in pulse_game_rules, not in the programme.
update public.pulse_programmes set data = data - 'game' where data ? 'game';
update public.pulse_programmes_seed set data = data - 'game' where data ? 'game';

-- Pulse Admin: create or change a rule.
create or replace function public.pulse_game_rule_save(p_id text, p_data jsonb, p_by text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare rid text := nullif(trim(coalesce(p_id, '')), ''); prog text := p_data->>'prog'; cur pulse_game_rules;
begin
  if p_data is null or jsonb_typeof(p_data) <> 'object' or length(p_data::text) > 20000 then raise exception 'Rule data is not valid'; end if;
  if coalesce(trim(p_data->>'name'), '') = '' or length(p_data->>'name') > 60 then raise exception 'Enter a rule name of 60 characters or fewer'; end if;
  if p_data->>'type' not in ('Mission', 'Streak', 'Badge') then raise exception 'Rule type must be Mission, Streak or Badge'; end if;
  if coalesce(p_data->>'st', 'Draft') not in ('Draft', 'Offered to bank', 'Selected', 'Declined', 'Stopped') then raise exception 'Unknown rule status %', p_data->>'st'; end if;
  if not exists (select 1 from pulse_programmes where id = prog) then raise exception 'Unknown programme %', prog; end if;
  if rid is not null then
    select * into cur from pulse_game_rules where id = rid;
    if cur.id is null then raise exception 'Rule % not found', rid; end if;
    if cur.prog <> prog then raise exception 'A rule stays with its programme'; end if;
  else
    rid := 'GR-' || nextval('pulse_game_rule_seq');
  end if;
  insert into pulse_game_rules (id, prog, data, sort)
  values (rid, prog, (p_data - 'id' - 'done') || jsonb_build_object('st', coalesce(p_data->>'st', 'Draft')),
          coalesce(cur.sort, (select coalesce(max(sort), 0) + 1 from pulse_game_rules)))
  on conflict (id) do update set data = excluded.data || jsonb_build_object('done', coalesce((pulse_game_rules.data->>'done')::integer, 0)), updated_at = now();
  perform pulse_log(case when cur.id is null then 'game_rule_new' else 'game_rule_save' end, null,
    jsonb_build_object('rule', rid, 'name', p_data->>'name', 'programme', prog, 'status', coalesce(p_data->>'st', 'Draft'), 'by', p_by));
  perform pulse_bump();
  return jsonb_build_object('ok', true, 'id', rid, 'version', pulse_version());
end $$;

-- LuneHub: the bank selects, declines or stops a rule Lune offered.
create or replace function public.pulse_game_rule_status(p_id text, p_status text, p_by text default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare cur pulse_game_rules;
begin
  if p_status not in ('Offered to bank', 'Selected', 'Declined', 'Stopped') then raise exception 'Unknown rule status %', p_status; end if;
  select * into cur from pulse_game_rules where id = p_id;
  if cur.id is null then raise exception 'Rule % not found', p_id; end if;
  if cur.data->>'st' = 'Draft' then raise exception 'Lune has not offered this rule to the bank yet'; end if;
  update pulse_game_rules set data = data || jsonb_build_object('st', p_status), updated_at = now() where id = p_id;
  perform pulse_log('game_rule_status', null, jsonb_build_object('rule', p_id, 'name', cur.data->>'name', 'from', cur.data->>'st', 'to', p_status, 'by', p_by));
  perform pulse_bump();
  return jsonb_build_object('ok', true, 'version', pulse_version());
end $$;

-- Same access as the other store functions (pulse_programme_save): the pages call them with the publishable key.
grant execute on function public.pulse_game_rule_save(text, jsonb, text) to anon, authenticated, service_role;
grant execute on function public.pulse_game_rule_status(text, text, text) to anon, authenticated, service_role;

-- A demo reset puts the default rules back, like the programmes.
create or replace function public.pulse_reset_game_rules() returns trigger language plpgsql security definer set search_path = public as $$
begin
  delete from pulse_game_rules where true;
  insert into pulse_game_rules (id, prog, data, sort) select id, prog, data, sort from pulse_game_rules_seed;
  return null;
end $$;
drop trigger if exists pulse_reset_game_rules on public.pulse_events;
create trigger pulse_reset_game_rules after insert on public.pulse_events for each row when (new.action = 'reset') execute function pulse_reset_game_rules();

-- The store state carries the rules.
CREATE OR REPLACE FUNCTION public.pulse_state()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
  select jsonb_build_object(
    'version', (select v from pulse_meta where k = 'version'),
    'today', current_date,
    'partners', coalesce((select jsonb_agg(to_jsonb(p) order by sort) from pulse_partners p), '[]'),
    'brands', coalesce((select jsonb_agg(to_jsonb(b) order by name) from pulse_brands b), '[]'),
    'offers', coalesce((select jsonb_agg(to_jsonb(o) order by sort, id) from pulse_offers o), '[]'),
    'offer_banks', coalesce((select jsonb_agg(to_jsonb(x)) from pulse_offer_banks x), '[]'),
    'activations', coalesce((select jsonb_agg(jsonb_build_object('offer_id', offer_id, 'bank', bank, 'n', n))
      from (select offer_id, bank, count(*) n from pulse_activations group by offer_id, bank) a), '[]'),
    'programmes', coalesce((select jsonb_agg(data order by sort, id) from pulse_programmes), '[]'),
    'campaign_stats', coalesce((select jsonb_agg(to_jsonb(c)) from pulse_campaign_stats c), '[]'),
    'events', coalesce((select jsonb_agg(to_jsonb(e) order by id desc) from (select * from pulse_events order by id desc limit 50) e), '[]'),
    -- gamification rules (016); done = the rule's sample completions plus wallet customers who completed it
    'game_rules', coalesce((select jsonb_agg(g.data || jsonb_build_object('id', g.id, 'prog', g.prog,
        'done', coalesce((g.data->>'done')::integer, 0) + (select count(*) from pulse_rewards w where w.rule_id = g.id)) order by g.sort, g.id)
      from pulse_game_rules g), '[]'))
$function$;

-- What a rule counts for one customer between two times: settled purchases (with the rule's Where), or offers activated.
create or replace function public.pulse_game_count(ref text, d jsonb, t0 timestamptz, t1 timestamptz)
returns numeric language plpgsql stable security definer set search_path = public as $$
declare meas text := coalesce(d->>'meas', 'Number of purchases'); wh text := coalesce(d->>'where', ''); n numeric;
begin
  if meas = 'Offers activated' then
    select count(distinct o) into n from (
      select offer_id o from pulse_activations where customer = ref and at >= t0 and at < t1
      union select offer_id from pulse_earnings where customer_ref = ref and created_at >= t0 and created_at < t1) x;
    return n;
  end if;
  if meas not in ('Number of purchases', 'Total spend (AED)', 'Different merchants') then return null; end if;   -- App logins: the bank's app tracks them
  select case meas when 'Total spend (AED)' then coalesce(sum(e.spend_aed), 0)
                   when 'Different merchants' then count(distinct e.brand_name)
                   else count(*) end
    into n
    from pulse_earnings e left join pulse_offers o on o.id = e.offer_id left join pulse_brands b on b.id = o.brand_id
   where e.customer_ref = ref and e.status = 'settled' and e.settled_at >= t0 and e.settled_at < t1
     and (wh in ('', 'Any participating merchant')
          or (wh like 'Category: %' and b.category = substr(wh, 11))
          or (wh like 'Merchant: %' and e.brand_name = substr(wh, 11)));
  return n;
end $$;
revoke all on function public.pulse_game_count(text, jsonb, timestamptz, timestamptz) from public, anon, authenticated;
grant execute on function public.pulse_game_count(text, jsonb, timestamptz, timestamptz) to service_role;

-- Progress on the bank's selected rules for one customer; credits the ones just completed (once, or once a month).
create or replace function public.pulse_game_sync(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare
  ref text := p->>'customer_ref'; v_prog text := coalesce(nullif(p->>'programme_id', ''), 'nova');
  g pulse_game_rules; d jsonb; sk jsonb; target numeric; done numeric; per text; bank text; win text;
  tz constant text := 'Asia/Dubai'; today date := (now() at time zone tz)::date; t0 timestamptz;
  ps date; pe date; step interval; misses integer; grace integer; mn numeric;
  got pulse_rewards; out_rules jsonb := '[]'; credited jsonb := '[]';
begin
  if coalesce(ref, '') !~ '^WALLET-[A-F0-9]{16}$' then raise exception 'customer_ref must be a wallet id'; end if;
  perform pg_advisory_xact_lock(hashtext('pulse_redemptions:' || ref));
  bank := coalesce(nullif(p->>'bank_name', ''), (select bank_name from pulse_earnings where customer_ref = ref order by created_at desc limit 1), 'Nova Bank');

  for g in select * from pulse_game_rules r where r.prog = v_prog and r.data->>'st' = 'Selected' order by r.sort, r.id loop
    d := g.data;
    continue when (d->>'from') ~ '^\d{4}-' and (d->>'from')::date > today;
    continue when (d->>'to') ~ '^\d{4}-' and (d->>'to')::date < today;
    per := 'once'; done := null;

    if d->>'type' = 'Streak' then   -- periods in a row with at least the minimum, back from this one; missed periods up to the grace
      sk := coalesce(d->'streak', '{}'); target := greatest(1, coalesce((sk->>'runs')::numeric, 4));
      mn := greatest(1, coalesce((sk->>'min')::numeric, 1)); grace := coalesce((sk->>'grace')::integer, 0);
      step := case when sk->>'per' = 'Month' then interval '1 month' else interval '1 week' end;
      ps := date_trunc(case when sk->>'per' = 'Month' then 'month' else 'week' end, today)::date;
      done := 0; misses := 0;
      for i in 0 .. 60 loop
        pe := (ps + step)::date;
        if pulse_game_count(ref, d, (ps::timestamp at time zone tz), (pe::timestamp at time zone tz)) >= mn then done := done + 1;
        elsif i > 0 then misses := misses + 1; exit when misses > grace;
        end if;
        exit when done >= target;
        ps := (ps - step)::date;
      end loop;
    else
      target := greatest(1, coalesce(nullif(d->>'target', '')::numeric, 1)); win := coalesce(d->>'win', 'In 30 days');
      if win = 'In a calendar month' then t0 := (date_trunc('month', today)::timestamp at time zone tz); per := to_char(today, 'YYYY-MM');
      elsif win = 'In 90 days' then t0 := now() - interval '90 days';
      elsif win = 'Before the rule ends' and (d->>'from') ~ '^\d{4}-' then t0 := ((d->>'from')::date::timestamp at time zone tz);
      else t0 := now() - interval '30 days';
      end if;
      done := pulse_game_count(ref, d, t0, now() + interval '1 minute');
    end if;

    got := null;
    if done is not null and done >= target then
      insert into pulse_rewards (reference, customer_ref, bank_name, programme_id, rule_id, rule_type, rule_name, period, points)
      values ('LUNE-BONUS-' || gen_random_uuid(), ref, bank, g.prog, g.id, d->>'type', d->>'name', per, coalesce((d->>'pts')::integer, 0))
      on conflict (customer_ref, rule_id, period) do nothing returning * into got;
      if got.id is not null then credited := credited || to_jsonb(got); end if;
    end if;

    out_rules := out_rules || jsonb_build_object('id', g.id, 'type', d->>'type', 'name', d->>'name', 'crit', d->>'crit', 'reward', d->>'reward',
      'points', coalesce((d->>'pts')::integer, 0), 'badge', d->>'badge', 'meas', d->>'meas', 'to', d->>'to', 'tracked', done is not null,
      'done', least(coalesce(done, 0), target), 'target', target,
      'completed', exists (select 1 from pulse_rewards w where w.customer_ref = ref and w.rule_id = g.id and w.period = per));
  end loop;
  return jsonb_build_object('rules', out_rules, 'credited', credited);
end $$;
revoke all on function public.pulse_game_sync(jsonb) from public, anon, authenticated;
grant execute on function public.pulse_game_sync(jsonb) to service_role;
