-- Run on a THROWAWAY database after 001-004. First change the 3 seeded passcodes to: admin-pass-1, cash-pass-1, kitch-pass-1 (via change_passcode). Never run on the real project.
\pset format unaligned
\pset tuples_only on
select (staff_login('admin','admin-pass-1')->>'token') as atok \gset
select (staff_login('cashier','cash-pass-1')->>'token') as ctok \gset
select (staff_login('kitchen','kitch-pass-1')->>'token') as ktok \gset
select id as p1 from products where name='Mie Goreng' \gset
select id as p2 from products where name='Es Teh' \gset
select (admin_generate_vouchers(:'atok','T-pct',5,'percent',50,10000,15000,1,current_date+30)->'batch'->>'id') as b1 \gset
select (admin_generate_vouchers(:'atok','T-rp',3,'rupiah',5000,null,0,2,null)->'batch'->>'id') as b2 \gset
select code as c1 from vouchers where batch_id=:'b1' order by serial limit 1 \gset
select code as c2 from vouchers where batch_id=:'b1' order by serial offset 1 limit 1 \gset
select code as c3 from vouchers where batch_id=:'b1' order by serial offset 2 limit 1 \gset
select code as r1 from vouchers where batch_id=:'b2' order by serial limit 1 \gset
-- orders: A=20000 (2x Mie), B=10000 (1 Mie), C=60000
select (create_customer_order('key-order-aaaa','Ani','7A',jsonb_build_array(jsonb_build_object('product_id',:'p1','quantity',2)))->'order'->>'id') as oa \gset
select (create_customer_order('key-order-bbbb','Budi','7B',jsonb_build_array(jsonb_build_object('product_id',:'p1','quantity',1)))->'order'->>'id') as ob \gset
select (create_customer_order('key-order-cccc','Cici','8A',jsonb_build_array(jsonb_build_object('product_id',:'p1','quantity',6)))->'order'->>'id') as oc \gset
\echo '=== 1 min spend (order B 10000 < 15000):'
select apply_voucher(:'ctok',:'ob',:'c1')->>'error', apply_voucher(:'ctok',:'ob',:'c1')->>'detail';
\echo '=== 2 apply lowercase/spaces/no-prefix on A (50% of 20000=10000, cap 10000):'
select apply_voucher(:'ctok',:'oa',lower(replace(:'c1','-',' ')))->'order'->>'discount_amount';
\echo '=== 3 same order again:'
select apply_voucher(:'ctok',:'oa',:'c2')->>'error';  -- raises ORDER_HAS_VOUCHER
\echo '=== 4 reuse single-use code on C (expect VOUCHER_INVALID):'
select apply_voucher(:'ctok',:'oc',:'c1')->>'error';
\echo '=== 5 apply c2 on C: 50% of 60000=30000 capped 10000:'
select apply_voucher(:'ctok',:'oc',:'c2')->'order'->>'discount_amount';
\echo '=== 6 uses_count + status:'
select serial, uses_count, _voucher_status(v,b) from vouchers v join voucher_batches b on b.id=v.batch_id where code in (:'c1',:'c2',:'c3') order by serial;
\echo '=== 7 pay A (net 10000) then try apply/remove on paid:'
select mark_order_paid(:'ctok',:'oa')->'order'->>'amount_due';
select amount, record_type from payment_records where order_id=:'oa';
select apply_voucher(:'ctok',:'oa',:'c3')->>'error';
select remove_voucher(:'ctok',:'oa')->>'error';
\echo '=== 8 remove from C then reapply:'
select remove_voucher(:'ctok',:'oc')->'order'->>'discount_amount';
select uses_count from vouchers where code=:'c2';
select apply_voucher(:'ctok',:'oc',:'c2')->>'ok';
\echo '=== 9 cancel C returns voucher:'
select cancel_order(:'ctok',:'oc','tes batal')->'order'->>'production_status';
select uses_count from vouchers where code=:'c2';
select voucher_id is null, discount_amount from orders where id=:'oc';
\echo '=== 10 void c3, then apply on B (kitchen cannot):'
select admin_set_voucher_voided(:'atok',(select id from vouchers where code=:'c3'),true,'hilang')->>'status';
select apply_voucher(:'ctok',:'ob',:'c3')->>'error';
select apply_voucher(:'ktok',:'ob',:'c3');
\echo '=== 11 unvoid then batch off:'
select admin_set_voucher_voided(:'atok',(select id from vouchers where code=:'c3'),false,null)->>'status';
select admin_set_batch_active(:'atok',:'b2',false)->>'is_active';
select apply_voucher(:'ctok',:'ob',:'r1')->>'error';
select admin_set_batch_active(:'atok',:'b2',true)->>'is_active';
\echo '=== 12 rupiah 5000 on B (10000), shared 2 uses:'
select apply_voucher(:'ctok',:'ob',:'r1')->'order'->>'discount_amount';
select (create_customer_order('key-order-dddd','Dedi','8B',jsonb_build_array(jsonb_build_object('product_id',:'p2','quantity',2)))->'order'->>'id') as od \gset
select apply_voucher(:'ctok',:'od',:'r1')->'order'->>'amount_due';
select (create_customer_order('key-order-eeee','Eka','8C',jsonb_build_array(jsonb_build_object('product_id',:'p2','quantity',1)))->'order'->>'id') as oe \gset
select apply_voucher(:'ctok',:'oe',:'r1')->>'error';
\echo '=== 13 rupiah > subtotal capped to subtotal (Es Teh 5000 x1, 5000 off => 0, pay 0):'
select apply_voucher(:'ctok',:'oe',(select code from vouchers where batch_id=:'b2' order by serial offset 1 limit 1))->'order'->>'amount_due';
select mark_order_paid(:'ctok',:'oe')->'order'->>'amount_due';
\echo '=== 14 expired:'
update voucher_batches set expires_on = current_date-1 where id=:'b1';
select (create_customer_order('key-order-ffff','Fifi','9A',jsonb_build_array(jsonb_build_object('product_id',:'p1','quantity',3)))->'order'->>'id') as of \gset
select apply_voucher(:'ctok',:'of',(select code from vouchers where batch_id=:'b1' order by serial offset 3 limit 1))->>'error';
update voucher_batches set expires_on = current_date+5 where id=:'b1';
\echo '=== 15 garbage codes + throttle:'
select apply_voucher(:'ctok',:'of','abc')->>'error';
select count(*) from voucher_attempts;
do $$ declare i int; r jsonb; tok text; begin
  select staff_login('cashier','cash-pass-1')->>'token' into tok;
  for i in 1..25 loop r := apply_voucher(tok, (select id from orders where customer_name='Fifi'), 'ZZZZ-ZZZZ'||i); end loop;
  raise notice 'last: %', r->>'error';
end $$;
\echo '=== 16 paid order: discount frozen (direct update must fail):'
update orders set discount_amount=0 where id=:'oa';
\echo '=== 17 reverse payment of A keeps voucher, ledger net:'
select reverse_order_payment(:'atok',:'oa','tes')->'order'->>'amount_due';
select sum(case when record_type='payment' then amount else -amount end) from payment_records where order_id=:'oa';
select voucher_id is not null from orders where id=:'oa';
\echo '=== 18 report reconciles:'
select _event_report((select id from events where status='active'))->'reconciliation'->>'reconciled';
select get_event_full_report(:'atok')->'totals';
select get_event_full_report(:'atok')->'vouchers';
\echo '=== 19 admin lists:'
select jsonb_pretty(admin_list_voucher_batches(:'atok')->0);
select jsonb_array_length(admin_list_vouchers(:'atok',:'b1',null,'all')), jsonb_array_length(admin_list_vouchers(:'atok',null,'#1','all')), jsonb_array_length(admin_list_vouchers(:'atok',null,:'c1','all'));
select jsonb_array_length(admin_list_voucher_usage(:'atok',null));
\echo '=== 20 anon/clients cannot read tables:'
set role anon;
select count(*) from vouchers;
reset role;
\echo '=== 21 kitchen list has no money fields:'
select list_kitchen_orders(:'ktok')->0 ?| array['discount_amount','amount_due','voucher_code','total_amount'];
\echo '=== 22 ticket status:'
select get_ticket_status(:'oa'::uuid);
\echo '=== 23 audit log:'
select action, count(*) from voucher_events group by 1 order by 1;
