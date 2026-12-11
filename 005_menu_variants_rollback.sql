-- =====================================================================
-- KWh Queue & POS  —  ROLLBACK of Migration 005
-- Restores the 001/002 versions of the changed functions and removes
-- everything 005 added. BACK UP FIRST. Run in the Supabase SQL Editor.
--
-- WARNING: this DELETES order notes and the variant details stored on
-- order lines, and un-archives archived products (they become visible again).
-- Order lines keep their names, e.g. "Pop Ice (Strawberry)", and all money
-- figures stay correct. The guard below stops the rollback when such data
-- exists; delete the guard block only if you accept that loss.
-- =====================================================================

do $$
begin
  if exists (select 1 from public.order_items where variant_id is not null)
     or exists (select 1 from public.orders where customer_note is not null) then
    raise exception 'ROLLBACK_WOULD_LOSE_DATA: orders with variants or notes exist. Remove this guard block only if you accept losing that detail.';
  end if;
end $$;

-- 1. new functions
drop function if exists public.get_storefront();
drop function if exists public.admin_list_menu(text);
drop function if exists public.admin_archive_product(text, uuid, boolean);
drop function if exists public.admin_save_variant(text, uuid, uuid, text, boolean);
drop function if exists public.admin_archive_variant(text, uuid, boolean);
drop function if exists public.set_variant_availability(text, uuid, boolean);
drop function if exists public.admin_set_active_categories(text, text[]);
drop function if exists public.create_customer_order(text, text, text, jsonb, text);

-- 2. restore the previous versions of changed functions (copied from 001 / 002)

create or replace function public._orders_protect() returns trigger
language plpgsql as $$
begin
  if new.id              is distinct from old.id
  or new.event_id        is distinct from old.event_id
  or new.queue_number    is distinct from old.queue_number
  or new.queue_seq       is distinct from old.queue_seq
  or new.customer_name   is distinct from old.customer_name
  or new.customer_class  is distinct from old.customer_class
  or new.total_amount    is distinct from old.total_amount
  or new.idempotency_key is distinct from old.idempotency_key
  or new.created_at      is distinct from old.created_at then
    raise exception 'IMMUTABLE_RECORD' using errcode = 'P0001';
  end if;
  return new;
end $$;

create or replace function public._order_json(o public.orders) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'id', o.id, 'event_id', o.event_id,
    'queue_number', o.queue_number, 'queue_seq', o.queue_seq,
    'customer_name', o.customer_name, 'customer_class', o.customer_class,
    'order_type', o.order_type, 'total_amount', o.total_amount,
    'payment_status', o.payment_status, 'production_status', o.production_status,
    'created_at', o.created_at, 'paid_at', o.paid_at, 'paid_by_role', o.paid_by_role,
    'cancelled_at', o.cancelled_at, 'cancelled_by_role', o.cancelled_by_role,
    'cancel_reason', o.cancel_reason,
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'product_name', i.product_name_snapshot, 'unit_price', i.unit_price_snapshot,
               'quantity', i.quantity, 'subtotal', i.subtotal)
             order by i.product_name_snapshot)
        from public.order_items i where i.order_id = o.id), '[]'::jsonb));
$$;

create or replace function public.get_menu() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(jsonb_build_object(
           'id', p.id, 'name', p.name, 'category', p.category,
           'price', p.price, 'available', p.available)
         order by case p.category when 'makanan' then 1 when 'minuman' then 2
                                  when 'snack' then 3 else 4 end, p.name), '[]'::jsonb)
    from public.products p;
$$;

create or replace function public.get_active_event() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', e.id, 'name', e.name, 'status', e.status,
                            'accepting_orders', e.accepting_orders)
    from public.events e where e.status = 'active';
$$;

create or replace function public.create_customer_order(
  p_idempotency_key text, p_customer_name text, p_customer_class text, p_items jsonb)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  v_key   text := btrim(coalesce(p_idempotency_key, ''));
  v_name  text := btrim(coalesce(p_customer_name, ''));
  v_class text := btrim(coalesce(p_customer_class, ''));
  v_event public.events;
  v_order public.orders;
  v_seq   int;
  v_total bigint := 0;
  v_cnt   int := 0;
  v_expected int;
  v_ip    text;
  v_hash  text;
  e jsonb;
  r record;
begin
  if char_length(v_key) < 8 or char_length(v_key) > 100 then
    raise exception 'INVALID_REQUEST' using errcode = 'P0001';
  end if;

  -- Idempotency: same key => original order (replays never count against limits).
  select * into v_order from public.orders where idempotency_key = v_key;
  if found then
    return jsonb_build_object('replayed', true,
      'event_name', (select name from public.events where id = v_order.event_id),
      'order', public._customer_view(v_order));
  end if;

  if char_length(v_name) < 1 or char_length(v_name) > 60 then
    raise exception 'INVALID_CUSTOMER_NAME' using errcode = 'P0001';
  end if;
  if char_length(v_class) < 1 or char_length(v_class) > 20 then
    raise exception 'INVALID_CUSTOMER_CLASS' using errcode = 'P0001';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_CART' using errcode = 'P0001';
  end if;
  if jsonb_array_length(p_items) > 50 then
    raise exception 'INVALID_ITEMS' using errcode = 'P0001';
  end if;
  for e in select x from jsonb_array_elements(p_items) x loop
    if jsonb_typeof(e) <> 'object' then
      raise exception 'INVALID_ITEMS' using errcode = 'P0001';
    end if;
    if coalesce(e->>'product_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'INVALID_ITEMS' using errcode = 'P0001';
    end if;
    if coalesce(e->>'quantity', '') !~ '^[0-9]{1,3}$' then
      raise exception 'INVALID_QUANTITY' using errcode = 'P0001';
    end if;
    if (e->>'quantity')::int < 1 or (e->>'quantity')::int > 99 then
      raise exception 'INVALID_QUANTITY' using errcode = 'P0001';
    end if;
  end loop;

  select * into v_event from public.events where status = 'active' for update;
  if not found then
    raise exception 'NO_ACTIVE_EVENT' using errcode = 'P0001';
  end if;

  select * into v_order from public.orders where idempotency_key = v_key;
  if found then
    return jsonb_build_object('replayed', true, 'event_name', v_event.name,
                              'order', public._customer_view(v_order));
  end if;

  if not v_event.accepting_orders then
    raise exception 'ORDERS_PAUSED' using errcode = 'P0001';
  end if;

  -- Open-order cap per identical name + class.
  if (select count(*) from public.orders o
       where o.event_id = v_event.id
         and lower(o.customer_name) = lower(v_name)
         and lower(o.customer_class) = lower(v_class)
         and o.payment_status = 'unpaid'
         and o.production_status not in ('cancelled', 'completed')) >= 8 then
    raise exception 'TOO_MANY_OPEN_ORDERS' using errcode = 'P0001';
  end if;

  -- Rate limit per network address.
  v_ip := public._client_ip();
  if v_ip is not null then
    v_hash := encode(digest(v_ip, 'sha256'), 'hex');
    delete from public.order_rate_limits where created_at < now() - interval '1 hour';
    if (select count(*) from public.order_rate_limits
         where ip_hash = v_hash and created_at > now() - interval '2 minutes') >= 30
    or (select count(*) from public.order_rate_limits
         where ip_hash = v_hash) >= 200 then
      raise exception 'RATE_LIMITED' using errcode = 'P0001';
    end if;
    insert into public.order_rate_limits(ip_hash) values (v_hash);
  end if;

  select count(*) into v_expected from (
    select 1 from jsonb_array_elements(p_items) x group by (x->>'product_id')::uuid) s;

  for r in
    select p.id, p.name, p.price, p.available, a.qty
      from (select (x->>'product_id')::uuid as pid, sum((x->>'quantity')::int) as qty
              from jsonb_array_elements(p_items) x group by 1) a
      join public.products p on p.id = a.pid
       for share of p
  loop
    v_cnt := v_cnt + 1;
    if not r.available then
      raise exception 'PRODUCT_UNAVAILABLE' using errcode = 'P0001', detail = r.name;
    end if;
    if r.qty > 99 then
      raise exception 'INVALID_QUANTITY' using errcode = 'P0001';
    end if;
    v_total := v_total + r.qty::bigint * r.price;
  end loop;
  if v_cnt <> v_expected then
    raise exception 'PRODUCT_NOT_FOUND' using errcode = 'P0001';
  end if;
  if v_total > 2000000000 then
    raise exception 'INVALID_ITEMS' using errcode = 'P0001';
  end if;

  update public.events set current_queue_seq = current_queue_seq + 1
   where id = v_event.id returning current_queue_seq into v_seq;

  insert into public.orders(event_id, idempotency_key, queue_number, queue_seq,
                            customer_name, customer_class, total_amount)
  values (v_event.id, v_key, lpad(v_seq::text, 3, '0'), v_seq, v_name, v_class, v_total::int)
  returning * into v_order;

  insert into public.order_items(order_id, product_id, product_name_snapshot,
                                 unit_price_snapshot, quantity, subtotal)
  select v_order.id, p.id, p.name, p.price, a.qty, a.qty * p.price
    from (select (x->>'product_id')::uuid as pid, sum((x->>'quantity')::int)::int as qty
            from jsonb_array_elements(p_items) x group by 1) a
    join public.products p on p.id = a.pid;

  return jsonb_build_object('replayed', false, 'event_name', v_event.name,
                            'order', public._customer_view(v_order));
end $$;

revoke execute on function public.create_customer_order(text, text, text, jsonb)
  from public, anon, authenticated;
grant execute on function public.create_customer_order(text, text, text, jsonb)
  to anon, authenticated;

-- 3. remove what 005 added
alter table public.order_items
  drop column if exists variant_id,
  drop column if exists variant_name_snapshot;
alter table public.orders      drop column if exists customer_note;
alter table public.events      drop column if exists active_categories;
alter table public.products    drop column if exists archived_at;
drop table if exists public.product_variants;

notify pgrst, 'reload schema';
