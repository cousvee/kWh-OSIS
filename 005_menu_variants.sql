-- =====================================================================
-- KWh Queue & POS  —  Migration 005  (menu variants, notes, categories, archive)
-- Run ONCE in the Supabase SQL Editor, AFTER 001-004. BACK UP FIRST.
--
--   * Variants (e.g. Pop Ice: Strawberry / Chocolate)   -> product_variants
--       - the price never depends on the variant
--       - each chosen variant becomes its OWN order line, named
--         "Pop Ice (Strawberry)", so kitchen, cashier, ticket and the
--         reports show it with no other change
--   * Order note (catatan)                              -> orders.customer_note
--   * Active categories per event                       -> events.active_categories
--   * Archive instead of delete (restorable)            -> products.archived_at
--   * Max 50 per item (all its variants together)       -> create_customer_order
--   * One-call storefront for the customer page         -> get_storefront()
--
-- Safe defaults everywhere: old orders, old products and the old frontend
-- keep working (the new order function still accepts the old 4-argument call).
-- Undo with 005_menu_variants_rollback.sql.
-- =====================================================================

-- ---------------------------------------------------------------------
-- TABLES / COLUMNS
-- ---------------------------------------------------------------------
alter table public.products
  add column archived_at timestamptz;

create table public.product_variants (
  id          uuid primary key default gen_random_uuid(),
  product_id  uuid not null references public.products(id),
  name        text not null check (char_length(btrim(name)) between 1 and 40),
  available   boolean not null default true,
  archived_at timestamptz,
  created_at  timestamptz not null default now(),
  updated_at  timestamptz not null default now()
);
create unique index product_variants_name_uq
  on public.product_variants (product_id, lower(btrim(name))) where archived_at is null;
create index product_variants_product_idx on public.product_variants (product_id);
alter table public.product_variants enable row level security;
revoke all on public.product_variants from anon, authenticated;
create trigger product_variants_no_delete before delete on public.product_variants
  for each row execute function public._block_mutation();

alter table public.order_items
  add column variant_id            uuid references public.product_variants(id),
  add column variant_name_snapshot text;

alter table public.orders
  add column customer_note text;
alter table public.orders
  add constraint orders_note_len
  check (customer_note is null or char_length(customer_note) between 1 and 200);

alter table public.events
  add column active_categories text[] not null
    default array['makanan','minuman','snack','lainnya']::text[];
alter table public.events
  add constraint events_active_categories_ok
  check (cardinality(active_categories) >= 1
         and active_categories <@ array['makanan','minuman','snack','lainnya']::text[]);

-- The note is part of the order's identity: it can never change afterwards.
create or replace function public._orders_protect() returns trigger
language plpgsql as $$
begin
  if new.id              is distinct from old.id
  or new.event_id        is distinct from old.event_id
  or new.queue_number    is distinct from old.queue_number
  or new.queue_seq       is distinct from old.queue_seq
  or new.customer_name   is distinct from old.customer_name
  or new.customer_class  is distinct from old.customer_class
  or new.customer_note   is distinct from old.customer_note
  or new.total_amount    is distinct from old.total_amount
  or new.idempotency_key is distinct from old.idempotency_key
  or new.created_at      is distinct from old.created_at then
    raise exception 'IMMUTABLE_RECORD' using errcode = 'P0001';
  end if;
  return new;
end $$;

-- ---------------------------------------------------------------------
-- ORDER JSON: adds customer_note (kitchen, cashier, ticket and admin all
-- build on this) and variant_name per item.
-- ---------------------------------------------------------------------
create or replace function public._order_json(o public.orders) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object(
    'id', o.id, 'event_id', o.event_id,
    'queue_number', o.queue_number, 'queue_seq', o.queue_seq,
    'customer_name', o.customer_name, 'customer_class', o.customer_class,
    'customer_note', o.customer_note,
    'order_type', o.order_type, 'total_amount', o.total_amount,
    'payment_status', o.payment_status, 'production_status', o.production_status,
    'created_at', o.created_at, 'paid_at', o.paid_at, 'paid_by_role', o.paid_by_role,
    'cancelled_at', o.cancelled_at, 'cancelled_by_role', o.cancelled_by_role,
    'cancel_reason', o.cancel_reason,
    'items', coalesce((
      select jsonb_agg(jsonb_build_object(
               'product_name', i.product_name_snapshot, 'unit_price', i.unit_price_snapshot,
               'quantity', i.quantity, 'subtotal', i.subtotal,
               'variant_name', i.variant_name_snapshot)
             order by i.product_name_snapshot)
        from public.order_items i where i.order_id = o.id), '[]'::jsonb));
$$;

-- ---------------------------------------------------------------------
-- PUBLIC READS
-- ---------------------------------------------------------------------
create or replace function public.get_active_event() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('id', e.id, 'name', e.name, 'status', e.status,
                            'accepting_orders', e.accepting_orders,
                            'active_categories', to_jsonb(e.active_categories))
    from public.events e where e.status = 'active';
$$;

-- Customer menu: no archived items, only categories active for the current
-- event. A product with variants is "available" only while at least one of
-- its variants is available. Each product carries its variants.
create or replace function public.get_menu() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select coalesce(jsonb_agg(m.j order by m.cat_ord, m.name), '[]'::jsonb)
    from (
      select p.name,
             case p.category when 'makanan' then 1 when 'minuman' then 2
                             when 'snack' then 3 else 4 end as cat_ord,
             jsonb_build_object(
               'id', p.id, 'name', p.name, 'category', p.category, 'price', p.price,
               'available', p.available and (
                   not exists (select 1 from public.product_variants v
                                where v.product_id = p.id and v.archived_at is null)
                   or exists (select 1 from public.product_variants v
                               where v.product_id = p.id and v.archived_at is null
                                 and v.available)),
               'variants', coalesce((
                   select jsonb_agg(jsonb_build_object(
                            'id', v.id, 'name', v.name, 'available', v.available)
                          order by v.name)
                     from public.product_variants v
                    where v.product_id = p.id and v.archived_at is null), '[]'::jsonb)
             ) as j
        from public.products p
       where p.archived_at is null
         and p.category = any (coalesce(
               (select e.active_categories from public.events e where e.status = 'active'),
               array['makanan','minuman','snack','lainnya']::text[]))
    ) m;
$$;

-- One round trip for the customer page: event + menu.
create or replace function public.get_storefront() returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('event', public.get_active_event(), 'menu', public.get_menu());
$$;

-- ---------------------------------------------------------------------
-- CUSTOMER ORDER CREATION
-- Same as 002 plus: variants, note, max 50 per item (variants together),
-- archived / inactive-category checks.  New error codes: INVALID_NOTE,
-- CATEGORY_CLOSED, VARIANT_REQUIRED.  The old 4-argument function is
-- replaced by one with an optional 5th argument (p_note), so an old
-- frontend that sends 4 arguments keeps working.
-- ---------------------------------------------------------------------
drop function if exists public.create_customer_order(text, text, text, jsonb);

create or replace function public.create_customer_order(
  p_idempotency_key text, p_customer_name text, p_customer_class text, p_items jsonb,
  p_note text default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  v_key   text := btrim(coalesce(p_idempotency_key, ''));
  v_name  text := btrim(coalesce(p_customer_name, ''));
  v_class text := btrim(coalesce(p_customer_class, ''));
  v_note  text := nullif(btrim(regexp_replace(coalesce(p_note, ''), '[[:cntrl:]]+', ' ', 'g')), '');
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
  if v_note is not null and char_length(v_note) > 200 then
    raise exception 'INVALID_NOTE' using errcode = 'P0001';
  end if;
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then
    raise exception 'EMPTY_CART' using errcode = 'P0001';
  end if;
  if jsonb_array_length(p_items) > 100 then
    raise exception 'INVALID_ITEMS' using errcode = 'P0001';
  end if;
  for e in select x from jsonb_array_elements(p_items) x loop
    if jsonb_typeof(e) <> 'object' then
      raise exception 'INVALID_ITEMS' using errcode = 'P0001';
    end if;
    if coalesce(e->>'product_id', '') !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'INVALID_ITEMS' using errcode = 'P0001';
    end if;
    if e->>'variant_id' is not null
       and e->>'variant_id' !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
      raise exception 'INVALID_ITEMS' using errcode = 'P0001';
    end if;
    if coalesce(e->>'quantity', '') !~ '^[0-9]{1,3}$' then
      raise exception 'INVALID_QUANTITY' using errcode = 'P0001';
    end if;
    if (e->>'quantity')::int < 1 or (e->>'quantity')::int > 50 then
      raise exception 'INVALID_QUANTITY' using errcode = 'P0001';
    end if;
  end loop;

  -- Max 50 per item, all of its variants together.
  if exists (select 1 from jsonb_array_elements(p_items) x
              group by (x->>'product_id')::uuid
             having sum((x->>'quantity')::int) > 50) then
    raise exception 'INVALID_QUANTITY' using errcode = 'P0001';
  end if;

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

  -- One row per (product, variant) pair.
  select count(*) into v_expected from (
    select 1 from jsonb_array_elements(p_items) x
     group by (x->>'product_id')::uuid, nullif(x->>'variant_id', '')::uuid) s;

  for r in
    select p.id as pid, p.name as pname, p.price, p.available as p_available,
           p.archived_at as p_archived, p.category,
           a.vid, a.qty,
           v.id as v_id, v.name as vname, v.available as v_available,
           v.archived_at as v_archived, v.product_id as v_product
      from (select (x->>'product_id')::uuid as pid,
                   nullif(x->>'variant_id', '')::uuid as vid,
                   sum((x->>'quantity')::int)::int as qty
              from jsonb_array_elements(p_items) x group by 1, 2) a
      join public.products p on p.id = a.pid
      left join public.product_variants v on v.id = a.vid
     order by p.id, a.vid
       for share of p
  loop
    v_cnt := v_cnt + 1;
    if r.p_archived is not null then
      raise exception 'PRODUCT_NOT_FOUND' using errcode = 'P0001';
    end if;
    if not (r.category = any (v_event.active_categories)) then
      raise exception 'CATEGORY_CLOSED' using errcode = 'P0001', detail = r.pname;
    end if;
    if not r.p_available then
      raise exception 'PRODUCT_UNAVAILABLE' using errcode = 'P0001', detail = r.pname;
    end if;
    if r.vid is not null then
      if r.v_id is null or r.v_product is distinct from r.pid or r.v_archived is not null then
        raise exception 'PRODUCT_NOT_FOUND' using errcode = 'P0001';
      end if;
      if not r.v_available then
        raise exception 'PRODUCT_UNAVAILABLE' using errcode = 'P0001',
          detail = r.pname || ' (' || r.vname || ')';
      end if;
    elsif exists (select 1 from public.product_variants v2
                   where v2.product_id = r.pid and v2.archived_at is null) then
      raise exception 'VARIANT_REQUIRED' using errcode = 'P0001', detail = r.pname;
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
                            customer_name, customer_class, customer_note, total_amount)
  values (v_event.id, v_key, lpad(v_seq::text, 3, '0'), v_seq, v_name, v_class, v_note, v_total::int)
  returning * into v_order;

  insert into public.order_items(order_id, product_id, variant_id, product_name_snapshot,
                                 variant_name_snapshot, unit_price_snapshot, quantity, subtotal)
  select v_order.id, p.id, v.id,
         case when v.id is null then p.name else p.name || ' (' || v.name || ')' end,
         v.name, p.price, a.qty, a.qty * p.price
    from (select (x->>'product_id')::uuid as pid,
                 nullif(x->>'variant_id', '')::uuid as vid,
                 sum((x->>'quantity')::int)::int as qty
            from jsonb_array_elements(p_items) x group by 1, 2) a
    join public.products p on p.id = a.pid
    left join public.product_variants v on v.id = a.vid;

  return jsonb_build_object('replayed', false, 'event_name', v_event.name,
                            'order', public._customer_view(v_order));
end $$;

-- ---------------------------------------------------------------------
-- ADMIN: full menu (including archived items and variants)
-- ---------------------------------------------------------------------
create or replace function public.admin_list_menu(p_token text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text;
begin
  v_role := public._auth(p_token, array['admin']);
  return coalesce((
    select jsonb_agg(jsonb_build_object(
             'id', p.id, 'name', p.name, 'category', p.category, 'price', p.price,
             'available', p.available, 'archived', p.archived_at is not null,
             'variants', coalesce((
                select jsonb_agg(jsonb_build_object(
                         'id', v.id, 'name', v.name, 'available', v.available,
                         'archived', v.archived_at is not null)
                       order by (v.archived_at is not null), v.name)
                  from public.product_variants v where v.product_id = p.id), '[]'::jsonb))
           order by (p.archived_at is not null),
                    case p.category when 'makanan' then 1 when 'minuman' then 2
                                    when 'snack' then 3 else 4 end,
                    p.name)
      from public.products p), '[]'::jsonb);
end $$;

-- Archive (hide everywhere, history stays correct) or restore a product.
create or replace function public.admin_archive_product(
  p_token text, p_product_id uuid, p_archived boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; p public.products;
begin
  v_role := public._auth(p_token, array['admin']);
  if p_product_id is null or p_archived is null then
    raise exception 'INVALID_REQUEST' using errcode = 'P0001';
  end if;
  update public.products
     set archived_at = case when p_archived then coalesce(archived_at, now()) else null end,
         updated_at = now()
   where id = p_product_id returning * into p;
  if not found then raise exception 'PRODUCT_NOT_FOUND' using errcode = 'P0001'; end if;
  return jsonb_build_object('id', p.id, 'name', p.name, 'category', p.category,
                            'price', p.price, 'available', p.available,
                            'archived', p.archived_at is not null);
end $$;

-- Create or rename a variant (p_variant_id null = create).
create or replace function public.admin_save_variant(
  p_token text, p_product_id uuid, p_variant_id uuid, p_name text, p_available boolean)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v_name text := btrim(coalesce(p_name, '')); v public.product_variants;
begin
  v_role := public._auth(p_token, array['admin']);
  if char_length(v_name) < 1 or char_length(v_name) > 40 or p_available is null then
    raise exception 'INVALID_VARIANT' using errcode = 'P0001';
  end if;
  begin
    if p_variant_id is null then
      if p_product_id is null
         or not exists (select 1 from public.products where id = p_product_id) then
        raise exception 'PRODUCT_NOT_FOUND' using errcode = 'P0001';
      end if;
      if (select count(*) from public.product_variants
           where product_id = p_product_id and archived_at is null) >= 30 then
        raise exception 'TOO_MANY_VARIANTS' using errcode = 'P0001';
      end if;
      insert into public.product_variants(product_id, name, available)
      values (p_product_id, v_name, p_available) returning * into v;
    else
      update public.product_variants
         set name = v_name, available = p_available, updated_at = now()
       where id = p_variant_id and archived_at is null returning * into v;
      if not found then raise exception 'VARIANT_NOT_FOUND' using errcode = 'P0001'; end if;
    end if;
  exception when unique_violation then
    raise exception 'DUPLICATE_VARIANT' using errcode = 'P0001';
  end;
  return jsonb_build_object('id', v.id, 'product_id', v.product_id, 'name', v.name,
                            'available', v.available, 'archived', v.archived_at is not null);
end $$;

create or replace function public.admin_archive_variant(
  p_token text, p_variant_id uuid, p_archived boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v public.product_variants;
begin
  v_role := public._auth(p_token, array['admin']);
  if p_variant_id is null or p_archived is null then
    raise exception 'INVALID_REQUEST' using errcode = 'P0001';
  end if;
  begin
    update public.product_variants
       set archived_at = case when p_archived then coalesce(archived_at, now()) else null end,
           updated_at = now()
     where id = p_variant_id returning * into v;
  exception when unique_violation then
    raise exception 'DUPLICATE_VARIANT' using errcode = 'P0001';
  end;
  if not found then raise exception 'VARIANT_NOT_FOUND' using errcode = 'P0001'; end if;
  return jsonb_build_object('id', v.id, 'product_id', v.product_id, 'name', v.name,
                            'available', v.available, 'archived', v.archived_at is not null);
end $$;

-- Kitchen (and admin) can flip one variant HABIS / ADA.
create or replace function public.set_variant_availability(
  p_token text, p_variant_id uuid, p_available boolean) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v public.product_variants;
begin
  v_role := public._auth(p_token, array['kitchen','admin']);
  if p_variant_id is null or p_available is null then
    raise exception 'INVALID_REQUEST' using errcode = 'P0001';
  end if;
  update public.product_variants set available = p_available, updated_at = now()
   where id = p_variant_id and archived_at is null returning * into v;
  if not found then raise exception 'VARIANT_NOT_FOUND' using errcode = 'P0001'; end if;
  return jsonb_build_object('id', v.id, 'product_id', v.product_id, 'name', v.name,
                            'available', v.available);
end $$;

-- ---------------------------------------------------------------------
-- ADMIN: which categories the current event offers
-- ---------------------------------------------------------------------
create or replace function public.admin_set_active_categories(
  p_token text, p_categories text[]) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; v_cats text[];
begin
  v_role := public._auth(p_token, array['admin']);
  if p_categories is null then
    raise exception 'INVALID_CATEGORIES' using errcode = 'P0001';
  end if;
  select coalesce(array_agg(c order by c), array[]::text[]) into v_cats
    from (select distinct c from unnest(p_categories) c) s;
  if cardinality(v_cats) < 1
     or not (v_cats <@ array['makanan','minuman','snack','lainnya']::text[]) then
    raise exception 'INVALID_CATEGORIES' using errcode = 'P0001';
  end if;
  update public.events set active_categories = v_cats where status = 'active';
  if not found then raise exception 'NO_ACTIVE_EVENT' using errcode = 'P0001'; end if;
  return public.get_active_event();
end $$;

-- ---------------------------------------------------------------------
-- PRIVILEGES
-- ---------------------------------------------------------------------
revoke execute on function
  public.get_storefront(),
  public.create_customer_order(text, text, text, jsonb, text),
  public.admin_list_menu(text),
  public.admin_archive_product(text, uuid, boolean),
  public.admin_save_variant(text, uuid, uuid, text, boolean),
  public.admin_archive_variant(text, uuid, boolean),
  public.set_variant_availability(text, uuid, boolean),
  public.admin_set_active_categories(text, text[])
from public, anon, authenticated;

grant execute on function
  public.get_storefront(),
  public.create_customer_order(text, text, text, jsonb, text),
  public.admin_list_menu(text),
  public.admin_archive_product(text, uuid, boolean),
  public.admin_save_variant(text, uuid, uuid, text, boolean),
  public.admin_archive_variant(text, uuid, boolean),
  public.set_variant_availability(text, uuid, boolean),
  public.admin_set_active_categories(text, text[])
to anon, authenticated;

notify pgrst, 'reload schema';
