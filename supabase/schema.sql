-- SkillBari marketplace foundation (Supabase/Postgres)
-- Run in Supabase SQL Editor. Portfolio files are public showcase assets;
-- never upload private/customer files to this bucket.

create extension if not exists pgcrypto;

create table if not exists public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  display_name text not null default '',
  bio text not null default '',
  avatar_url text,
  location text,
  is_seller boolean not null default false,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.services (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check (char_length(title) between 5 and 120),
  description text not null default '',
  category text not null,
  price_bdt integer not null check (price_bdt > 0),
  delivery_days integer not null check (delivery_days between 1 and 365),
  status text not null default 'draft' check (status in ('draft','live','paused','archived')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.portfolio_items (
  id uuid primary key default gen_random_uuid(),
  seller_id uuid not null references public.profiles(id) on delete cascade,
  title text not null check (char_length(title) between 1 and 120),
  description text not null default '',
  image_path text not null,
  project_url text,
  published boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.orders (
  id uuid primary key default gen_random_uuid(),
  buyer_id uuid not null references public.profiles(id),
  seller_id uuid not null references public.profiles(id),
  service_id uuid not null references public.services(id),
  title_snapshot text not null,
  price_bdt integer not null check (price_bdt > 0),
  requirements text not null check (char_length(trim(requirements)) > 0),
  status text not null default 'pending_payment'
    check (status in ('pending_payment','paid_mock','in_progress','delivered','revision_requested','completed','cancelled')),
  payment_mode text not null default 'mock' check (payment_mode = 'mock'),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (buyer_id <> seller_id)
);

create table if not exists public.messages (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null references public.orders(id) on delete cascade,
  sender_id uuid not null references public.profiles(id),
  body text not null check (char_length(trim(body)) between 1 and 5000),
  created_at timestamptz not null default now()
);

create table if not exists public.reviews (
  id uuid primary key default gen_random_uuid(),
  order_id uuid not null unique references public.orders(id) on delete cascade,
  buyer_id uuid not null references public.profiles(id),
  seller_id uuid not null references public.profiles(id),
  rating smallint not null check (rating between 1 and 5),
  body text not null default '' check (char_length(body) <= 2000),
  created_at timestamptz not null default now()
);

create index if not exists services_live_idx on public.services(status, created_at desc);
create index if not exists services_seller_idx on public.services(seller_id);
create index if not exists portfolio_seller_idx on public.portfolio_items(seller_id, created_at desc);
create index if not exists orders_buyer_idx on public.orders(buyer_id, created_at desc);
create index if not exists orders_seller_idx on public.orders(seller_id, created_at desc);
create index if not exists messages_order_idx on public.messages(order_id, created_at);
create index if not exists reviews_seller_idx on public.reviews(seller_id, created_at desc);

-- Automatically create a profile when an Auth user signs up.
create or replace function public.create_profile_for_new_user()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.profiles(id, display_name)
  values (new.id, coalesce(new.raw_user_meta_data ->> 'display_name', split_part(new.email, '@', 1)))
  on conflict (id) do nothing;
  return new;
end;
$$;
drop trigger if exists on_auth_user_created_profile on auth.users;
create trigger on_auth_user_created_profile after insert on auth.users
for each row execute function public.create_profile_for_new_user();

-- Snapshot the live service price/title and seller at order creation; callers
-- cannot forge the seller or price. Payments remain explicitly mock-only.
create or replace function public.prepare_marketplace_order()
returns trigger language plpgsql security definer set search_path = '' as $$
declare listing public.services%rowtype;
begin
  if auth.uid() is null or new.buyer_id <> auth.uid() then
    raise exception 'Orders must be placed by the authenticated buyer';
  end if;
  select * into listing from public.services where id = new.service_id and status = 'live';
  if not found then raise exception 'Service is not available'; end if;
  if listing.seller_id = new.buyer_id then raise exception 'You cannot order your own service'; end if;
  new.seller_id := listing.seller_id;
  new.title_snapshot := listing.title;
  new.price_bdt := listing.price_bdt;
  new.status := 'pending_payment';
  new.payment_mode := 'mock';
  return new;
end;
$$;
drop trigger if exists prepare_marketplace_order on public.orders;
create trigger prepare_marketplace_order before insert on public.orders
for each row execute function public.prepare_marketplace_order();

-- Enforce the order workflow and protect immutable order snapshots.
create or replace function public.guard_order_update()
returns trigger language plpgsql security definer set search_path = '' as $$
declare actor uuid := auth.uid();
begin
  if actor is null or actor not in (old.buyer_id, old.seller_id) then
    raise exception 'Only order participants may update this order';
  end if;
  if (new.buyer_id, new.seller_id, new.service_id, new.title_snapshot, new.price_bdt,
      new.requirements, new.payment_mode, new.created_at)
     is distinct from
     (old.buyer_id, old.seller_id, old.service_id, old.title_snapshot, old.price_bdt,
      old.requirements, old.payment_mode, old.created_at) then
    raise exception 'Order details cannot be changed after placement';
  end if;
  if new.status = old.status then return new; end if;
  if actor = old.buyer_id and old.status = 'delivered' and new.status in ('completed','revision_requested') then
    null;
  elsif actor = old.buyer_id and old.status in ('pending_payment','paid_mock','in_progress','revision_requested') and new.status = 'cancelled' then
    null;
  elsif actor = old.seller_id and ((old.status = 'paid_mock' and new.status = 'in_progress')
       or (old.status in ('in_progress','revision_requested') and new.status = 'delivered')) then
    null;
  else
    raise exception 'Invalid status transition for this participant';
  end if;
  new.updated_at := now();
  return new;
end;
$$;
drop trigger if exists guard_order_update on public.orders;
create trigger guard_order_update before update on public.orders
for each row execute function public.guard_order_update();

-- This RPC only simulates the payment state; it does not charge or move money.
create or replace function public.simulate_order_payment(order_uuid uuid)
returns public.orders language plpgsql security definer set search_path = '' as $$
declare result public.orders%rowtype;
begin
  update public.orders set status = 'paid_mock', updated_at = now()
   where id = order_uuid and buyer_id = auth.uid() and status = 'pending_payment'
   returning * into result;
  if not found then raise exception 'Order not found or payment already simulated'; end if;
  return result;
end;
$$;
revoke all on function public.simulate_order_payment(uuid) from public;
grant execute on function public.simulate_order_payment(uuid) to authenticated;

-- A review can only be created by the buyer for their completed order.
create or replace function public.validate_verified_review()
returns trigger language plpgsql security definer set search_path = '' as $$
declare ord public.orders%rowtype;
begin
  select * into ord from public.orders where id = new.order_id;
  if not found or ord.status <> 'completed' or ord.buyer_id <> auth.uid() then
    raise exception 'Reviews require your completed order';
  end if;
  new.buyer_id := ord.buyer_id;
  new.seller_id := ord.seller_id;
  return new;
end;
$$;
drop trigger if exists validate_verified_review on public.reviews;
create trigger validate_verified_review before insert on public.reviews
for each row execute function public.validate_verified_review();

alter table public.profiles enable row level security;
alter table public.services enable row level security;
alter table public.portfolio_items enable row level security;
alter table public.orders enable row level security;
alter table public.messages enable row level security;
alter table public.reviews enable row level security;

drop policy if exists "profiles are publicly readable" on public.profiles;
create policy "profiles are publicly readable" on public.profiles for select using (true);
drop policy if exists "users create own profile" on public.profiles;
create policy "users create own profile" on public.profiles for insert to authenticated with check (id = auth.uid());
drop policy if exists "users update own profile" on public.profiles;
create policy "users update own profile" on public.profiles for update to authenticated using (id = auth.uid()) with check (id = auth.uid());

drop policy if exists "live services and own listings are readable" on public.services;
create policy "live services and own listings are readable" on public.services for select using (status = 'live' or seller_id = auth.uid());
drop policy if exists "sellers create own services" on public.services;
create policy "sellers create own services" on public.services for insert to authenticated with check (seller_id = auth.uid() and exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_seller));
drop policy if exists "sellers update own services" on public.services;
create policy "sellers update own services" on public.services for update to authenticated using (seller_id = auth.uid()) with check (seller_id = auth.uid());
drop policy if exists "sellers delete own services" on public.services;
create policy "sellers delete own services" on public.services for delete to authenticated using (seller_id = auth.uid());

drop policy if exists "published portfolios and own items are readable" on public.portfolio_items;
create policy "published portfolios and own items are readable" on public.portfolio_items for select using (published or seller_id = auth.uid());
drop policy if exists "sellers create own portfolio" on public.portfolio_items;
create policy "sellers create own portfolio" on public.portfolio_items for insert to authenticated with check (seller_id = auth.uid() and exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_seller));
drop policy if exists "sellers update own portfolio" on public.portfolio_items;
create policy "sellers update own portfolio" on public.portfolio_items for update to authenticated using (seller_id = auth.uid()) with check (seller_id = auth.uid());
drop policy if exists "sellers delete own portfolio" on public.portfolio_items;
create policy "sellers delete own portfolio" on public.portfolio_items for delete to authenticated using (seller_id = auth.uid());

drop policy if exists "order participants read orders" on public.orders;
create policy "order participants read orders" on public.orders for select to authenticated using (buyer_id = auth.uid() or seller_id = auth.uid());
drop policy if exists "buyers create orders" on public.orders;
create policy "buyers create orders" on public.orders for insert to authenticated with check (buyer_id = auth.uid());
drop policy if exists "participants update orders" on public.orders;
create policy "participants update orders" on public.orders for update to authenticated using (buyer_id = auth.uid() or seller_id = auth.uid()) with check (buyer_id = auth.uid() or seller_id = auth.uid());

drop policy if exists "order participants read messages" on public.messages;
create policy "order participants read messages" on public.messages for select to authenticated using (exists (select 1 from public.orders o where o.id = order_id and auth.uid() in (o.buyer_id,o.seller_id)));
drop policy if exists "participants send messages" on public.messages;
create policy "participants send messages" on public.messages for insert to authenticated with check (sender_id = auth.uid() and exists (select 1 from public.orders o where o.id = order_id and auth.uid() in (o.buyer_id,o.seller_id) and o.status not in ('completed','cancelled')));

drop policy if exists "reviews are public" on public.reviews;
create policy "reviews are public" on public.reviews for select using (true);
drop policy if exists "buyers review completed orders" on public.reviews;
create policy "buyers review completed orders" on public.reviews for insert to authenticated with check (buyer_id = auth.uid());

-- Public showcase images only. Keep customer deliverables/private files elsewhere.
insert into storage.buckets(id, name, public, file_size_limit, allowed_mime_types)
values ('portfolio', 'portfolio', true, 10485760, array['image/jpeg','image/png','image/webp','image/gif'])
on conflict (id) do update set public = true, file_size_limit = 10485760,
  allowed_mime_types = array['image/jpeg','image/png','image/webp','image/gif'];
drop policy if exists "portfolio images are publicly viewable" on storage.objects;
create policy "portfolio images are publicly viewable" on storage.objects for select using (bucket_id = 'portfolio');
drop policy if exists "sellers upload to own portfolio folder" on storage.objects;
create policy "sellers upload to own portfolio folder" on storage.objects for insert to authenticated
with check (bucket_id = 'portfolio' and (storage.foldername(name))[1] = auth.uid()::text and exists (select 1 from public.profiles p where p.id = auth.uid() and p.is_seller));
drop policy if exists "sellers update own portfolio files" on storage.objects;
create policy "sellers update own portfolio files" on storage.objects for update to authenticated
using (bucket_id = 'portfolio' and (storage.foldername(name))[1] = auth.uid()::text)
with check (bucket_id = 'portfolio' and (storage.foldername(name))[1] = auth.uid()::text);
drop policy if exists "sellers delete own portfolio files" on storage.objects;
create policy "sellers delete own portfolio files" on storage.objects for delete to authenticated
using (bucket_id = 'portfolio' and (storage.foldername(name))[1] = auth.uid()::text);
