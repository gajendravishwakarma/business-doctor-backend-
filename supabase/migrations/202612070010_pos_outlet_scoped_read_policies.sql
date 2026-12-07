create or replace function public.can_access_business_outlet(p_business_id uuid,p_outlet_id uuid)
returns boolean language plpgsql stable security definer set search_path=public,pg_temp as $$
declare v_user uuid:=auth.uid();
begin
 if v_user is null then return false; end if;
 if public.is_authorized_business_member(p_business_id,array['owner','admin']) then return true; end if;
 if not public.is_authorized_business_member(p_business_id,array['manager','staff']) then return false; end if;
 return exists(select 1 from public.outlet_members where business_id=p_business_id and outlet_id=p_outlet_id and user_id=v_user);
end; $$;
revoke all on function public.can_access_business_outlet(uuid,uuid) from public,anon;
grant execute on function public.can_access_business_outlet(uuid,uuid) to authenticated;
drop policy if exists outlet_inventory_member_read on public.outlet_inventory;
drop policy if exists outlet_inventory_member_select on public.outlet_inventory;
create policy outlet_inventory_member_select on public.outlet_inventory for select to authenticated
using(public.can_access_business_outlet(business_id,outlet_id));
drop policy if exists outlet_inventory_movements_member_read on public.outlet_inventory_movements;
create policy outlet_inventory_movements_member_read on public.outlet_inventory_movements for select to authenticated
using(public.can_access_business_outlet(business_id,outlet_id));
drop policy if exists external_pos_connections_member_read on public.external_pos_connections;
create policy external_pos_connections_member_read on public.external_pos_connections for select to authenticated
using(
 public.is_authorized_business_member(business_id,array['owner','admin'])
 or (public.is_authorized_business_member(business_id,array['manager'])
  and exists(select 1 from public.external_pos_outlet_mappings m
   where m.business_id=external_pos_connections.business_id and m.connection_id=external_pos_connections.id
   and public.can_access_business_outlet(m.business_id,m.outlet_id)))
);
drop policy if exists external_pos_outlet_mappings_member_read on public.external_pos_outlet_mappings;
create policy external_pos_outlet_mappings_member_read on public.external_pos_outlet_mappings for select to authenticated
using(public.can_access_business_outlet(business_id,outlet_id));
drop policy if exists external_pos_product_mappings_member_read on public.external_pos_product_mappings;
create policy external_pos_product_mappings_member_read on public.external_pos_product_mappings for select to authenticated
using(public.can_access_business_outlet(business_id,outlet_id));