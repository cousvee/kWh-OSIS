-- =====================================================================
-- 004_vouchers_rollback.sql  —  removes EVERYTHING added by 004_vouchers.sql
-- and restores the original versions of the 8 replaced functions
-- (copied verbatim from 001, 002, 003_admin).
--
-- SAFE ONLY WHILE NO VOUCHER IS ATTACHED TO ANY ORDER. If orders carry a
-- discount, payments were recorded NET and dropping the discount columns
-- would make the books mismatch. The guard below stops the script in that case.
-- To roll back anyway: first cancel/remove vouchers from those orders.
-- BACK UP FIRST.
-- =====================================================================
begin;

do $$
begin
  if exists (select 1 from public.orders where voucher_id is not null or discount_amount > 0) then
    raise exception 'ROLLBACK_BLOCKED: some orders still have a voucher/discount. Remove them first.';
  end if;
end $$;

drop trigger if exists orders_discount_guard on public.orders;
drop function if exists public._orders_discount_guard();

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
    return public._order_result(false, o);              -- already paid: do nothing
  end if;

  insert into public.payment_records(order_id, record_type, amount, recorded_by_role)
  values (o.id, 'payment', o.total_amount, v_role);
  update public.orders
     set payment_status = 'paid', paid_at = now(), paid_by_role = v_role
   where id = o.id returning * into o;
  return public._order_result(true, o);
end $$;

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
  values (o.id, 'reversal', o.total_amount, v_role, v_note);
  update public.orders
     set payment_status = 'unpaid', paid_at = null, paid_by_role = null
   where id = o.id returning * into o;
  return public._order_result(true, o);
end $$;

create or replace function public.cancel_order(
  p_token text, p_order_id uuid, p_reason text) returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare v_role text; o public.orders; v_reason text := btrim(coalesce(p_reason, ''));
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

  update public.orders
     set production_status = 'cancelled', cancelled_at = now(),
         cancelled_by_role = v_role, cancel_reason = v_reason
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
    select jsonb_agg(public._order_json(o) order by o.queue_seq desc)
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
    coalesce(sum(total_amount) filter (where production_status <> 'cancelled'), 0)             as active_revenue,
    coalesce(sum(total_amount) filter (where production_status <> 'cancelled' and payment_status = 'paid'), 0)   as paid_total,
    coalesce(sum(total_amount) filter (where production_status <> 'cancelled' and payment_status = 'unpaid'), 0) as debt_total,
    count(*) filter (where production_status <> 'cancelled' and payment_status = 'paid')       as orders_paid,
    count(*) filter (where production_status <> 'cancelled' and payment_status = 'unpaid')     as orders_unpaid,
    count(*) filter (where production_status = 'cancelled')                                    as cancelled_orders,
    coalesce(sum(total_amount) filter (where production_status = 'cancelled'), 0)             as cancelled_value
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
    select q.queue_number, q.production_status, q.payment_status, q.total_amount, q.items_sum, q.ledger_net,
           case when q.items_sum <> q.total_amount then 'ITEMS_TOTAL_MISMATCH'
                else 'LEDGER_MISMATCH' end as issue
      from (select o.queue_number, o.queue_seq, o.production_status, o.payment_status, o.total_amount,
                   coalesce((select sum(subtotal) from public.order_items where order_id = o.id), 0) as items_sum,
                   coalesce((select sum(case when record_type = 'payment' then amount else -amount end)
                               from public.payment_records where order_id = o.id), 0) as ledger_net
              from public.orders o where o.event_id = p_event_id) q
     where q.items_sum <> q.total_amount
        or q.ledger_net <> case when q.payment_status = 'paid' then q.total_amount else 0 end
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
                  and v_items_total = t.active_revenue
                  and v_ledger_live = t.paid_total;

  return jsonb_build_object(
    'event', jsonb_build_object('id', ev.id, 'name', ev.name, 'status', ev.status,
               'created_at', ev.created_at, 'ended_at', ev.ended_at,
               'orders_issued', ev.current_queue_seq),
    'totals', jsonb_build_object(
      'active_orders', t.active_orders, 'active_revenue', t.active_revenue,
      'paid_total', t.paid_total, 'debt_total', t.debt_total,
      'orders_paid', t.orders_paid, 'orders_unpaid', t.orders_unpaid,
      'cancelled_orders', t.cancelled_orders, 'cancelled_value', t.cancelled_value,
      'items_sold', v_items_sold),
    'products', coalesce(v_products, '[]'::jsonb),
    'cancelled', coalesce(v_cancelled, '[]'::jsonb),
    'reconciliation', jsonb_build_object(
      'reconciled', v_reconciled,
      'active_revenue', t.active_revenue,
      'paid_plus_debt', t.paid_total + t.debt_total,
      'difference', t.active_revenue - (t.paid_total + t.debt_total),
      'items_total', v_items_total,
      'ledger_net_paid', v_ledger_live,
      'issues', coalesce(v_issues, '[]'::jsonb)));
end $$;

create or replace function public.get_ticket_status(p_order_id uuid) returns jsonb
language sql stable security definer set search_path = public, pg_temp as $$
  select jsonb_build_object('queue_number', o.queue_number,
                            'payment_status', o.payment_status,
                            'production_status', o.production_status)
    from public.orders o where o.id = p_order_id;
$$;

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
    select jsonb_agg(public._order_json(o) order by o.queue_seq desc)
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

create or replace function public.get_event_full_report(p_token text, p_event_id uuid default null)
returns jsonb
language plpgsql security definer set search_path = public, extensions, pg_temp as $$
declare
  v_role text; v_ev uuid; base jsonb;
  v_revenue bigint; v_paid bigint; v_orders int;
  v_modal bigint; v_reimb bigint; v_voided int; v_entries int;
  v_by_cat jsonb; v_by_hour jsonb; v_reasons jsonb; v_reversals jsonb; v_workers jsonb;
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
                 count(*)::int as n, sum(o.total_amount)::bigint as rev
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

  select min(created_at), max(created_at) into v_first, v_last
    from public.orders where event_id = v_ev and production_status <> 'cancelled';

  select * into v_cash from public.cash_counts where event_id = v_ev;

  return base || jsonb_build_object(
    'by_category', coalesce(v_by_cat, '[]'::jsonb),
    'by_hour', coalesce(v_by_hour, '[]'::jsonb),
    'cancel_reasons', coalesce(v_reasons, '[]'::jsonb),
    'reversals', coalesce(v_reversals, '[]'::jsonb),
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

-- drop new RPCs and helpers
drop function if exists
  public.admin_generate_vouchers(text, text, integer, text, integer, integer, integer, integer, date),
  public.admin_list_voucher_batches(text),
  public.admin_list_vouchers(text, uuid, text, text),
  public.admin_list_voucher_usage(text, uuid),
  public.admin_set_voucher_voided(text, uuid, boolean, text),
  public.admin_set_batch_active(text, uuid, boolean),
  public.apply_voucher(text, uuid, text),
  public.remove_voucher(text, uuid),
  public._order_json_v(public.orders),
  public._voucher_json(public.vouchers, public.voucher_batches),
  public._voucher_batch_json(public.voucher_batches),
  public._voucher_status(public.vouchers, public.voucher_batches),
  public._voucher_discount(public.voucher_batches, integer),
  public._voucher_code_key(text),
  public._gen_voucher_key();

-- orders: remove the columns (their constraints/index go with them)
alter table public.orders drop constraint if exists orders_discount_ok;
alter table public.orders drop constraint if exists orders_voucher_consistent;
drop index if exists public.orders_voucher_idx;
alter table public.orders
  drop column if exists voucher_id,
  drop column if exists discount_amount,
  drop column if exists voucher_applied_at;

-- tables (audit data is deleted too: export it first if you need it)
drop trigger if exists voucher_events_immutable on public.voucher_events;
drop trigger if exists vouchers_no_delete on public.vouchers;
drop trigger if exists voucher_batches_no_delete on public.voucher_batches;
drop table if exists public.voucher_attempts;
drop table if exists public.voucher_events;
drop table if exists public.vouchers;
drop table if exists public.voucher_batches;

commit;
