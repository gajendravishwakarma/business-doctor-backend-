-- Restaurant KOT queue created from successful POS orders.
create table if not exists public.kitchen_tickets (
  id uuid primary key default gen_random_uuid(),
  business_id uuid not null references public.businesses(id) on delete cascade,
  order_id uuid not null references public.orders(id) on delete cascade,
  ticket_number text not null,
  order_mode text not null default 'dine_in',
  table_number text,
  guest_count integer not null default 1 check (guest_count between 1 and 100),
  kitchen_note text,
  items jsonb not null default '[]'::jsonb,
  status text not null default 'pending' check (status in ('pending','preparing','ready','served','cancelled')),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique(order_id)
);
alter table public.kitchen_tickets enable row level security;
drop policy if exists "Business members can view kitchen tickets" on public.kitchen_tickets;
create policy "Business members can view kitchen tickets" on public.kitchen_tickets for select to authenticated
using (public.is_authorized_business_member(business_id, array['owner','admin','manager','staff']));
drop policy if exists "Kitchen staff can update tickets" on public.kitchen_tickets;
create policy "Kitchen staff can update tickets" on public.kitchen_tickets for update to authenticated
using (public.is_authorized_business_member(business_id, array['owner','admin','manager','staff']))
with check (public.is_authorized_business_member(business_id, array['owner','admin','manager','staff']));
grant select, update on public.kitchen_tickets to authenticated;

create or replace function public.create_kitchen_ticket_from_pos_order()
returns trigger language plpgsql security definer set search_path=public as $$
begin
  if new.source = 'pos'
     and coalesce(new.notes,'') like '%ORDER_TYPE=%'
     and jsonb_typeof(coalesce(new.items,'[]'::jsonb)) = 'array'
     and jsonb_array_length(coalesce(new.items,'[]'::jsonb)) > 0 then
    insert into public.kitchen_tickets (business_id, order_id, ticket_number, order_mode, table_number, guest_count, kitchen_note, items)
    values (
      new.business_id, new.id, new.order_number,
      coalesce(substring(new.notes from 'ORDER_TYPE=([^;|]+)'), 'dine_in'),
      nullif(substring(new.notes from 'TABLE=([^;|]+)'), 'NA'),
      greatest(1, least(100, coalesce(nullif(substring(new.notes from 'GUESTS=([0-9]+)'), '')::integer, 1))),
      nullif(substring(new.notes from 'KITCHEN_NOTE=([^|]+)'), ''),
      new.items
    )
    on conflict (order_id) do update set items=excluded.items, updated_at=now();
  end if;
  return new;
end;
$$;
revoke all on function public.create_kitchen_ticket_from_pos_order() from public, anon, authenticated;
drop trigger if exists trg_create_kitchen_ticket_from_pos_order on public.orders;
-- POS creates the order header first, then persists order.items. Listen to both
-- events so the KOT is created only after the bill's line items are available.
create trigger trg_create_kitchen_ticket_from_pos_order after insert or update of items on public.orders
for each row execute function public.create_kitchen_ticket_from_pos_order();
create index if not exists kitchen_tickets_business_status_created_idx on public.kitchen_tickets(business_id,status,created_at);
create index if not exists order_items_order_id_idx on public.order_items(order_id);

-- POS checkout is an authenticated tenant operation, never an anonymous endpoint.
revoke all on function public.create_pos_sale(uuid, uuid, jsonb, numeric, numeric, text, text, text, text) from public, anon;
grant execute on function public.create_pos_sale(uuid, uuid, jsonb, numeric, numeric, text, text, text, text) to authenticated;
