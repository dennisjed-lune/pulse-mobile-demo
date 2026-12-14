-- The wallet labels a streak row in weeks or months: the sync returns the streak's period (TECH-10898).
CREATE OR REPLACE FUNCTION public.pulse_game_sync(p jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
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
      'points', coalesce((d->>'pts')::integer, 0), 'badge', d->>'badge', 'meas', d->>'meas', 'per', d->'streak'->>'per', 'to', d->>'to', 'tracked', done is not null,
      'done', least(coalesce(done, 0), target), 'target', target,
      'completed', exists (select 1 from pulse_rewards w where w.customer_ref = ref and w.rule_id = g.id and w.period = per));
  end loop;
  return jsonb_build_object('rules', out_rules, 'credited', credited);
end $function$;
