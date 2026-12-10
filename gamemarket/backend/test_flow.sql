-- End-to-end test of the backend as two real users. Everything is rolled back:
-- the block always ends by raising its log as an error.
do $$
declare
  a uuid := gen_random_uuid(); b uuid := gen_random_uuid();
  log text := ''; lst public.listings; o public.orders; n numeric; c int; err text;
  house bigint := (select id from public.listings where seller_id is null order by price limit 1);
begin
  insert into auth.users (instance_id, id, aud, role, email, raw_user_meta_data, created_at, updated_at)
  values ('00000000-0000-0000-0000-000000000000', a, 'authenticated', 'authenticated', 'seller@test.local', '{"username":"Seller_One"}', now(), now()),
         ('00000000-0000-0000-0000-000000000000', b, 'authenticated', 'authenticated', 'buyer@test.local', '{"username":"Seller_One"}', now(), now());
  log := log || 'profiles: ' || (select string_agg(username, ', ' order by created_at) from public.profiles where id in (a, b)) || E'\n';

  -- act as the seller
  perform set_config('role', 'authenticated', true);
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  lst := public.create_listing('valorant', 'EU', 'Ascendant 1 · 40 skins', 'Ascendant 1', 40, 'Clean account', 100);
  log := log || 'listing status: ' || lst.status || E'\n';
  log := log || 'flagged listing: ' || (public.create_listing('lol', 'NA', 'FREE aimbot account', '', 0, '', 20)).status || E'\n';
  log := log || 'seller sees own wallets rows: ' || (select count(*) from public.wallets) || E'\n';

  -- act as the buyer
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  begin perform public.buy_listing(lst.id); exception when others then log := log || 'buy with $0: ' || sqlerrm || E'\n'; end;
  begin perform public.add_funds(5000); exception when others then log := log || 'add $5000: ' || sqlerrm || E'\n'; end;
  n := public.add_funds(300); log := log || 'balance after add 300: ' || n || E'\n';
  o := public.buy_listing(lst.id); log := log || 'order ' || o.ref || ' step ' || o.step || ' status ' || o.status || E'\n';
  begin perform public.buy_listing(lst.id); exception when others then log := log || 'buy again: ' || sqlerrm || E'\n'; end;
  begin perform public.confirm_delivery(o.id); exception when others then log := log || 'confirm early: ' || sqlerrm || E'\n'; end;
  begin perform public.mark_delivered(o.id); exception when others then log := log || 'buyer marks delivered: ' || sqlerrm || E'\n'; end;
  log := log || 'buyer can see orders: ' || (select count(*) from public.orders) || ', wallet ' || (select balance from public.wallets) || E'\n';
  begin update public.wallets set balance = 99999; get diagnostics c = row_count; log := log || 'direct wallet update rows: ' || c || E'\n';
  exception when others then log := log || 'direct wallet update: ' || sqlerrm || E'\n'; end;

  -- seller delivers
  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  o := public.mark_delivered(o.id); log := log || 'delivered step ' || o.step || E'\n';
  log := log || 'seller wallet before release: ' || (select balance from public.wallets) || E'\n';

  -- buyer confirms, money goes to the seller minus 5%
  perform set_config('request.jwt.claims', json_build_object('sub', b, 'role', 'authenticated')::text, true);
  o := public.confirm_delivery(o.id); log := log || 'confirmed: ' || o.status || ' step ' || o.step || E'\n';
  o := public.buy_listing(house); log := log || 'house order step ' || o.step || ' (delivered instantly)' || E'\n';
  log := log || 'buyer tx: ' || (select string_agg(type || ' ' || amount || ' ' || status, '; ' order by id) from public.wallet_transactions) || E'\n';

  perform set_config('request.jwt.claims', json_build_object('sub', a, 'role', 'authenticated')::text, true);
  log := log || 'seller wallet after release: ' || (select balance from public.wallets) || E'\n';
  n := public.request_withdrawal(50, 'paypal'); log := log || 'seller after withdraw 50: ' || n || E'\n';
  begin perform public.request_withdrawal(1000, 'paypal'); exception when others then log := log || 'over-withdraw: ' || sqlerrm || E'\n'; end;
  log := log || 'seller sees tx: ' || (select string_agg(type || ' ' || amount || ' ' || status, '; ' order by id) from public.wallet_transactions) || E'\n';

  -- logged out visitor
  perform set_config('role', 'anon', true);
  perform set_config('request.jwt.claims', '{"role":"anon"}', true);
  log := log || 'anon sees live listings: ' || (select count(*) from public.listings) || ', orders: ';
  begin select count(*) into c from public.orders; log := log || c || E'\n'; exception when others then log := log || sqlerrm || E'\n'; end;
  begin perform public.add_funds(10); exception when others then log := log || 'anon add_funds: ' || sqlerrm || E'\n'; end;
  log := log || 'username Seller_One free? ' || public.username_available('Seller_One') || ', NewName? ' || public.username_available('NewName') || E'\n';
  raise exception E'TEST LOG\n%', log;
exception when others then
  get stacked diagnostics err = message_text;
  if err like 'TEST LOG%' then raise exception '%', err; end if;
  raise exception E'FAILED: %\n%', err, log;
end $$;
