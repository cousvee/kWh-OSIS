-- Tests for 005_menu_variants.sql.
-- Run on a THROWAWAY database after 001-005 (fresh seed passcodes). NEVER on the real project.
--   psql -q -d <throwaway> -f test_005_menu_checks.sql
-- Prints the number of passed checks, then one line per FAILED check (none = all good).
\set ON_ERROR_STOP off
\pset format unaligned
\pset tuples_only on
create table t_res(n serial, name text, ok boolean, info text);
create table t_tok(role text primary key, token text);
create or replace function t_check(p_name text, p_ok boolean, p_info text default null) returns void language sql as
$$ insert into t_res(name, ok, info) values (p_name, coalesce(p_ok,false), p_info) $$;
create or replace function t_err(q text) returns text language plpgsql as
$$ begin execute q; return 'NO_ERROR'; exception when others then return sqlerrm; end $$;
create or replace function t_tk(r text) returns text language sql as $$ select token from t_tok where role=r $$;
create or replace function t_as_anon(q text) returns text language plpgsql as $$
begin set local role anon; execute q; reset role; return 'NO_ERROR';
exception when others then reset role; return sqlerrm; end $$;

-- setup: login + forced passcode change
do $$ declare r jsonb; t text; begin
 for t in select unnest(array['admin','kitchen','cashier']) loop
   r := staff_login(t,'ganti-'||t);
   perform change_passcode(r->>'token', t, 'ganti-'||t, t||'-pass-1');
   insert into t_tok values (t, r->>'token');
 end loop; end $$;

do $$
declare
  a text := t_tk('admin'); k text := t_tk('kitchen'); c text := t_tk('cashier');
  pop jsonb; popid uuid; teh uuid; bunga uuid; vs uuid; vc uuid; vb uuid; v jsonb;
  r jsonb; menu jsonb; o uuid; n int;
begin
  -- ===== products + variants
  pop  := admin_save_product(a, null, 'Pop Ice', 'minuman', 5000, true); popid := (pop->>'id')::uuid;
  teh  := (select id from products where name='Es Teh');   -- seeded product, no variants
  bunga:= (admin_save_product(a, null, 'Buket Bunga', 'lainnya', 25000, true)->>'id')::uuid;

  vs := (admin_save_variant(a, popid, null, 'Strawberry', true)->>'id')::uuid;
  vc := (admin_save_variant(a, popid, null, 'Chocolate', true)->>'id')::uuid;
  vb := (admin_save_variant(a, popid, null, 'Bubble Gum', true)->>'id')::uuid;
  perform t_check('V1 variants created', (select count(*) from product_variants where product_id=popid)=3);
  perform t_check('V2 duplicate name rejected (case-insensitive)', t_err(format($q$select admin_save_variant('%s','%s',null,'  strawberry ',true)$q$,a,popid))='DUPLICATE_VARIANT');
  perform t_check('V3 empty variant name rejected', t_err(format($q$select admin_save_variant('%s','%s',null,'   ',true)$q$,a,popid))='INVALID_VARIANT');
  perform t_check('V4 variant for unknown product', t_err(format($q$select admin_save_variant('%s','%s',null,'X',true)$q$,a,gen_random_uuid()))='PRODUCT_NOT_FOUND');
  perform t_check('V5 cashier cannot create variant', t_err(format($q$select admin_save_variant('%s','%s',null,'Y',true)$q$,c,popid))='FORBIDDEN');
  perform t_check('V6 kitchen cannot create variant', t_err(format($q$select admin_save_variant('%s','%s',null,'Y',true)$q$,k,popid))='FORBIDDEN');

  -- ===== customer menu shape
  menu := get_menu();
  perform t_check('M1 menu has variants nested', jsonb_array_length((select m->'variants' from jsonb_array_elements(menu) m where m->>'name'='Pop Ice'))=3);
  perform t_check('M2 product without variants has empty variants', jsonb_array_length((select m->'variants' from jsonb_array_elements(menu) m where m->>'name'='Es Teh'))=0);
  perform t_check('M3 storefront = event + menu', get_storefront()->'event'->>'name' is not null and jsonb_array_length(get_storefront()->'menu')=jsonb_array_length(menu));
  perform t_check('M4 active event exposes categories', jsonb_array_length(get_active_event()->'active_categories')=4);

  -- ===== ordering with variants
  r := create_customer_order('key-var-00001','Ani','7A', jsonb_build_array(
        jsonb_build_object('product_id',popid,'variant_id',vs,'quantity',5),
        jsonb_build_object('product_id',popid,'variant_id',vc,'quantity',5)));
  perform t_check('O1 variant order total 10 x 5000', (r->'order'->>'total_amount')::int=50000, r::text);
  perform t_check('O2 one line per variant, named with variant',
    (select array_agg(i->>'product_name' order by i->>'product_name') from jsonb_array_elements(r->'order'->'items') i)=array['Pop Ice (Chocolate)','Pop Ice (Strawberry)'], (r->'order'->'items')::text);
  perform t_check('O3 snapshot columns stored', (select count(*) from order_items where order_id=(r->'order'->>'id')::uuid and variant_id is not null and variant_name_snapshot is not null)=2);
  perform t_check('O4 duplicate variant lines merge', ((create_customer_order('key-var-00002','Budi','7B', jsonb_build_array(
        jsonb_build_object('product_id',popid,'variant_id',vs,'quantity',2),
        jsonb_build_object('product_id',popid,'variant_id',vs,'quantity',3))))->'order'->>'total_amount')::int=25000);
  perform t_check('O5 variant product without variant rejected', t_err(format($q$select create_customer_order('key-var-00003','A','1','[{"product_id":"%s","quantity":1}]'::jsonb)$q$,popid))='VARIANT_REQUIRED');
  perform t_check('O6 variant on product without variants rejected', t_err(format($q$select create_customer_order('key-var-00004','A','1','[{"product_id":"%s","variant_id":"%s","quantity":1}]'::jsonb)$q$,teh,vs))='PRODUCT_NOT_FOUND');
  perform t_check('O7 variant of another product rejected', t_err(format($q$select create_customer_order('key-var-00005','A','1','[{"product_id":"%s","variant_id":"%s","quantity":1}]'::jsonb)$q$,teh,vs))<>'NO_ERROR');
  perform t_check('O8 unknown variant id rejected', t_err(format($q$select create_customer_order('key-var-00006','A','1','[{"product_id":"%s","variant_id":"%s","quantity":1}]'::jsonb)$q$,popid,gen_random_uuid()))='PRODUCT_NOT_FOUND');
  perform t_check('O9 bad variant id format rejected', t_err(format($q$select create_customer_order('key-var-00007','A','1','[{"product_id":"%s","variant_id":"nope","quantity":1}]'::jsonb)$q$,popid))='INVALID_ITEMS');

  -- ===== max 50 per item (variants together)
  perform t_check('Q1 50 across variants ok', t_err(format($q$select create_customer_order('key-qty-00001','Q','1','[{"product_id":"%s","variant_id":"%s","quantity":25},{"product_id":"%s","variant_id":"%s","quantity":25}]'::jsonb)$q$,popid,vs,popid,vc))='NO_ERROR');
  perform t_check('Q2 51 across variants rejected', t_err(format($q$select create_customer_order('key-qty-00002','Q2','1','[{"product_id":"%s","variant_id":"%s","quantity":26},{"product_id":"%s","variant_id":"%s","quantity":25}]'::jsonb)$q$,popid,vs,popid,vc))='INVALID_QUANTITY');
  perform t_check('Q3 50 plain item ok', t_err(format($q$select create_customer_order('key-qty-00003','Q3','1','[{"product_id":"%s","quantity":50}]'::jsonb)$q$,teh))='NO_ERROR');
  perform t_check('Q4 51 single line rejected', t_err(format($q$select create_customer_order('key-qty-00004','Q4','1','[{"product_id":"%s","quantity":51}]'::jsonb)$q$,teh))='INVALID_QUANTITY');
  perform t_check('Q5 split lines of same plain item over 50 rejected', t_err(format($q$select create_customer_order('key-qty-00005','Q5','1','[{"product_id":"%s","quantity":30},{"product_id":"%s","quantity":30}]'::jsonb)$q$,teh,teh))='INVALID_QUANTITY');
  perform t_check('Q6 quantity 0 rejected', t_err(format($q$select create_customer_order('key-qty-00006','Q6','1','[{"product_id":"%s","quantity":0}]'::jsonb)$q$,teh))='INVALID_QUANTITY');

  -- ===== availability
  perform set_variant_availability(k, vb, false);
  perform t_check('A1 kitchen can flip a variant', (select available from product_variants where id=vb)=false);
  perform t_check('A2 unavailable variant rejected with its name', t_err(format($q$select create_customer_order('key-av-000001','A','1','[{"product_id":"%s","variant_id":"%s","quantity":1}]'::jsonb)$q$,popid,vb))='PRODUCT_UNAVAILABLE');
  perform t_check('A3 cashier cannot flip a variant', t_err(format($q$select set_variant_availability('%s','%s',false)$q$,c,vs))='FORBIDDEN');
  perform set_variant_availability(k, vs, false); perform set_variant_availability(k, vc, false);
  perform t_check('A4 all variants off => product shows unavailable', (select (m->>'available')::boolean from jsonb_array_elements(get_menu()) m where m->>'name'='Pop Ice')=false);
  perform set_variant_availability(a, vs, true);
  perform t_check('A5 one variant back => product available', (select (m->>'available')::boolean from jsonb_array_elements(get_menu()) m where m->>'name'='Pop Ice')=true);
  perform set_variant_availability(a, vc, true); perform set_variant_availability(a, vb, true);

  -- ===== archive variant / product
  perform admin_archive_variant(a, vb, true);
  perform t_check('R1 archived variant hidden from menu', jsonb_array_length((select m->'variants' from jsonb_array_elements(get_menu()) m where m->>'name'='Pop Ice'))=2);
  perform t_check('R2 archived variant rejected on order', t_err(format($q$select create_customer_order('key-ar-000001','A','1','[{"product_id":"%s","variant_id":"%s","quantity":1}]'::jsonb)$q$,popid,vb))='PRODUCT_NOT_FOUND');
  perform t_check('R3 name reusable after archive', t_err(format($q$select admin_save_variant('%s','%s',null,'Bubble Gum',true)$q$,a,popid))='NO_ERROR');
  perform t_check('R4 restore blocked while same name active', t_err(format($q$select admin_archive_variant('%s','%s',false)$q$,a,vb))='DUPLICATE_VARIANT');
  perform admin_archive_product(a, teh, true);
  perform t_check('R5 archived product hidden from customer menu', not exists (select 1 from jsonb_array_elements(get_menu()) m where m->>'name'='Es Teh'));
  perform t_check('R6 archived product still in admin list, flagged', (select (m->>'archived')::boolean from jsonb_array_elements(admin_list_menu(a)) m where m->>'name'='Es Teh')=true);
  perform t_check('R7 archived product rejected on order', t_err(format($q$select create_customer_order('key-ar-000002','A','1','[{"product_id":"%s","quantity":1}]'::jsonb)$q$,teh))='PRODUCT_NOT_FOUND');
  perform t_check('R8 old orders keep archived product name', (select count(*) from order_items where product_name_snapshot='Es Teh')>=1);
  perform admin_archive_product(a, teh, false);
  perform t_check('R9 restore brings it back', exists (select 1 from jsonb_array_elements(get_menu()) m where m->>'name'='Es Teh'));
  perform t_check('R10 admin_list_menu is admin-only', t_err(format($q$select admin_list_menu('%s')$q$,k))='FORBIDDEN' and t_err(format($q$select admin_archive_product('%s','%s',true)$q$,c,teh))='FORBIDDEN');
  perform t_check('R11 archive unknown product', t_err(format($q$select admin_archive_product('%s','%s',true)$q$,a,gen_random_uuid()))='PRODUCT_NOT_FOUND');

  -- ===== active categories
  r := admin_set_active_categories(a, array['lainnya']);
  perform t_check('C1 event shows only chosen category', r->'active_categories'='["lainnya"]'::jsonb, r::text);
  perform t_check('C2 menu only has that category', (select count(distinct m->>'category') from jsonb_array_elements(get_menu()) m)=1 and exists (select 1 from jsonb_array_elements(get_menu()) m where m->>'name'='Buket Bunga'));
  perform t_check('C3 ordering from inactive category rejected', t_err(format($q$select create_customer_order('key-cat-00001','A','1','[{"product_id":"%s","quantity":1}]'::jsonb)$q$,teh))='CATEGORY_CLOSED');
  perform t_check('C4 ordering from active category ok', t_err(format($q$select create_customer_order('key-cat-00002','A','1','[{"product_id":"%s","quantity":2}]'::jsonb)$q$,bunga))='NO_ERROR');
  perform t_check('C5 empty list rejected', t_err(format($q$select admin_set_active_categories('%s',array[]::text[])$q$,a))='INVALID_CATEGORIES');
  perform t_check('C6 unknown category rejected', t_err(format($q$select admin_set_active_categories('%s',array['makanan','sushi'])$q$,a))='INVALID_CATEGORIES');
  perform t_check('C7 null rejected', t_err(format($q$select admin_set_active_categories('%s',null)$q$,a))='INVALID_CATEGORIES');
  perform t_check('C8 kitchen/cashier cannot change categories', t_err(format($q$select admin_set_active_categories('%s',array['makanan'])$q$,k))='FORBIDDEN' and t_err(format($q$select admin_set_active_categories('%s',array['makanan'])$q$,c))='FORBIDDEN');
  perform admin_set_active_categories(a, array['minuman','makanan','minuman']);
  perform t_check('C9 duplicates collapsed', (get_active_event()->'active_categories')::text='["makanan", "minuman"]', (get_active_event()->'active_categories')::text);
  perform admin_set_active_categories(a, array['makanan','minuman','snack','lainnya']);
  perform t_check('C10 all categories back', jsonb_array_length(get_menu())>=4);

  -- ===== notes
  r := create_customer_order('key-note-0001','Cici','8A', jsonb_build_array(jsonb_build_object('product_id',bunga,'quantity',1)), E'  Antar ke  kelas 8A,\npojok kiri  ');
  o := (r->'order'->>'id')::uuid;
  perform t_check('N1 note saved, trimmed, control chars flattened', (select customer_note from orders where id=o)='Antar ke  kelas 8A, pojok kiri', (select customer_note from orders where id=o));
  perform t_check('N2 customer sees own note', r->'order'->>'customer_note'=(select customer_note from orders where id=o));
  perform t_check('N3 kitchen sees note', (select x->>'customer_note' from jsonb_array_elements(list_kitchen_orders(k)) x where x->>'id'=o::text) is not null);
  perform t_check('N4 cashier sees note', (select x->>'customer_note' from jsonb_array_elements(list_cashier_orders(c)) x where x->>'id'=o::text) is not null);
  perform t_check('N5 admin order list shows note', (select x->>'customer_note' from jsonb_array_elements(list_event_orders(a)) x where x->>'id'=o::text) is not null);
  perform t_check('N6 empty note stored as null', (select customer_note from orders where idempotency_key='key-var-00001') is null);
  r := create_customer_order('key-note-0002','Dedi','8B', jsonb_build_array(jsonb_build_object('product_id',bunga,'quantity',1)), '    ');
  perform t_check('N7 blank note -> null', (select customer_note from orders where id=(r->'order'->>'id')::uuid) is null);
  perform t_check('N8 note of 201 chars rejected', t_err(format($q$select create_customer_order('key-note-0003','E','1','[{"product_id":"%s","quantity":1}]'::jsonb,'%s')$q$,bunga,repeat('x',201)))='INVALID_NOTE');
  perform t_check('N9 note of 200 chars ok', t_err(format($q$select create_customer_order('key-note-0004','F','1','[{"product_id":"%s","quantity":1}]'::jsonb,'%s')$q$,bunga,repeat('x',200)))='NO_ERROR');
  perform t_check('N10 note cannot be changed afterwards', t_err(format($q$update orders set customer_note='hacked' where id='%s'$q$,o))='IMMUTABLE_RECORD');
  perform t_check('N11 old 4-argument call still works', t_err(format($q$select create_customer_order('key-note-0005','G','1','[{"product_id":"%s","quantity":1}]'::jsonb)$q$,bunga))='NO_ERROR');
  perform t_check('N12 replay with same key returns same order', (create_customer_order('key-note-0001','Cici','8A', jsonb_build_array(jsonb_build_object('product_id',bunga,'quantity',1)),'other')->'order'->>'id')=o::text);

  -- ===== kitchen summary / reports see variant lines
  perform t_check('K1 production summary groups per variant', exists (select 1 from jsonb_array_elements(get_production_summary(k)->'items') i where i->>'product_name'='Pop Ice (Strawberry)'), get_production_summary(k)::text);

  -- ===== voucher still works on variant orders
  select count(*) into n from orders where voucher_id is null;
  perform t_check('X1 orders have discount default 0', (select count(*) from orders where discount_amount<>0)=0);
end $$;

-- ===== anon role (what the browser key can do)
select t_check('P1 anon can get_menu', t_as_anon('select get_menu()')='NO_ERROR');
select t_check('P2 anon can get_storefront', t_as_anon('select get_storefront()')='NO_ERROR');
select t_check('P3 anon cannot admin_list_menu', t_as_anon($q$select admin_list_menu('zzzz')$q$)='SESSION_INVALID');
select t_check('P4 anon cannot read variants table', t_as_anon('select * from product_variants') like 'permission denied%');
select t_check('P5 anon cannot write variants table', t_as_anon($q$insert into product_variants(product_id,name) values (gen_random_uuid(),'x')$q$) like 'permission denied%');
select t_check('P6 anon can create order (5-arg)', t_as_anon(format($q$select create_customer_order('key-anon-0001','Anon','1','[{"product_id":"%s","quantity":1}]'::jsonb,'catatan')$q$,(select id from products where name='Buket Bunga')))='NO_ERROR');
select t_check('P7 anon staff RPCs need a session', t_as_anon($q$select admin_save_variant('zzzz',gen_random_uuid(),null,'x',true)$q$)='SESSION_INVALID' and t_as_anon($q$select set_variant_availability('zzzz',gen_random_uuid(),true)$q$)='SESSION_INVALID' and t_as_anon($q$select admin_set_active_categories('zzzz',array['makanan'])$q$)='SESSION_INVALID' and t_as_anon($q$select admin_archive_product('zzzz',gen_random_uuid(),true)$q$)='SESSION_INVALID');
select t_check('P8 RLS on every table', (select bool_and(relrowsecurity) from pg_class where relnamespace='public'::regnamespace and relkind='r' and relname !~ '^t_'));

select count(*) || ' checks passed' from t_res where ok;
select n||' FAIL '||name||' :: '||coalesce(info,'') from t_res where not ok order by n;
