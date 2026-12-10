-- GM Coins: the site's own currency. 100 GM Coins = $1.
-- Balances, prices and fees are whole coins. Coins bought with money can only be spent;
-- coins earned from sales ("earned") can also be cashed out to real money.

alter table public.wallets alter column balance type bigint using round(balance * 100);
alter table public.wallets add column earned bigint not null default 0 check (earned >= 0);
alter table public.wallets add constraint wallets_earned_within_balance check (earned <= balance);
alter table public.listings drop constraint listings_price_check;
alter table public.listings alter column price type bigint using round(price * 100);
alter table public.listings add constraint listings_price_check check (price between 500 and 2000000);
alter table public.orders alter column amount type bigint using round(amount * 100);
alter table public.orders alter column fee type bigint using round(fee * 100);
alter table public.wallet_transactions alter column amount type bigint using round(amount * 100);
alter table public.wallet_transactions add column usd numeric(10,2);   -- real money paid in or out, if any

drop function public.add_funds(numeric), public.request_withdrawal(numeric, text);
drop function private.add_funds(numeric), private.request_withdrawal(numeric, text);
drop function private.move(uuid, numeric, text, text, text, text, bigint);

-- money helper: change a balance and log it; spending uses bought coins first, so earned never exceeds balance
create function private.move(u uuid, amt bigint, typ text, st text, lbl text, r text, oid bigint, paid numeric default null) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.wallets set balance = balance + amt, earned = least(earned, balance + amt), updated_at = now() where user_id = u;
  if not found then raise exception 'Wallet not found'; end if;
  insert into public.wallet_transactions (user_id, order_id, type, amount, status, label, ref, usd) values (u, oid, typ, amt, st, lbl, r, paid);
end $$;

create or replace function private.buy_listing(p_id bigint) returns public.orders language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); l public.listings; o public.orders; bal bigint;
begin
  select * into l from public.listings where id = p_id for update;
  if not found or l.status <> 'live' then raise exception 'This account was just sold or is no longer available'; end if;
  if l.seller_id = me then raise exception 'You cannot buy your own listing'; end if;
  select balance into bal from public.wallets where user_id = me for update;
  if bal < l.price then raise exception 'Not enough GM Coins: you have % and need %', to_char(bal, 'FM999,999,990'), to_char(l.price, 'FM999,999,990') using errcode = 'P0402'; end if;
  update public.listings set status = case when seller_id is null then 'live' else 'sold' end, sales = sales + 1 where id = l.id;
  insert into public.orders (ref, listing_id, buyer_id, seller_id, title, game, amount, fee, step, delivered_at)
  values (private.ref('GM'), l.id, me, l.seller_id, l.title, l.game, l.price, round(l.price * 0.05),
          case when l.seller_id is null then 2 else 1 end, case when l.seller_id is null then now() end)
  returning * into o;
  perform private.move(me, -l.price, 'purchase', 'escrow', 'Bought: ' || l.title, o.ref, o.id);
  if l.seller_id is not null then
    insert into public.wallet_transactions (user_id, order_id, type, amount, status, label, ref)
    values (l.seller_id, o.id, 'sale', l.price - o.fee, 'escrow', 'Sold: ' || l.title, o.ref);
  end if;
  return o;
end $$;

create or replace function private.confirm_delivery(p_id bigint) returns public.orders language plpgsql security definer set search_path = '' as $$
declare o public.orders;
begin
  update public.orders set step = 3, status = 'completed', completed_at = now()
   where id = p_id and buyer_id = private.uid() and status = 'escrow' and step = 2 returning * into o;
  if not found then raise exception 'Order not found, not delivered yet, or already completed'; end if;
  update public.wallet_transactions set status = 'completed' where order_id = o.id;
  if o.seller_id is not null then   -- seller's coins from a sale are earned, so they can be cashed out
    update public.wallets set balance = balance + (o.amount - o.fee), earned = earned + (o.amount - o.fee), updated_at = now() where user_id = o.seller_id;
  end if;
  return o;
end $$;

-- Coin packs (demo: no card is charged yet). Bigger packs give bonus coins.
create function private.buy_coins(p_usd int) returns bigint language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); c bigint; bal bigint;
begin
  c := case p_usd when 5 then 500 when 10 then 1050 when 25 then 2700 when 50 then 5500 end;
  if c is null then raise exception 'Choose a coin pack: $5, $10, $25 or $50'; end if;
  select balance into bal from public.wallets where user_id = me for update;
  if bal + c > 1000000 then raise exception 'Wallets are capped at 1,000,000 GM Coins'; end if;
  perform private.move(me, c, 'deposit', 'completed', 'Bought ' || to_char(c, 'FM999,990') || ' GM Coins ($' || p_usd || ' pack, demo)', private.ref('GMC'), null, p_usd);
  return bal + c;
end $$;

-- Cash out earned coins at 100 coins = $1 (demo: request only, no money is sent yet)
create function private.cash_out(p_coins bigint, p_method text) returns bigint language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); w public.wallets;
begin
  if p_method not in ('paypal','bank','crypto') then raise exception 'Choose a payout method'; end if;
  if p_coins is null or p_coins < 1000 then raise exception 'Minimum cash out is 1,000 GM Coins ($10)'; end if;
  select * into w from public.wallets where user_id = me for update;
  if p_coins > w.earned then raise exception 'You can cash out up to % GM Coins (coins earned from sales)', to_char(w.earned, 'FM999,999,990'); end if;
  update public.wallets set earned = earned - p_coins where user_id = me;
  perform private.move(me, -p_coins, 'withdrawal', 'processing',
    'Cash out to ' || p_method || ' · $' || to_char(p_coins / 100.0, 'FM999,990.00'), private.ref('WD'), null, p_coins / 100.0);
  return w.balance - p_coins;
end $$;

revoke all on function private.move(uuid, bigint, text, text, text, text, bigint, numeric) from public, anon, authenticated;
revoke all on function private.buy_coins(int), private.cash_out(bigint, text) from public, anon;
grant execute on function private.buy_coins(int), private.cash_out(bigint, text) to authenticated;

create function public.buy_coins(usd int) returns bigint language sql set search_path = '' as $$ select private.buy_coins(usd) $$;
create function public.cash_out(coins bigint, method text) returns bigint language sql set search_path = '' as $$ select private.cash_out(coins, method) $$;
revoke all on function public.buy_coins(int), public.cash_out(bigint, text) from public, anon;
grant execute on function public.buy_coins(int), public.cash_out(bigint, text) to authenticated;
