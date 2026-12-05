create table if not exists public.restaurant_tables (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  table_number text not null,
  seats integer not null default 2 check (seats between 1 and 30),
  is_active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(business_id,table_number)
);
alter table public.restaurant_tables enable row level security;
drop policy if exists restaurant_tables_member_select on public.restaurant_tables;
create policy restaurant_tables_member_select on public.restaurant_tables for select to authenticated
using (public.is_authorized_business_member(business_id,array['owner','admin','manager','staff']));
drop policy if exists restaurant_tables_manager_insert on public.restaurant_tables;
create policy restaurant_tables_manager_insert on public.restaurant_tables for insert to authenticated
with check (public.is_authorized_business_member(business_id,array['owner','admin','manager']));
drop policy if exists restaurant_tables_manager_update on public.restaurant_tables;
create policy restaurant_tables_manager_update on public.restaurant_tables for update to authenticated
using (public.is_authorized_business_member(business_id,array['owner','admin','manager']))
with check (public.is_authorized_business_member(business_id,array['owner','admin','manager']));
grant select,insert,update on public.restaurant_tables to authenticated;
create index if not exists restaurant_tables_business_active_idx on public.restaurant_tables(business_id,is_active,table_number);