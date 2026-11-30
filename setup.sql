-- Time Zone: shared shop setup for Supabase
-- Run this whole file once in: Supabase dashboard > SQL Editor > New query > Run
-- Also enable: Authentication > Sign In / Providers > Anonymous sign-ins

create table if not exists public.shops (
  id uuid primary key default gen_random_uuid(),
  created_at timestamptz default now()
);

create table if not exists public.members (
  shop_id uuid references public.shops(id) on delete cascade,
  user_id uuid not null,
  role text not null check (role in ('owner','staff')),
  primary key (shop_id, user_id)
);

create table if not exists public.shop_codes (
  shop_id uuid primary key references public.shops(id) on delete cascade,
  staff_code text unique not null,
  owner_code text unique not null
);

create table if not exists public.stations (
  shop_id uuid references public.shops(id) on delete cascade,
  id bigint,
  data jsonb not null,
  updated_at timestamptz default now(),
  primary key (shop_id, id)
);

create table if not exists public.shop_config (
  shop_id uuid primary key references public.shops(id) on delete cascade,
  rates jsonb not null default '[]'::jsonb,
  menu jsonb not null default '[]'::jsonb,
  updated_at timestamptz default now()
);

create table if not exists public.sales (
  id bigint generated always as identity primary key,
  shop_id uuid references public.shops(id) on delete cascade,
  day text not null,
  amount bigint not null default 0,
  ms bigint not null default 0,
  n int not null default 1,
  station text,
  by_user uuid default auth.uid(),
  at timestamptz default now()
);
create index if not exists sales_shop_day on public.sales (shop_id, day);

-- v3 additions (safe to re-run)
alter table public.shop_config add column if not exists names jsonb not null default '[]'::jsonb;
alter table public.sales add column if not exists tm bigint not null default 0;   -- time cost
alter table public.sales add column if not exists fd bigint not null default 0;   -- food cost
alter table public.sales add column if not exists t  bigint not null default 0;   -- end time (epoch ms)
-- old-format stations (from the previous app version) are not compatible with the new cards
delete from public.stations where not (data ? 'kind');

-- helper checks (security definer so policies do not recurse)
create or replace function public.is_member(sid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.members where shop_id = sid and user_id = auth.uid())
$$;

create or replace function public.is_owner(sid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.members where shop_id = sid and user_id = auth.uid() and role = 'owner')
$$;

-- row level security
alter table public.shops enable row level security;
alter table public.members enable row level security;
alter table public.shop_codes enable row level security;
alter table public.stations enable row level security;
alter table public.shop_config enable row level security;
alter table public.sales enable row level security;

revoke all on public.shops, public.members, public.shop_codes, public.stations, public.shop_config, public.sales from anon;

drop policy if exists mem_sel on public.members;
create policy mem_sel on public.members for select to authenticated
  using (user_id = auth.uid() or public.is_owner(shop_id));

drop policy if exists codes_sel on public.shop_codes;
create policy codes_sel on public.shop_codes for select to authenticated
  using (public.is_owner(shop_id));

drop policy if exists st_sel on public.stations;
drop policy if exists st_ins on public.stations;
drop policy if exists st_upd on public.stations;
drop policy if exists st_del on public.stations;
create policy st_sel on public.stations for select to authenticated using (public.is_member(shop_id));
create policy st_ins on public.stations for insert to authenticated with check (public.is_member(shop_id));
create policy st_upd on public.stations for update to authenticated using (public.is_member(shop_id)) with check (public.is_member(shop_id));
-- games are removed when they end, so any member (owner or staff) may delete a station row
create policy st_del on public.stations for delete to authenticated using (public.is_member(shop_id));

drop policy if exists cf_sel on public.shop_config;
drop policy if exists cf_ins on public.shop_config;
drop policy if exists cf_upd on public.shop_config;
create policy cf_sel on public.shop_config for select to authenticated using (public.is_member(shop_id));
create policy cf_ins on public.shop_config for insert to authenticated with check (public.is_member(shop_id));
create policy cf_upd on public.shop_config for update to authenticated using (public.is_member(shop_id)) with check (public.is_member(shop_id));

-- staff can add sales but never read them; only the owner can read or delete
drop policy if exists sl_sel on public.sales;
drop policy if exists sl_ins on public.sales;
drop policy if exists sl_del on public.sales;
create policy sl_sel on public.sales for select to authenticated using (public.is_owner(shop_id));
create policy sl_ins on public.sales for insert to authenticated with check (public.is_member(shop_id));
create policy sl_del on public.sales for delete to authenticated using (public.is_owner(shop_id));

-- functions called by the app
create or replace function public.new_code(n int) returns text
language sql volatile as $$
  select upper(substr(replace(gen_random_uuid()::text, '-', ''), 1, n))
$$;

create or replace function public.create_shop() returns json
language plpgsql security definer set search_path = public as $$
declare sid uuid; sc text; oc text;
begin
  if auth.uid() is null then raise exception 'auth'; end if;
  insert into public.shops default values returning id into sid;
  sc := public.new_code(10);
  oc := public.new_code(20);
  insert into public.members values (sid, auth.uid(), 'owner');
  insert into public.shop_codes values (sid, sc, oc);
  insert into public.shop_config (shop_id) values (sid);
  return json_build_object('shop_id', sid, 'staff_code', sc, 'owner_code', oc);
end $$;

create or replace function public.join_shop(c text) returns json
language plpgsql security definer set search_path = public as $$
declare r record; cc text := upper(trim(c));
begin
  if auth.uid() is null then raise exception 'auth'; end if;
  select * into r from public.shop_codes where owner_code = cc;
  if found then
    insert into public.members values (r.shop_id, auth.uid(), 'owner')
      on conflict (shop_id, user_id) do update set role = 'owner';
    return json_build_object('shop_id', r.shop_id, 'role', 'owner');
  end if;
  select * into r from public.shop_codes where staff_code = cc;
  if found then
    insert into public.members values (r.shop_id, auth.uid(), 'staff')
      on conflict (shop_id, user_id) do nothing;
    return json_build_object('shop_id', r.shop_id,
      'role', (select role from public.members where shop_id = r.shop_id and user_id = auth.uid()));
  end if;
  perform pg_sleep(1);
  raise exception 'invalid_code';
end $$;

create or replace function public.my_shop(sid uuid) returns json
language plpgsql security definer set search_path = public as $$
declare m record; sc text; oc text;
begin
  select * into m from public.members where shop_id = sid and user_id = auth.uid();
  if not found then return null; end if;
  if m.role = 'owner' then
    select staff_code, owner_code into sc, oc from public.shop_codes where shop_id = sid;
  end if;
  return json_build_object('shop_id', sid, 'role', m.role, 'staff_code', sc, 'owner_code', oc);
end $$;

create or replace function public.new_staff_code(sid uuid) returns text
language plpgsql security definer set search_path = public as $$
declare sc text := public.new_code(10);
begin
  if not public.is_owner(sid) then raise exception 'forbidden'; end if;
  update public.shop_codes set staff_code = sc where shop_id = sid;
  return sc;
end $$;

create or replace function public.revoke_staff(sid uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner(sid) then raise exception 'forbidden'; end if;
  delete from public.members where shop_id = sid and role = 'staff';
end $$;

drop function if exists public.income_days(uuid);
create function public.income_days(sid uuid)
returns table (day text, inc bigint, ms bigint, n bigint, tm bigint, fd bigint)
language plpgsql security definer set search_path = public as $$
begin
  if not public.is_owner(sid) then raise exception 'forbidden'; end if;
  return query
    select s.day, sum(s.amount)::bigint, sum(s.ms)::bigint, sum(s.n)::bigint, sum(s.tm)::bigint, sum(s.fd)::bigint
    from public.sales s where s.shop_id = sid group by s.day;
end $$;

revoke execute on function public.create_shop(), public.join_shop(text), public.my_shop(uuid),
  public.new_staff_code(uuid), public.revoke_staff(uuid), public.income_days(uuid),
  public.is_member(uuid), public.is_owner(uuid) from public, anon;
grant execute on function public.create_shop(), public.join_shop(text), public.my_shop(uuid),
  public.new_staff_code(uuid), public.revoke_staff(uuid), public.income_days(uuid),
  public.is_member(uuid), public.is_owner(uuid) to authenticated;

notify pgrst, 'reload schema';
