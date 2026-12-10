-- GameMarket backend: accounts, wallets, listings, escrow orders.
-- Privileged logic lives in the unexposed "private" schema; the API sees
-- only thin security-invoker wrappers in "public" (Supabase agent-skill rule).

create schema if not exists private;
revoke all on schema private from public, anon;
grant usage on schema private to anon, authenticated;

-- ---------- tables ----------
create table public.profiles (
  id uuid primary key references auth.users on delete cascade,
  username text not null unique check (username ~ '^[A-Za-z0-9_]{3,20}$'),
  created_at timestamptz not null default now()
);
create table public.wallets (
  user_id uuid primary key references auth.users on delete cascade,
  balance numeric(12,2) not null default 0 check (balance >= 0),
  updated_at timestamptz not null default now()
);
create table public.listings (
  id bigint generated always as identity primary key,
  seller_id uuid references auth.users on delete set null,   -- null = GameMarket verified stock
  seller_name text not null,
  game text not null check (game in ('valorant','lol','fortnite','csgo','overwatch')),
  region text not null check (region in ('EU','EUW','NA','ASIA','OCE','LATAM')),
  title text not null check (length(title) between 8 and 80),
  rank text not null default '' check (length(rank) <= 30),
  skins int not null default 0 check (skins between 0 and 5000),
  descr text not null default '' check (length(descr) <= 600),
  price numeric(10,2) not null check (price between 5 and 20000),
  rating numeric(2,1) not null default 5.0,
  sales int not null default 0,
  status text not null default 'review' check (status in ('review','live','sold','removed')),
  created_at timestamptz not null default now()
);
create table public.orders (
  id bigint generated always as identity primary key,
  ref text not null unique,
  listing_id bigint not null references public.listings,
  buyer_id uuid not null references auth.users,
  seller_id uuid references auth.users,
  title text not null, game text not null,
  amount numeric(10,2) not null, fee numeric(10,2) not null,
  status text not null default 'escrow' check (status in ('escrow','completed','disputed')),
  step smallint not null default 1 check (step between 1 and 3), -- 1 paid, 2 delivered, 3 released
  created_at timestamptz not null default now(),
  delivered_at timestamptz, completed_at timestamptz
);
create table public.wallet_transactions (
  id bigint generated always as identity primary key,
  user_id uuid not null references auth.users on delete cascade,
  order_id bigint references public.orders,
  type text not null check (type in ('sale','purchase','withdrawal','deposit')),
  amount numeric(12,2) not null,            -- signed: + money in, - money out
  status text not null check (status in ('completed','escrow','processing')),
  label text not null, ref text not null,
  created_at timestamptz not null default now()
);
create index on public.listings (status, game, created_at desc);
create index on public.listings (seller_id);
create index on public.orders (buyer_id);
create index on public.orders (seller_id);
create index on public.orders (listing_id);
create index on public.wallet_transactions (user_id, created_at desc);
create index on public.wallet_transactions (order_id);

-- Contact + support rows now remember who sent them when signed in
alter table public.contact_messages add column user_id uuid default auth.uid() references auth.users on delete set null;
alter table public.support_tickets  add column user_id uuid default auth.uid() references auth.users on delete set null;
create index on public.contact_messages (user_id);
create index on public.support_tickets (user_id);
create function private.stamp_user() returns trigger language plpgsql set search_path = '' as $$
begin new.user_id := auth.uid(); return new; end $$;   -- nobody can file a message as someone else
create trigger stamp_user before insert on public.contact_messages for each row execute function private.stamp_user();
create trigger stamp_user before insert on public.support_tickets  for each row execute function private.stamp_user();

-- ---------- row level security ----------
alter table public.profiles enable row level security;
alter table public.wallets enable row level security;
alter table public.listings enable row level security;
alter table public.orders enable row level security;
alter table public.wallet_transactions enable row level security;

create policy "usernames are public" on public.profiles for select to anon, authenticated using (true);
create policy "own profile update" on public.profiles for update to authenticated
  using ((select auth.uid()) = id) with check ((select auth.uid()) = id);
create policy "own wallet" on public.wallets for select to authenticated using ((select auth.uid()) = user_id);
create policy "live listings" on public.listings for select to anon, authenticated using (status = 'live');
create policy "own listings" on public.listings for select to authenticated using ((select auth.uid()) = seller_id);
create policy "own orders" on public.orders for select to authenticated
  using ((select auth.uid()) in (buyer_id, seller_id));
create policy "own transactions" on public.wallet_transactions for select to authenticated
  using ((select auth.uid()) = user_id);
create policy "own tickets" on public.support_tickets for select to authenticated using ((select auth.uid()) = user_id);

revoke all on public.profiles, public.wallets, public.listings, public.orders, public.wallet_transactions from anon, authenticated;
grant select on public.profiles, public.listings to anon, authenticated;
grant select on public.wallets, public.orders, public.wallet_transactions to authenticated;
grant update (username) on public.profiles to authenticated;
grant select on public.support_tickets to authenticated;

-- ---------- private logic ----------
create function private.uid() returns uuid language plpgsql stable set search_path = '' as $$
begin
  if auth.uid() is null then raise exception 'Please log in first' using errcode = '28000'; end if;
  return auth.uid();
end $$;

create function private.ref(p text) returns text language sql volatile set search_path = '' as $$
  select p || '-' || upper(substr(md5(random()::text), 1, 6)) $$;

create function private.new_user() returns trigger language plpgsql security definer set search_path = '' as $$
declare u text := regexp_replace(coalesce(new.raw_user_meta_data->>'username', ''), '[^A-Za-z0-9_]', '', 'g');
begin
  if length(u) < 3 then u := 'player' || substr(md5(new.id::text), 1, 6); end if;
  u := left(u, 20);
  if exists (select 1 from public.profiles where lower(username) = lower(u)) then
    u := left(u, 15) || '_' || substr(md5(random()::text), 1, 4);
  end if;
  insert into public.profiles (id, username) values (new.id, u);
  insert into public.wallets (user_id) values (new.id);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users for each row execute function private.new_user();

create function private.username_available(name text) returns boolean language sql stable security definer set search_path = '' as $$
  select name ~ '^[A-Za-z0-9_]{3,20}$' and not exists (select 1 from public.profiles where lower(username) = lower(name)) $$;

-- money helper: lock wallet row, change balance, log a transaction
create function private.move(u uuid, amt numeric, typ text, st text, lbl text, r text, oid bigint) returns void
language plpgsql security definer set search_path = '' as $$
begin
  update public.wallets set balance = balance + amt, updated_at = now() where user_id = u;
  if not found then raise exception 'Wallet not found'; end if;
  insert into public.wallet_transactions (user_id, order_id, type, amount, status, label, ref) values (u, oid, typ, amt, st, lbl, r);
end $$;

create function private.create_listing(p_game text, p_region text, p_title text, p_rank text, p_skins int, p_descr text, p_price numeric)
returns public.listings language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); l public.listings; flagged boolean;
begin
  if (select count(*) from public.listings where seller_id = me and status in ('review','live')) >= 20 then
    raise exception 'You can have up to 20 active listings';
  end if;
  -- automatic moderation: clean listings go live, suspicious ones wait for staff review
  flagged := (p_title || ' ' || coalesce(p_descr, '')) ~* '(free|giveaway|hack|cheat|aimbot|discord\.gg|t\.me/|whatsapp)';
  insert into public.listings (seller_id, seller_name, game, region, title, rank, skins, descr, price, rating, sales, status)
  values (me, (select username from public.profiles where id = me), p_game, p_region, trim(p_title), trim(coalesce(p_rank, '')),
          coalesce(p_skins, 0), trim(coalesce(p_descr, '')), round(p_price, 2), 5.0, 0, case when flagged then 'review' else 'live' end)
  returning * into l;
  return l;
end $$;

create function private.remove_listing(p_id bigint) returns void language plpgsql security definer set search_path = '' as $$
begin
  update public.listings set status = 'removed' where id = p_id and seller_id = private.uid() and status in ('review','live');
  if not found then raise exception 'Listing not found or already sold'; end if;
end $$;

create function private.buy_listing(p_id bigint) returns public.orders language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); l public.listings; o public.orders; bal numeric;
begin
  select * into l from public.listings where id = p_id for update;
  if not found or l.status <> 'live' then raise exception 'This account was just sold or is no longer available'; end if;
  if l.seller_id = me then raise exception 'You cannot buy your own listing'; end if;
  select balance into bal from public.wallets where user_id = me for update;
  if bal < l.price then raise exception 'Not enough balance: you have $% and need $%', bal, l.price using errcode = 'P0402'; end if;
  -- verified stock stays listed (GameMarket restocks it); a player's listing is sold once
  update public.listings set status = case when seller_id is null then 'live' else 'sold' end, sales = sales + 1 where id = l.id;
  insert into public.orders (ref, listing_id, buyer_id, seller_id, title, game, amount, fee, step, delivered_at)
  values (private.ref('GM'), l.id, me, l.seller_id, l.title, l.game, l.price, round(l.price * 0.05, 2),
          case when l.seller_id is null then 2 else 1 end,          -- verified stock is delivered instantly
          case when l.seller_id is null then now() end)
  returning * into o;
  perform private.move(me, -l.price, 'purchase', 'escrow', 'Bought: ' || l.title, o.ref, o.id);
  if l.seller_id is not null then
    insert into public.wallet_transactions (user_id, order_id, type, amount, status, label, ref)
    values (l.seller_id, o.id, 'sale', l.price - o.fee, 'escrow', 'Sold: ' || l.title, o.ref);
  end if;
  return o;
end $$;

create function private.mark_delivered(p_id bigint) returns public.orders language plpgsql security definer set search_path = '' as $$
declare o public.orders;
begin
  update public.orders set step = 2, delivered_at = now()
   where id = p_id and seller_id = private.uid() and status = 'escrow' and step = 1 returning * into o;
  if not found then raise exception 'Order not found or already delivered'; end if;
  return o;
end $$;

create function private.confirm_delivery(p_id bigint) returns public.orders language plpgsql security definer set search_path = '' as $$
declare o public.orders;
begin
  update public.orders set step = 3, status = 'completed', completed_at = now()
   where id = p_id and buyer_id = private.uid() and status = 'escrow' and step = 2 returning * into o;
  if not found then raise exception 'Order not found, not delivered yet, or already completed'; end if;
  update public.wallet_transactions set status = 'completed' where order_id = o.id;
  if o.seller_id is not null then
    update public.wallets set balance = balance + (o.amount - o.fee), updated_at = now() where user_id = o.seller_id;
  end if;
  return o;
end $$;

create function private.open_dispute(p_id bigint) returns public.orders language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); o public.orders;
begin
  update public.orders set status = 'disputed' where id = p_id and me in (buyer_id, seller_id) and status = 'escrow' returning * into o;
  if not found then raise exception 'Only open escrow orders can be disputed'; end if;
  return o;
end $$;

create function private.add_funds(p_amount numeric) returns numeric language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); bal numeric;
begin
  if p_amount is null or p_amount < 5 or p_amount > 500 then raise exception 'Top-ups are $5 to $500 at a time (demo credit)'; end if;
  select balance into bal from public.wallets where user_id = me for update;
  if bal + p_amount > 10000 then raise exception 'Demo wallets are capped at $10,000'; end if;
  perform private.move(me, round(p_amount, 2), 'deposit', 'completed', 'Added funds (demo credit)', private.ref('DEP'), null);
  return bal + round(p_amount, 2);
end $$;

create function private.request_withdrawal(p_amount numeric, p_method text) returns numeric language plpgsql security definer set search_path = '' as $$
declare me uuid := private.uid(); bal numeric;
begin
  if p_method not in ('paypal','bank','crypto') then raise exception 'Choose a payout method'; end if;
  if p_amount is null or p_amount < 10 then raise exception 'Minimum withdrawal is $10'; end if;
  select balance into bal from public.wallets where user_id = me for update;
  if p_amount > bal then raise exception 'You can withdraw up to $%', bal; end if;
  perform private.move(me, -round(p_amount, 2), 'withdrawal', 'processing', 'Withdrawal to ' || p_method, private.ref('WD'), null);
  return bal - round(p_amount, 2);
end $$;

revoke all on all functions in schema private from public, anon;
grant execute on function private.username_available(text) to anon;
grant execute on all functions in schema private to authenticated;
revoke execute on function private.new_user(), private.stamp_user(), private.move(uuid, numeric, text, text, text, text, bigint) from authenticated;

-- ---------- public API (thin wrappers, called as /rest/v1/rpc/<name>) ----------
create function public.username_available(name text) returns boolean language sql stable set search_path = '' as $$ select private.username_available(name) $$;
create function public.create_listing(game text, region text, title text, rank text, skins int, descr text, price numeric) returns public.listings
  language sql set search_path = '' as $$ select private.create_listing(game, region, title, rank, skins, descr, price) $$;
create function public.remove_listing(id bigint) returns void language sql set search_path = '' as $$ select private.remove_listing(id) $$;
create function public.buy_listing(id bigint) returns public.orders language sql set search_path = '' as $$ select private.buy_listing(id) $$;
create function public.mark_delivered(id bigint) returns public.orders language sql set search_path = '' as $$ select private.mark_delivered(id) $$;
create function public.confirm_delivery(id bigint) returns public.orders language sql set search_path = '' as $$ select private.confirm_delivery(id) $$;
create function public.open_dispute(id bigint) returns public.orders language sql set search_path = '' as $$ select private.open_dispute(id) $$;
create function public.add_funds(amount numeric) returns numeric language sql set search_path = '' as $$ select private.add_funds(amount) $$;
create function public.request_withdrawal(amount numeric, method text) returns numeric language sql set search_path = '' as $$ select private.request_withdrawal(amount, method) $$;

revoke execute on function public.username_available(text), public.create_listing(text, text, text, text, int, text, numeric),
  public.remove_listing(bigint), public.buy_listing(bigint), public.mark_delivered(bigint), public.confirm_delivery(bigint),
  public.open_dispute(bigint), public.add_funds(numeric), public.request_withdrawal(numeric, text) from public, anon;
grant execute on function public.username_available(text) to anon, authenticated;
grant execute on function public.create_listing(text, text, text, text, int, text, numeric), public.remove_listing(bigint),
  public.buy_listing(bigint), public.mark_delivered(bigint), public.confirm_delivery(bigint), public.open_dispute(bigint),
  public.add_funds(numeric), public.request_withdrawal(numeric, text) to authenticated;

-- ---------- verified stock (listed by GameMarket, delivered instantly) ----------
insert into public.listings (seller_name, game, region, title, rank, skins, price, rating, sales, status, created_at) values
 ('NeonViper','valorant','EU','Immortal 3 · 92 skins · Reaver Vandal','Immortal 3',92,560,4.9,128,'live',now()-interval '2 hours'),
 ('PixelRaid','valorant','NA','Diamond 2 · Elderflame Vandal','Diamond 2',31,185,4.8,54,'live',now()-interval '9 hours'),
 ('QuickSmurf','valorant','EU','Fresh level 20 · ranked ready','Unranked',0,25,4.6,310,'live',now()-interval '30 hours'),
 ('RiftQueen','lol','EUW','Master tier · 160 champions','Master',210,340,5.0,77,'live',now()-interval '5 hours'),
 ('BaronByte','lol','NA','Gold IV · 45 skins · handleveled','Gold IV',45,60,4.7,41,'live',now()-interval '20 hours'),
 ('LootLlama','fortnite','EU','Black Knight + Skull Trooper','Season 2 OG',140,420,4.9,96,'live',now()-interval '4 hours'),
 ('StormChaser','fortnite','NA','Chapter 1 battle passes · 210 skins','Level 350',210,150,4.8,63,'live',now()-interval '14 hours'),
 ('BusDriver','fortnite','EU','Starter account · 30 skins','Level 120',30,35,4.5,22,'live',now()-interval '40 hours'),
 ('DustTwo','csgo','EU','FACEIT level 10 · Prime','Global Elite',18,120,4.9,150,'live',now()-interval '7 hours'),
 ('AWPocalypse','csgo','NA','10 Year Veteran Coin · 2,000 hours','Supreme',25,210,4.7,38,'live',now()-interval '26 hours'),
 ('FlashOut','csgo','ASIA','Prime · 1,200 hours · clean history','Gold Nova',6,45,4.6,19,'live',now()-interval '50 hours'),
 ('PayloadPro','overwatch','EU','Grandmaster · golden weapons','Grandmaster',80,190,4.8,66,'live',now()-interval '3 hours'),
 ('NanoBoost','overwatch','NA','Top 500 · support main','Top 500',95,260,4.9,44,'live',now()-interval '12 hours'),
 ('TracerTag','overwatch','EU','Platinum · 60 legendary skins','Platinum',60,70,4.6,15,'live',now()-interval '36 hours');
