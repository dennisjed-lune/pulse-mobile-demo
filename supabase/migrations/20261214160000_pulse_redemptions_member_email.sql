-- The member's email on the partner account goes to Cosmo with the transfer (TECH-10886, demo review 14 Dec 2026).
-- Cosmo's destination account takes destinationUserEmail next to destinationUserId; some partners require it.
alter table public.pulse_redemptions add column if not exists member_email text;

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
    (reference_number, customer_ref, idempotency_key, bank_name, partner_key, cosmo_program_id, member_id, member_email,
     destination_points, debit_points, debit_value_subunits)
  values
    ('LUNE-DEMO-' || gen_random_uuid(), ref, idem, coalesce(nullif(p->>'bank_name', ''), 'Nova Bank'), p->>'partner_key', p->>'cosmo_program_id', p->>'member_id', nullif(lower(trim(coalesce(p->>'member_email', ''))), ''),
     dest, debit, debit)
  returning * into created;

  return jsonb_build_object('order', to_jsonb(created), 'replayed', false);
end;
$function$;
