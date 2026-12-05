-- =====================================================================
-- KWh Queue & POS  —  Migration 004  (VOUCHERS)
-- Run ONCE in the Supabase SQL Editor, AFTER 001, 002 and 003_admin.
-- (Named 004 because 003_admin.sql already exists.)
--
-- BACK UP FIRST (Supabase: Database -> Backups, or make a Branch).
-- Test on fake data, never on live event data.
--
-- MONEY MODEL (important):
--   orders.total_amount  stays the GROSS subtotal. It is immutable (trigger)
--                        and must equal the sum of order_items.
--   orders.discount_amount = voucher discount (0 = none)
--   amount due / paid    = total_amount - discount_amount
--   payment_records      store the NET amount actually paid.
-- Existing orders keep discount_amount = 0, so nothing changes for them.
--
-- Replaced functions (same signatures, original logic + voucher handling):
--   mark_order_paid, reverse_order_payment, cancel_order,
--   list_cashier_orders, list_event_orders, get_ticket_status,
--   _event_report, get_event_full_report
-- Rollback: 004_vouchers_rollback.sql restores the originals.
-- =====================================================================

-- ---------------------------------------------------------------------
-- TABLES
-- ---------------------------------------------------------------------
create table public.voucher_batches (
  id               uuid primary key default gen_random_uuid(),
  label            text not null check (char_length(btrim(label)) between 1 and 60),
  event_id         uuid references public.events(id),      -- event active at generation (for the card text)
  discount_type    text not null check (discount_type in ('percent','rupiah')),
  discount_value   integer not null check (discount_value > 0),
  max_discount     integer check (max_discount is null or max_discount > 0),   -- cap, percent type only
  min_spend        integer not null default 0 check (min_spend >= 0),
  max_uses         integer not null default 1 check (max_uses between 1 and 10000),
  expires_on       date,                                    -- valid through the END of this day (WIB)
  is_active        boolean not null default true,           -- batch on/off switch
  created_by_role  text not null,
  created_at       timestamptz not null default now(),
  constraint voucher_batches_pct_range
    check (discount_type <> 'percent' or discount_value between 1 and 100),
  constraint voucher_batches_rupiah_max
    check (discount_type <> 'rupiah' or discount_value <= 10000000)
);

create table public.vouchers (
  id          uuid primary key default gen_random_uuid(),
  batch_id    uuid not null references public.voucher_batches(id),
  serial      bigint generated always as identity unique,   -- printed #0001 (global, never repeats)
  code        text not null unique,                         -- KWH-XXXX-XXXX
  code_key    text not null unique,                         -- the 8 secret characters
  uses_count  integer not null default 0 check (uses_count >= 0),
  voided      boolean not null default false,               -- lost/stolen card
  voided_at   timestamptz,
  void_note   text,
  created_at  timestamptz not null default now()
);
create index vouchers_batch_idx on public.vouchers (batch_id);

-- Immutable audit log: generate / void / unvoid / batch_on / batch_off / apply / remove / release
create table public.voucher_events (
  id          bigint generated always as identity primary key,
  voucher_id  uuid references public.vouchers(id),
  batch_id    uuid references public.voucher_batches(id),
  order_id    uuid references public.orders(id),
  action      text not null,
  amount      integer,
  actor_role  text not null,
  note        text,
  created_at  timestamptz not null default now()
);
create index voucher_events_voucher_idx on public.voucher_events (voucher_id);
create index voucher_events_batch_idx   on public.voucher_events (batch_id);

-- Failed redeem attempts (throttling, same idea as osis_login_attempts)
create table public.voucher_attempts (
  id           bigint generated always as identity primary key,
  role         text not null,
  attempted_at timestamptz not null default now()
);
create index voucher_attempts_idx on public.voucher_attempts (attempted_at);

alter table public.voucher_batches  enable row level security;
alter table public.vouchers         enable row level security;
alter table public.voucher_events   enable row level security;
alter table public.voucher_attempts enable row level security;
revoke all on public.voucher_batches, public.vouchers, public.voucher_events, public.voucher_attempts
  from anon, authenticated;

create trigger voucher_events_immutable before update or delete on public.voucher_events
  for each row execute function public._block_mutation();
create trigger vouchers_no_delete before delete on public.vouchers
  for each row execute function public._block_mutation();
create trigger voucher_batches_no_delete before delete on public.voucher_batches
  for each row execute function public._block_mutation();

-- ---------------------------------------------------------------------
-- ORDERS: new columns (safe defaults, old orders unaffected)
-- ---------------------------------------------------------------------
alter table public.orders
  add column voucher_id         uuid references public.vouchers(id),
  add column discount_amount    integer not null default 0,
  add column voucher_applied_at timestamptz;
alter table public.orders
  add constraint orders_discount_ok       check (discount_amount >= 0 and discount_amount <= total_amount),
  add constraint orders_voucher_consistent check (voucher_id is not null or discount_amount = 0);
create index orders_voucher_idx on public.orders (voucher_id) where voucher_id is not null;

-- A PAID order's voucher/discount can never change (money already recorded).
create or replace function public._orders_discount_guard() returns trigger
language plpgsql as $$
begin
  if old.payment_status = 'paid' and new.payment_status = 'paid'
     and (new.discount_amount is distinct from old.discount_amount
          or new.voucher_id is distinct from old.voucher_id) then
    raise exception 'IMMUTABLE_RECORD' using errcode = 'P0001';
  end if;
  return new;
end $$;
create trigger orders_discount_guard before update on public.orders
  for each row execute function public._orders_discount_guard();

-- ---------------------------------------------------------------------
-- INTERNAL HELPERS
-- ---------------------------------------------------------------------

-- "kwh-7f4k 2qxm" -> "7F4K2QXM"; returns null when it cannot be a code.
create or replace function public._voucher_code_key(p text) returns text
language plpgsql immutable set search_path = public, pg_temp as $$
declare s text;
begin
  if p is null or char_length(p) > 40 then return null; end if;
  s := upper(regexp_replace(p, '[^A-Za-z0-9]', '', 'g'));
  if char_length(s) = 11 and left(s, 3) = 'KWH' then s := substr(s, 4); end if;
  if s !~ '^[ABCDEFGHJKLMNPQRSTUVWXYZ23456789]{8}$' then return null; end if;
  return s;
end $$;

-- 8 uniformly random characters from a 32-char alphabet (256 / 32: no modulo bias).
create or replace function public._gen_voucher_key() returns text
language plpgsql volatile security definer set search_path = public, extensions, pg_temp as $$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  b bytea := gen_random_bytes(8);
  s text := '';
  i int;
begin
  for i in 0..7 loop
    s := s || substr(alphabet, (get_byte(b, i) & 31) + 1, 1);
  end loop;
  return s;
end $$;

create or replace function public._voucher_status(v public.vouchers, b public.voucher_batches) returns text
language sql stable set search_path = public, pg_temp as $$
  select case
    when v.voided                          then 'voided'
    when not b.is_active                   then 'inactive'
    when v.uses_count >= b.max_uses        then 'used'
    when b.expires_on is not null
         and now() >= ((b.expires_on + 1)::timestamp at time zone 'Asia/Jakarta') then 'expired'
    else 'available' end;
$$;

-- Server-side discount: percent (with optional cap) or fixed Rupiah, never above the subtotal.
create or replace function public._voucher_discount(b public.voucher_batches, p_total integer) returns integer
language sql immutable set search_path = public, pg_temp as $$
  select least(
    p_total,
    case b.discount_type
      when 'rupiah'  then b.discount_value
      else least((p_total::bigint * b.discount_value / 100)::integer,
                 coalesce(b.max_discount, 2147483647)) end);
$$;

create or replace function public._order_json_v(o public.orders) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select public._order_json(o) || jsonb_build_object(
    'discount_amount', o.discount_amount,
    'amount_due', o.total_amount - o.discount_amount,
    'voucher_id', o.voucher_id,
    'voucher_code', (select v.code from public.vouchers v where v.id = o.voucher_id),
    'voucher_applied_at', o.voucher_applied_at);
$$;

create or replace function public._voucher_json(v public.vouchers, b public.voucher_batches) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'id', v.id, 'serial', v.serial, 'code', v.code,
    'batch_id', b.id, 'batch_label', b.label,
    'status', public._voucher_status(v, b),
    'uses_count', v.uses_count, 'max_uses', b.max_uses,
    'voided', v.voided, 'void_note', v.void_note);
$$;

create or replace function public._voucher_batch_json(b public.voucher_batches) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'id', b.id, 'label', b.label,
    'event_name', (select e.name from public.events e where e.id = b.event_id),
    'discount_type', b.discount_type, 'discount_value', b.discount_value,
    'max_discount', b.max_discount, 'min_spend', b.min_spend, 'max_uses', b.max_uses,
    'expires_on', b.expires_on, 'is_active', b.is_active, 'created_at', b.created_at);
$$;

-- ---------------------------------------------------------------------
-- ADMIN: GENERATE
-- ---------------------------------------------------------------------
create or replace function public.admin_generate_vouchers(
  p_token text, p_label text, p_count integer, p_type text, p_value integer,
  p_max_discount integer, p_min_spend integer, p_max_uses integer, p_expires_on date)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  v_role text; v_label text := btrim(coalesce(p_label, ''));
  b public.voucher_batches; v_event uuid; v_key text; v_id uuid;
  v_made int := 0; v_tries int := 0; v_cap int; v_rows int;
begin
  v_role := public._auth(p_token, array['admin']);
  if char_length(v_label) < 1 or char_length(v_label) > 60
     or p_count is null or p_count < 1 or p_count > 1000
     or p_type is null or p_type not in ('percent','rupiah')
     or p_value is null or p_value < 1
     or (p_type = 'percent' and p_value > 100)
     or (p_type = 'rupiah'  and p_value > 10000000)
     or (p_max_discount is not null and (p_max_discount < 1 or p_max_discount > 10000000))
     or p_min_spend is null or p_min_spend < 0 or p_min_spend > 10000000
     or p_max_uses is null or p_max_uses < 1 or p_max_uses > 10000
     or (p_expires_on is not null and p_expires_on < (now() at time zone 'Asia/Jakarta')::date) then
    raise exception 'INVALID_VOUCHER_PARAMS' using errcode = 'P0001';
  end if;
  v_cap := case when p_type = 'percent' then p_max_discount else null end;
  select id into v_event from public.events where status = 'active';

  insert into public.voucher_batches(label, event_id, discount_type, discount_value, max_discount,
                                     min_spend, max_uses, expires_on, created_by_role)
  values (v_label, v_event, p_type, p_value, v_cap, p_min_spend, p_max_uses, p_expires_on, v_role)
  returning * into b;

  while v_made < p_count loop
    v_tries := v_tries + 1;
    if v_tries > p_count * 5 + 50 then
      raise exception 'VOUCHER_GENERATION_FAILED' using errcode = 'P0001';
    end if;
    v_key := public._gen_voucher_key();
    v_id := null;
    insert into public.vouchers(batch_id, code, code_key)
    values (b.id, 'KWH-' || substr(v_key, 1, 4) || '-' || substr(v_key, 5, 4), v_key)
    on conflict do nothing
    returning id into v_id;
    if v_id is not null then v_made := v_made + 1; end if;   -- collision => loop again with a new code
  end loop;

  insert into public.voucher_events(batch_id, action, amount, actor_role, note)
  values (b.id, 'generate', p_count, v_role, v_label);

  return jsonb_build_object(
    'batch', public._voucher_batch_json(b),
    'vouchers', coalesce((select jsonb_agg(public._voucher_json(v, b) order by v.serial)
                            from public.vouchers v where v.batch_id = b.id), '[]'::jsonb));
end $$;

-- ---------------------------------------------------------------------
-- ADMIN: LIST / TOTALS / USED
-- ---------------------------------------------------------------------
create or replace function public.admin_list_voucher_batches(p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text;
begin
  v_role := public._auth(p_token, array['admin']);
  return coalesce((
    select jsonb_agg(public._voucher_batch_json(b) || jsonb_build_object(
      'generated', s.generated, 'used', s.used, 'remaining', s.remaining,
      'discount_total', s.discount_total,
      'max_per_use', s.maxd,
      'exposure_max', case when s.maxd is null then null else s.generated::bigint * b.max_uses * s.maxd end,
      'exposure_left', case when s.maxd is null then null else s.uses_left * s.maxd end)
      order by b.created_at desc)
    from public.voucher_batches b
    cross join lateral (
      select count(*)::int as generated,
             count(*) filter (where v.uses_count > 0)::int as used,
             count(*) filter (where public._voucher_status(v, b) = 'available')::int as remaining,
             coalesce(sum(greatest(b.max_uses - v.uses_count, 0))
                        filter (where public._voucher_status(v, b) = 'available'), 0)::bigint as uses_left,
             coalesce((select sum(o.discount_amount) from public.orders o
                         join public.vouchers v2 on v2.id = o.voucher_id
                        where v2.batch_id = b.id), 0)::bigint as discount_total,
             case b.discount_type when 'rupiah' then b.discount_value else b.max_discount end as maxd
        from public.vouchers v where v.batch_id = b.id) s), '[]'::jsonb);
end $$;

create or replace function public.admin_list_vouchers(
  p_token text, p_batch_id uuid default null, p_search text default null,
  p_status text default 'all')
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v_q text := btrim(coalesce(p_search, '')); v_key text; v_serial bigint;
begin
  v_role := public._auth(p_token, array['admin']);
  if p_status is null or p_status not in ('all','available','used','expired','inactive','voided') then
    raise exception 'INVALID_REQUEST' using errcode = 'P0001';
  end if;
  v_key := public._voucher_code_key(v_q);
  v_serial := case when regexp_replace(v_q, '^#', '') ~ '^[0-9]{1,9}$'
                   then regexp_replace(v_q, '^#', '')::bigint else null end;
  return coalesce((
    select jsonb_agg(public._voucher_json(v, b) order by v.serial)
      from public.vouchers v join public.voucher_batches b on b.id = v.batch_id
     where (p_batch_id is null or v.batch_id = p_batch_id)
       and (p_status = 'all' or public._voucher_status(v, b) = p_status)
       and (v_q = '' or v.code_key = v_key or v.serial = v_serial
            or position(upper(v_q) in v.code) > 0)), '[]'::jsonb);
end $$;

create or replace function public.admin_list_voucher_usage(p_token text, p_batch_id uuid default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text;
begin
  v_role := public._auth(p_token, array['admin']);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'serial', v.serial, 'code', v.code, 'batch_label', b.label,
             'customer_name', o.customer_name, 'customer_class', o.customer_class,
             'queue_number', o.queue_number, 'event_name', e.name,
             'discount_amount', o.discount_amount, 'payment_status', o.payment_status,
             'applied_at', o.voucher_applied_at)
           order by o.voucher_applied_at desc)
      from public.orders o
      join public.vouchers v on v.id = o.voucher_id
      join public.voucher_batches b on b.id = v.batch_id
      join public.events e on e.id = o.event_id
     where (p_batch_id is null or v.batch_id = p_batch_id)), '[]'::jsonb);
end $$;

-- ---------------------------------------------------------------------
-- ADMIN: VOID / SWITCH
-- ---------------------------------------------------------------------
create or replace function public.admin_set_voucher_voided(
  p_token text, p_voucher_id uuid, p_voided boolean, p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v public.vouchers; b public.voucher_batches;
begin
  v_role := public._auth(p_token, array['admin']);
  if p_voided is null then raise exception 'INVALID_REQUEST' using errcode = 'P0001'; end if;
  select * into v from public.vouchers where id = p_voucher_id for update;
  if not found then raise exception 'VOUCHER_NOT_FOUND' using errcode = 'P0001'; end if;
  if v.voided is distinct from p_voided then
    update public.vouchers
       set voided = p_voided,
           voided_at = case when p_voided then now() else null end,
           void_note = case when p_voided then nullif(left(btrim(coalesce(p_note, '')), 200), '') else null end
     where id = v.id returning * into v;
    insert into public.voucher_events(voucher_id, batch_id, action, actor_role, note)
    values (v.id, v.batch_id, case when p_voided then 'void' else 'unvoid' end, v_role,
            nullif(left(btrim(coalesce(p_note, '')), 200), ''));
  end if;
  select * into b from public.voucher_batches where id = v.batch_id;
  return public._voucher_json(v, b);
end $$;

create or replace function public.admin_set_batch_active(p_token text, p_batch_id uuid, p_active boolean)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; b public.voucher_batches;
begin
  v_role := public._auth(p_token, array['admin']);
  if p_active is null then raise exception 'INVALID_REQUEST' using errcode = 'P0001'; end if;
  select * into b from public.voucher_batches where id = p_batch_id for update;
  if not found then raise exception 'VOUCHER_NOT_FOUND' using errcode = 'P0001'; end if;
  if b.is_active is distinct from p_active then
    update public.voucher_batches set is_active = p_active where id = b.id returning * into b;
    insert into public.voucher_events(batch_id, action, actor_role)
    values (b.id, case when p_active then 'batch_on' else 'batch_off' end, v_role);
  end if;
  return public._voucher_batch_json(b);
end $$;

-- ---------------------------------------------------------------------
-- CASHIER: APPLY / REMOVE
--  * Lock order: ORDER row first, then VOUCHER row (same everywhere => no deadlock).
--  * Code problems are RETURNED as {ok:false,error} so the failed attempt is
--    kept for throttling (a raised error would roll the log row back).
--  * Order-state problems are raised.
-- ---------------------------------------------------------------------
create or replace function public.apply_voucher(p_token text, p_order_id uuid, p_code text)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  v_role text; o public.orders; v public.vouchers; b public.voucher_batches;
  v_key text; v_disc int;
begin
  v_role := public._auth(p_token, array['cashier','admin']);

  delete from public.voucher_attempts where attempted_at < now() - interval '1 hour';
  if (select count(*) from public.voucher_attempts
       where attempted_at > now() - interval '10 minutes') >= 20 then
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_TOO_MANY_ATTEMPTS');
  end if;

  select * into o from public.orders where id = p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND' using errcode = 'P0001'; end if;
  perform public._require_active_event(o.event_id);
  if o.production_status = 'cancelled' then raise exception 'ORDER_CANCELLED' using errcode = 'P0001'; end if;
  if o.payment_status = 'paid' then raise exception 'VOUCHER_ORDER_PAID' using errcode = 'P0001'; end if;
  if o.voucher_id is not null then raise exception 'ORDER_HAS_VOUCHER' using errcode = 'P0001'; end if;

  v_key := public._voucher_code_key(p_code);
  if v_key is null then
    insert into public.voucher_attempts(role) values (v_role);
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_INVALID');
  end if;

  select * into v from public.vouchers where code_key = v_key for update;
  if not found then
    insert into public.voucher_attempts(role) values (v_role);
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_INVALID');
  end if;
  select * into b from public.voucher_batches where id = v.batch_id;

  if v.voided or not b.is_active then
    insert into public.voucher_attempts(role) values (v_role);
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_INACTIVE');
  end if;
  if v.uses_count >= b.max_uses then
    insert into public.voucher_attempts(role) values (v_role);
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_INVALID');      -- "invalid or already used"
  end if;
  if b.expires_on is not null
     and now() >= ((b.expires_on + 1)::timestamp at time zone 'Asia/Jakarta') then
    insert into public.voucher_attempts(role) values (v_role);
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_EXPIRED');
  end if;
  if o.total_amount < b.min_spend then
    insert into public.voucher_attempts(role) values (v_role);
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_MIN_SPEND', 'detail', b.min_spend::text);
  end if;

  v_disc := public._voucher_discount(b, o.total_amount);
  if v_disc <= 0 then
    return jsonb_build_object('ok', false, 'error', 'VOUCHER_NO_DISCOUNT');
  end if;

  update public.vouchers set uses_count = uses_count + 1 where id = v.id;
  update public.orders
     set voucher_id = v.id, discount_amount = v_disc, voucher_applied_at = now()
   where id = o.id returning * into o;
  insert into public.voucher_events(voucher_id, batch_id, order_id, action, amount, actor_role)
  values (v.id, v.batch_id, o.id, 'apply', v_disc, v_role);

  return jsonb_build_object('ok', true, 'order', public._order_json_v(o));
end $$;

create or replace function public.remove_voucher(p_token text, p_order_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; o public.orders; v public.vouchers; v_disc int;
begin
  v_role := public._auth(p_token, array['cashier','admin']);
  select * into o from public.orders where id = p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND' using errcode = 'P0001'; end if;
  perform public._require_active_event(o.event_id);
  if o.production_status = 'cancelled' then raise exception 'ORDER_CANCELLED' using errcode = 'P0001'; end if;
  if o.payment_status = 'paid' then raise exception 'VOUCHER_ORDER_PAID' using errcode = 'P0001'; end if;
  if o.voucher_id is null then
    return jsonb_build_object('changed', false, 'order', public._order_json_v(o));   -- double-tap safe
  end if;

  select * into v from public.vouchers where id = o.voucher_id for update;
  v_disc := o.discount_amount;
  update public.vouchers set uses_count = greatest(uses_count - 1, 0) where id = v.id;
  update public.orders set voucher_id = null, discount_amount = 0, voucher_applied_at = null
   where id = o.id returning * into o;
  insert into public.voucher_events(voucher_id, batch_id, order_id, action, amount, actor_role)
  values (v.id, v.batch_id, o.id, 'remove', v_disc, v_role);
  return jsonb_build_object('changed', true, 'order', public._order_json_v(o));
end $$;

-- ---------------------------------------------------------------------
-- REPLACED FUNCTIONS (original logic + voucher handling)
-- ---------------------------------------------------------------------

-- Pays the NET amount (total - discount).
create or replace function public.mark_order_paid(p_token text, p_order_id uuid) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; o public.orders;
begin
  v_role := public._auth(p_token, array['cashier','admin']);
  select * into o from public.orders where id = p_order_id for update;   -- row lock
  if not found then raise exception 'ORDER_NOT_FOUND' using errcode = 'P0001'; end if;
  perform public._require_active_event(o.event_id);
  if o.production_status = 'cancelled' then
    raise exception 'ORDER_CANCELLED' using errcode = 'P0001';
  end if;
  if o.payment_status = 'paid' then
    return jsonb_build_object('changed', false, 'order', public._order_json_v(o));
  end if;

  insert into public.payment_records(order_id, record_type, amount, recorded_by_role)
  values (o.id, 'payment', o.total_amount - o.discount_amount, v_role);
  update public.orders
     set payment_status = 'paid', paid_at = now(), paid_by_role = v_role
   where id = o.id returning * into o;
  return jsonb_build_object('changed', true, 'order', public._order_json_v(o));
end $$;

-- Reversal mirrors the net payment; the voucher stays applied.
create or replace function public.reverse_order_payment(
  p_token text, p_order_id uuid, p_note text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; o public.orders; v_note text := btrim(coalesce(p_note, ''));
begin
  v_role := public._auth(p_token, array['admin']);
  if char_length(v_note) < 3 or char_length(v_note) > 300 then
    raise exception 'NOTE_REQUIRED' using errcode = 'P0001';
  end if;
  select * into o from public.orders where id = p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND' using errcode = 'P0001'; end if;
  if o.payment_status <> 'paid' then
    raise exception 'ORDER_NOT_PAID' using errcode = 'P0001';
  end if;

  insert into public.payment_records(order_id, record_type, amount, recorded_by_role, note)
  values (o.id, 'reversal', o.total_amount - o.discount_amount, v_role, v_note);
  update public.orders
     set payment_status = 'unpaid', paid_at = null, paid_by_role = null
   where id = o.id returning * into o;
  return jsonb_build_object('changed', true, 'order', public._order_json_v(o));
end $$;

-- Cancelling an (unpaid) order RETURNS its voucher use.
create or replace function public.cancel_order(
  p_token text, p_order_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; o public.orders; v_reason text := btrim(coalesce(p_reason, ''));
        v public.vouchers; v_disc int;
begin
  v_role := public._auth(p_token, array['kitchen','cashier','admin']);
  if char_length(v_reason) < 3 or char_length(v_reason) > 200 then
    raise exception 'REASON_REQUIRED' using errcode = 'P0001';
  end if;

  select * into o from public.orders where id = p_order_id for update;
  if not found then raise exception 'ORDER_NOT_FOUND' using errcode = 'P0001'; end if;
  if o.production_status = 'cancelled' then
    return public._order_result(false, o);
  end if;
  if v_role <> 'admin' then
    perform public._require_active_event(o.event_id);
  end if;
  if o.payment_status = 'paid' then
    raise exception 'ORDER_PAID_REVERSE_FIRST' using errcode = 'P0001';
  end if;
  if (v_role = 'kitchen' and o.production_status not in ('waiting','processing'))
  or (v_role = 'cashier' and o.production_status not in ('waiting','processing','ready')) then
    raise exception 'FORBIDDEN' using errcode = 'P0001';
  end if;

  if o.voucher_id is not null then
    select * into v from public.vouchers where id = o.voucher_id for update;
    v_disc := o.discount_amount;
    update public.vouchers set uses_count = greatest(uses_count - 1, 0) where id = v.id;
    insert into public.voucher_events(voucher_id, batch_id, order_id, action, amount, actor_role, note)
    values (v.id, v.batch_id, o.id, 'release', v_disc, v_role, 'order cancelled');
  end if;

  update public.orders
     set production_status = 'cancelled', cancelled_at = now(),
         cancelled_by_role = v_role, cancel_reason = v_reason,
         voucher_id = null, discount_amount = 0, voucher_applied_at = null
   where id = o.id returning * into o;
  return public._order_result(true, o);
end $$;

create or replace function public.list_cashier_orders(
  p_token text, p_search text default null, p_filter text default 'all') returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v_q text := lower(btrim(coalesce(p_search, '')));
begin
  v_role := public._auth(p_token, array['cashier','admin']);
  if p_filter is null or p_filter not in ('all','unpaid','paid') then
    raise exception 'INVALID_REQUEST' using errcode = 'P0001';
  end if;
  return coalesce((
    select jsonb_agg(public._order_json_v(o) order by o.queue_seq desc)
      from (select o2.* from public.orders o2
              join public.events e on e.id = o2.event_id and e.status = 'active'
             where o2.production_status <> 'cancelled'
               and (p_filter = 'all' or o2.payment_status = p_filter)
               and (v_q = ''
                    or position(v_q in lower(o2.customer_name))  > 0
                    or position(v_q in lower(o2.customer_class)) > 0
                    or position(v_q in o2.queue_number) > 0
                    or (case when v_q ~ '^[0-9]{1,6}$' then o2.queue_seq = v_q::int else false end))
             order by o2.queue_seq desc
             limit 200) o), '[]'::jsonb);
end $$;

create or replace function public.list_event_orders(
  p_token text, p_event_id uuid default null, p_search text default null, p_filter text default 'all')
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v_ev uuid; v_q text := lower(btrim(coalesce(p_search, '')));
begin
  v_role := public._auth(p_token, array['admin']);
  if p_filter is null or p_filter not in ('all','unpaid','paid','cancelled') then
    raise exception 'INVALID_REQUEST' using errcode = 'P0001';
  end if;
  v_ev := public._resolve_event(p_event_id);
  return coalesce((
    select jsonb_agg(public._order_json_v(o) order by o.queue_seq desc)
      from (select o2.* from public.orders o2
             where o2.event_id = v_ev
               and (p_filter = 'all'
                    or (p_filter = 'cancelled' and o2.production_status = 'cancelled')
                    or (p_filter = 'paid'   and o2.production_status <> 'cancelled' and o2.payment_status = 'paid')
                    or (p_filter = 'unpaid' and o2.production_status <> 'cancelled' and o2.payment_status = 'unpaid'))
               and (v_q = ''
                    or position(v_q in lower(o2.customer_name))  > 0
                    or position(v_q in lower(o2.customer_class)) > 0
                    or position(v_q in o2.queue_number) > 0
                    or (case when v_q ~ '^[0-9]{1,6}$' then o2.queue_seq = v_q::int else false end))
             order by o2.queue_seq desc
             limit 500) o), '[]'::jsonb);
end $$;

-- Ticket holder (secret order id) also sees the discount and what to pay.
create or replace function public.get_ticket_status(p_order_id uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('queue_number', o.queue_number,
                            'payment_status', o.payment_status,
                            'production_status', o.production_status,
                            'total_amount', o.total_amount,
                            'discount_amount', o.discount_amount,
                            'amount_due', o.total_amount - o.discount_amount)
    from public.orders o where o.id = p_order_id;
$$;

-- Revenue figures are NET of vouchers; gross_revenue / discount_total are new keys.
create or replace function public._event_report(p_event_id uuid) returns jsonb
language plpgsql stable security definer set search_path = public, pg_temp as $$
declare
  ev public.events; t record; v_items_sold int; v_items_total bigint; v_ledger_live bigint;
  v_issues jsonb; v_products jsonb; v_cancelled jsonb; v_reconciled boolean;
begin
  select * into ev from public.events where id = p_event_id;
  if not found then raise exception 'EVENT_NOT_FOUND' using errcode = 'P0001'; end if;

  select
    count(*) filter (where production_status <> 'cancelled')                                   as active_orders,
    coalesce(sum(total_amount - discount_amount) filter (where production_status <> 'cancelled'), 0)             as active_revenue,
    coalesce(sum(total_amount) filter (where production_status <> 'cancelled'), 0)             as gross_revenue,
    coalesce(sum(discount_amount) filter (where production_status <> 'cancelled'), 0)          as discount_total,
    coalesce(sum(total_amount - discount_amount) filter (where production_status <> 'cancelled' and payment_status = 'paid'), 0)   as paid_total,
    coalesce(sum(total_amount - discount_amount) filter (where production_status <> 'cancelled' and payment_status = 'unpaid'), 0) as debt_total,
    count(*) filter (where production_status <> 'cancelled' and payment_status = 'paid')       as orders_paid,
    count(*) filter (where production_status <> 'cancelled' and payment_status = 'unpaid')     as orders_unpaid,
    count(*) filter (where production_status = 'cancelled')                                    as cancelled_orders,
    coalesce(sum(total_amount) filter (where production_status = 'cancelled'), 0)             as cancelled_value,
    count(*) filter (where production_status <> 'cancelled' and voucher_id is not null)        as voucher_orders
  into t from public.orders where event_id = p_event_id;

  select coalesce(sum(i.quantity), 0), coalesce(sum(i.subtotal), 0)
    into v_items_sold, v_items_total
    from public.order_items i join public.orders o on o.id = i.order_id
   where o.event_id = p_event_id and o.production_status <> 'cancelled';

  select coalesce(sum(case when pr.record_type = 'payment' then pr.amount else -pr.amount end), 0)
    into v_ledger_live
    from public.payment_records pr join public.orders o on o.id = pr.order_id
   where o.event_id = p_event_id and o.production_status <> 'cancelled';

  select jsonb_agg(to_jsonb(x) order by x.queue_number) into v_issues from (
    select q.queue_number, q.production_status, q.payment_status, q.total_amount, q.discount_amount, q.items_sum, q.ledger_net,
           case when q.items_sum <> q.total_amount then 'ITEMS_TOTAL_MISMATCH'
                else 'LEDGER_MISMATCH' end as issue
      from (select o.queue_number, o.queue_seq, o.production_status, o.payment_status, o.total_amount, o.discount_amount,
                   coalesce((select sum(subtotal) from public.order_items where order_id = o.id), 0) as items_sum,
                   coalesce((select sum(case when record_type = 'payment' then amount else -amount end)
                               from public.payment_records where order_id = o.id), 0) as ledger_net
              from public.orders o where o.event_id = p_event_id) q
     where q.items_sum <> q.total_amount
        or q.ledger_net <> case when q.payment_status = 'paid' then q.total_amount - q.discount_amount else 0 end
     order by q.queue_seq limit 50) x;

  select jsonb_agg(jsonb_build_object('product_name', p.name, 'quantity', p.qty, 'revenue', p.rev)
                   order by p.qty desc, p.name) into v_products
    from (select i.product_name_snapshot as name, sum(i.quantity)::int as qty, sum(i.subtotal)::bigint as rev
            from public.order_items i join public.orders o on o.id = i.order_id
           where o.event_id = p_event_id and o.production_status <> 'cancelled'
           group by i.product_name_snapshot) p;

  select jsonb_agg(jsonb_build_object(
           'queue_number', o.queue_number, 'customer_name', o.customer_name,
           'customer_class', o.customer_class, 'total_amount', o.total_amount,
           'cancel_reason', o.cancel_reason, 'cancelled_at', o.cancelled_at,
           'cancelled_by_role', o.cancelled_by_role) order by o.queue_seq) into v_cancelled
    from public.orders o where o.event_id = p_event_id and o.production_status = 'cancelled';

  v_reconciled := (t.active_revenue = t.paid_total + t.debt_total)
                  and v_issues is null
                  and v_items_total = t.gross_revenue
                  and v_ledger_live = t.paid_total;

  return jsonb_build_object(
    'event', jsonb_build_object('id', ev.id, 'name', ev.name, 'status', ev.status,
               'created_at', ev.created_at, 'ended_at', ev.ended_at,
               'orders_issued', ev.current_queue_seq),
    'totals', jsonb_build_object(
      'active_orders', t.active_orders, 'active_revenue', t.active_revenue,
      'gross_revenue', t.gross_revenue, 'discount_total', t.discount_total,
      'voucher_orders', t.voucher_orders,
      'paid_total', t.paid_total, 'debt_total', t.debt_total,
      'orders_paid', t.orders_paid, 'orders_unpaid', t.orders_unpaid,
      'cancelled_orders', t.cancelled_orders, 'cancelled_value', t.cancelled_value,
      'items_sold', v_items_sold),
    'products', coalesce(v_products, '[]'::jsonb),
    'cancelled', coalesce(v_cancelled, '[]'::jsonb),
    'reconciliation', jsonb_build_object(
      'reconciled', v_reconciled,
      'active_revenue', t.active_revenue,
      'gross_revenue', t.gross_revenue,
      'paid_plus_debt', t.paid_total + t.debt_total,
      'difference', t.active_revenue - (t.paid_total + t.debt_total),
      'items_total', v_items_total,
      'ledger_net_paid', v_ledger_live,
      'issues', coalesce(v_issues, '[]'::jsonb)));
end $$;

create or replace function public.get_event_full_report(p_token text, p_event_id uuid default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  v_role text; v_ev uuid; base jsonb;
  v_revenue bigint; v_paid bigint; v_orders int;
  v_modal bigint; v_reimb bigint; v_voided int; v_entries int;
  v_by_cat jsonb; v_by_hour jsonb; v_reasons jsonb; v_reversals jsonb; v_workers jsonb; v_vby jsonb;
  v_first timestamptz; v_last timestamptz; v_cash public.cash_counts;
begin
  v_role := public._auth(p_token, array['admin']);
  v_ev := public._resolve_event(p_event_id);
  base := public._event_report(v_ev);

  v_revenue := (base->'totals'->>'active_revenue')::bigint;
  v_paid    := (base->'totals'->>'paid_total')::bigint;
  v_orders  := (base->'totals'->>'active_orders')::int;

  select coalesce(sum(amount) filter (where not voided), 0),
         coalesce(sum(amount) filter (where not voided and reimbursed), 0),
         count(*) filter (where voided),
         count(*) filter (where not voided)
    into v_modal, v_reimb, v_voided, v_entries
    from public.expenses where event_id = v_ev;

  select jsonb_agg(jsonb_build_object('category', c.cat, 'items', c.items, 'revenue', c.rev)
                   order by c.rev desc, c.cat) into v_by_cat
    from (select coalesce(p.category, 'lainnya') as cat,
                 sum(i.quantity)::int as items, sum(i.subtotal)::bigint as rev
            from public.order_items i
            join public.orders o on o.id = i.order_id
            left join public.products p on p.id = i.product_id
           where o.event_id = v_ev and o.production_status <> 'cancelled'
           group by 1) c;

  select jsonb_agg(jsonb_build_object('hour', h.hr, 'orders', h.n, 'revenue', h.rev) order by h.hr) into v_by_hour
    from (select to_char(date_trunc('hour', o.created_at at time zone 'Asia/Jakarta'), 'YYYY-MM-DD HH24:00') as hr,
                 count(*)::int as n, sum(o.total_amount - o.discount_amount)::bigint as rev
            from public.orders o
           where o.event_id = v_ev and o.production_status <> 'cancelled'
           group by 1) h;

  select jsonb_agg(jsonb_build_object('reason', r.reason, 'count', r.n) order by r.n desc, r.reason) into v_reasons
    from (select o.cancel_reason as reason, count(*)::int as n
            from public.orders o
           where o.event_id = v_ev and o.production_status = 'cancelled'
           group by 1) r;

  select jsonb_agg(jsonb_build_object('queue_number', o.queue_number, 'amount', pr.amount,
                                      'note', pr.note, 'recorded_by_role', pr.recorded_by_role,
                                      'created_at', pr.created_at) order by pr.created_at)
    into v_reversals
    from public.payment_records pr join public.orders o on o.id = pr.order_id
   where o.event_id = v_ev and pr.record_type = 'reversal';

  select jsonb_agg(jsonb_build_object('worker_name', w.worker, 'total', w.total,
                                      'reimbursed', w.reimb, 'remaining', w.total - w.reimb)
                   order by w.worker) into v_workers
    from (select e.worker_name as worker, sum(e.amount)::bigint as total,
                 coalesce(sum(e.amount) filter (where e.reimbursed), 0)::bigint as reimb
            from public.expenses e
           where e.event_id = v_ev and not e.voided
           group by e.worker_name) w;

  select jsonb_agg(jsonb_build_object('label', x.label, 'orders', x.n, 'discount', x.d) order by x.label) into v_vby
    from (select b.label, count(*)::int as n, sum(o.discount_amount)::bigint as d
            from public.orders o
            join public.vouchers v on v.id = o.voucher_id
            join public.voucher_batches b on b.id = v.batch_id
           where o.event_id = v_ev and o.production_status <> 'cancelled'
           group by b.id, b.label) x;

  select min(created_at), max(created_at) into v_first, v_last
    from public.orders where event_id = v_ev and production_status <> 'cancelled';

  select * into v_cash from public.cash_counts where event_id = v_ev;

  return base || jsonb_build_object(
    'by_category', coalesce(v_by_cat, '[]'::jsonb),
    'by_hour', coalesce(v_by_hour, '[]'::jsonb),
    'cancel_reasons', coalesce(v_reasons, '[]'::jsonb),
    'reversals', coalesce(v_reversals, '[]'::jsonb),
    'vouchers', jsonb_build_object(
        'discount_total', (base->'totals'->>'discount_total')::bigint,
        'orders', (base->'totals'->>'voucher_orders')::int,
        'by_batch', coalesce(v_vby, '[]'::jsonb)),
    'expenses', jsonb_build_object(
        'total_modal', v_modal, 'reimbursed_total', v_reimb, 'remaining_total', v_modal - v_reimb,
        'voided_count', v_voided, 'entries_count', v_entries,
        'by_worker', coalesce(v_workers, '[]'::jsonb)),
    'profit', jsonb_build_object(
        'net', v_paid - v_modal,
        'margin_pct', case when v_paid > 0 then round((v_paid - v_modal)::numeric * 100 / v_paid) else null end,
        'paid_pct', case when v_revenue > 0 then round(v_paid::numeric * 100 / v_revenue) else null end,
        'avg_order', case when v_orders > 0 then round(v_revenue::numeric / v_orders) else 0 end),
    'period', jsonb_build_object('first_order_at', v_first, 'last_order_at', v_last),
    'cash', case when v_cash.event_id is null then null else jsonb_build_object(
        'counted_amount', v_cash.counted_amount, 'system_amount', v_paid,
        'difference', v_cash.counted_amount - v_paid,
        'note', v_cash.note, 'counted_at', v_cash.counted_at) end
  );
end $$;

-- ---------------------------------------------------------------------
-- PRIVILEGES
-- ---------------------------------------------------------------------
revoke execute on function
  public._voucher_code_key(text), public._gen_voucher_key(),
  public._voucher_status(public.vouchers, public.voucher_batches),
  public._voucher_discount(public.voucher_batches, integer),
  public._order_json_v(public.orders),
  public._voucher_json(public.vouchers, public.voucher_batches),
  public._voucher_batch_json(public.voucher_batches)
from public, anon, authenticated;

revoke execute on function
  public.admin_generate_vouchers(text, text, integer, text, integer, integer, integer, integer, date),
  public.admin_list_voucher_batches(text),
  public.admin_list_vouchers(text, uuid, text, text),
  public.admin_list_voucher_usage(text, uuid),
  public.admin_set_voucher_voided(text, uuid, boolean, text),
  public.admin_set_batch_active(text, uuid, boolean),
  public.apply_voucher(text, uuid, text),
  public.remove_voucher(text, uuid)
from public, anon, authenticated;

grant execute on function
  public.admin_generate_vouchers(text, text, integer, text, integer, integer, integer, integer, date),
  public.admin_list_voucher_batches(text),
  public.admin_list_vouchers(text, uuid, text, text),
  public.admin_list_voucher_usage(text, uuid),
  public.admin_set_voucher_voided(text, uuid, boolean, text),
  public.admin_set_batch_active(text, uuid, boolean),
  public.apply_voucher(text, uuid, text),
  public.remove_voucher(text, uuid),
  public.mark_order_paid(text, uuid),
  public.reverse_order_payment(text, uuid, text),
  public.cancel_order(text, uuid, text),
  public.list_cashier_orders(text, text, text),
  public.list_event_orders(text, uuid, text, text),
  public.get_ticket_status(uuid),
  public.get_event_full_report(text, uuid)
to anon, authenticated;
