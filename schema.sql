-- Stay Ledger database, version 2. Paste ALL of this into Supabase > SQL Editor > Run.
-- WARNING: it erases the old test records (logins are kept).
create extension if not exists btree_gist;

drop table if exists public.stock_moves, public.items, public.payments, public.bills,
  public.tenants, public.bookings, public.guests, public.units, public.properties, public.profiles cascade;

-- ---------- Staff ----------
create table public.profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  name text, email text,
  role text not null default 'pending' check (role in ('owner','manager','storekeeper','attendant','pending')),
  created_at timestamptz not null default now()
);

create or replace function public.my_role() returns text
language sql stable security definer set search_path = public as
$$ select coalesce((select role from profiles where id = auth.uid()), 'pending') $$;

create or replace function public.new_user() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  insert into profiles(id, name, email, role) values (new.id,
    coalesce(new.raw_user_meta_data->>'name', split_part(new.email,'@',1)), new.email,
    case when exists (select 1 from profiles where role='owner') then 'pending' else 'owner' end);
  return new;
end $$;
drop trigger if exists stayledger_new_user on auth.users;
create trigger stayledger_new_user after insert on auth.users for each row execute function public.new_user();

-- The oldest existing login becomes the Owner.
insert into public.profiles(id, name, email, role)
select id, split_part(email,'@',1), email,
  case when row_number() over (order by created_at) = 1 then 'owner' else 'pending' end
from auth.users;

-- ---------- Records ----------
create table public.properties (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  kind text not null check (kind in ('guest_house','rental_house')),
  address text,
  created_at timestamptz not null default now()
);
create table public.units (
  id uuid primary key default gen_random_uuid(),
  property_id uuid not null references public.properties(id) on delete cascade,
  name text not null,
  unit_type text not null,
  rate numeric not null check (rate >= 0),
  rate_unit text not null check (rate_unit in ('night','month')),
  created_at timestamptz not null default now()
);
create table public.guests (
  id uuid primary key default gen_random_uuid(),
  name text not null,
  id_no text not null unique,
  phone text not null,
  created_at timestamptz not null default now()
);
create table public.bookings (
  id uuid primary key default gen_random_uuid(),
  unit_id uuid not null references public.units(id) on delete cascade,
  guest_id uuid not null references public.guests(id) on delete restrict,
  people int not null default 1 check (people > 0),
  check_in date not null,
  check_out date not null,
  total_amount numeric not null default 0 check (total_amount >= 0),
  status text not null default 'checked_in' check (status in ('confirmed','checked_in','checked_out','cancelled')),
  created_at timestamptz not null default now(),
  check (check_out > check_in),
  constraint bookings_no_overlap_exclusion exclude using gist
    (unit_id with =, daterange(check_in, check_out) with &&) where (status <> 'cancelled')
);
create table public.tenants (
  id uuid primary key default gen_random_uuid(),
  unit_id uuid not null references public.units(id) on delete cascade,
  name text not null,
  id_no text not null,
  phone text not null,
  emergency_contact text,
  move_in date not null,
  move_out date,
  rent numeric not null check (rent >= 0),
  deposit numeric not null default 0 check (deposit >= 0),
  created_at timestamptz not null default now()
);
create unique index one_tenant_per_unit on public.tenants(unit_id) where move_out is null;
create table public.bills (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tenants(id) on delete cascade,
  period text not null check (period ~ '^\d{4}-\d{2}$'),
  kind text not null check (kind in ('rent','water','electricity','garbage')),
  amount numeric not null check (amount >= 0),
  created_at timestamptz not null default now(),
  unique (tenant_id, period, kind)
);
create table public.payments (
  id uuid primary key default gen_random_uuid(),
  booking_id uuid references public.bookings(id) on delete cascade,
  tenant_id uuid references public.tenants(id) on delete cascade,
  amount numeric not null check (amount > 0),
  method text not null,
  reference text,
  paid_on date not null default current_date,
  recorded_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  check (num_nonnulls(booking_id, tenant_id) = 1)
);
create table public.items (
  id uuid primary key default gen_random_uuid(),
  name text not null unique,
  unit text not null default 'pieces',
  low_level numeric not null default 0,
  created_at timestamptz not null default now()
);
create table public.stock_moves (
  id uuid primary key default gen_random_uuid(),
  item_id uuid not null references public.items(id) on delete cascade,
  qty numeric not null check (qty <> 0),  -- plus = received, minus = issued
  used_at text,
  note text,
  recorded_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

-- ---------- Rules enforced by the database ----------
-- An attendant cannot choose the price: it is worked out from the room rate.
create or replace function public.booking_price() returns trigger
language plpgsql security definer set search_path = public as $$
declare u units;
begin
  if my_role() <> 'attendant' then return new; end if;
  if tg_op = 'UPDATE' and new.unit_id = old.unit_id and new.check_in = old.check_in and new.check_out = old.check_out then
    new.total_amount := old.total_amount; return new;
  end if;
  select * into u from units where id = new.unit_id;
  new.total_amount := u.rate * case when u.rate_unit = 'month'
    then ceil((new.check_out - new.check_in) / 30.0) else new.check_out - new.check_in end;
  return new;
end $$;
create trigger booking_price before insert or update on public.bookings for each row execute function public.booking_price();

-- Stock can never go below zero.
create or replace function public.stock_check() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  perform 1 from items where id = new.item_id for update;
  if new.qty < 0 and coalesce((select sum(qty) from stock_moves where item_id = new.item_id), 0) + new.qty < 0 then
    raise exception 'Not enough stock for that.';
  end if;
  return new;
end $$;
create trigger stock_check before insert on public.stock_moves for each row execute function public.stock_check();

-- ---------- Who can do what ----------
do $$
declare t text;
begin
  foreach t in array array['profiles','properties','units','guests','bookings','tenants','bills','payments','items','stock_moves'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant select, insert, update, delete on public.%I to authenticated', t);
  end loop;
end $$;

create policy see on public.profiles for select to authenticated using (id = auth.uid() or my_role() = 'owner');
create policy manage on public.profiles for update to authenticated
  using (my_role() = 'owner' and id <> auth.uid()) with check (my_role() = 'owner');

create policy boss on public.properties for all to authenticated
  using (my_role() in ('owner','manager')) with check (my_role() in ('owner','manager'));
create policy staff_see on public.properties for select to authenticated
  using (my_role() = 'storekeeper' or (my_role() = 'attendant' and kind = 'guest_house'));

create policy boss on public.units for all to authenticated
  using (my_role() in ('owner','manager')) with check (my_role() in ('owner','manager'));
create policy staff_see on public.units for select to authenticated
  using (my_role() = 'storekeeper' or (my_role() = 'attendant'
    and exists (select 1 from properties p where p.id = property_id and p.kind = 'guest_house')));

do $$
declare t text;
begin
  foreach t in array array['guests','bookings'] loop
    execute format($p$create policy see on public.%I for select to authenticated using (my_role() in ('owner','manager','attendant'))$p$, t);
    execute format($p$create policy edit on public.%I for update to authenticated using (my_role() in ('owner','manager','attendant')) with check (my_role() in ('owner','manager','attendant'))$p$, t);
    execute format($p$create policy remove on public.%I for delete to authenticated using (my_role() in ('owner','manager'))$p$, t);
  end loop;
  foreach t in array array['tenants','bills'] loop
    execute format($p$create policy boss on public.%I for all to authenticated using (my_role() in ('owner','manager')) with check (my_role() in ('owner','manager'))$p$, t);
  end loop;
end $$;
create policy add on public.guests for insert to authenticated with check (my_role() in ('owner','manager','attendant'));
create policy add on public.bookings for insert to authenticated with check (
  my_role() in ('owner','manager') or (my_role() = 'attendant' and exists
    (select 1 from units u join properties p on p.id = u.property_id where u.id = unit_id and p.kind = 'guest_house')));

create policy boss on public.payments for all to authenticated
  using (my_role() in ('owner','manager')) with check (my_role() in ('owner','manager'));
create policy desk_see on public.payments for select to authenticated using (my_role() = 'attendant' and booking_id is not null);
create policy desk_add on public.payments for insert to authenticated with check (my_role() = 'attendant' and booking_id is not null);

create policy see on public.items for select to authenticated using (my_role() <> 'pending');
create policy add on public.items for insert to authenticated with check (my_role() in ('owner','manager','storekeeper'));
create policy edit on public.items for update to authenticated
  using (my_role() in ('owner','manager','storekeeper')) with check (my_role() in ('owner','manager','storekeeper'));
create policy remove on public.items for delete to authenticated using (my_role() in ('owner','manager'));

create policy see on public.stock_moves for select to authenticated using (my_role() <> 'pending');
create policy add on public.stock_moves for insert to authenticated with check (
  my_role() in ('owner','manager','storekeeper') or (my_role() = 'attendant' and qty < 0));
create policy remove on public.stock_moves for delete to authenticated using (my_role() in ('owner','manager'));
