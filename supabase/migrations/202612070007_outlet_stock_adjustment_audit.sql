create or replace function public.adjust_outlet_inventory(
 p_business_id uuid,p_outlet_id uuid,p_product_id uuid,p_quantity numeric,p_reason text
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_user uuid:=auth.uid(); v_old numeric(14,3); v_new numeric(14,3); v_delta numeric(14,3);
begin
 perform public.assert_user_outlet_access(p_business_id,p_outlet_id);
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Only owner, admin or manager can adjust stock'; end if;
 if p_quantity is null or p_quantity<0 then raise exception 'Stock quantity cannot be negative'; end if;
 if length(trim(coalesce(p_reason,'')))<3 or length(trim(p_reason))>300 then raise exception 'Enter a reason (3–300 characters)'; end if;
 perform 1 from public.products where business_id=p_business_id and id=p_product_id for update;
 if not found then raise exception 'Product not found'; end if;
 insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity_on_hand,reorder_level)
 values(p_business_id,p_outlet_id,p_product_id,0,0) on conflict do nothing;
 select quantity_on_hand into v_old from public.outlet_inventory
 where business_id=p_business_id and outlet_id=p_outlet_id and product_id=p_product_id for update;
 v_new:=p_quantity; v_delta:=v_new-v_old;
 update public.outlet_inventory set quantity_on_hand=v_new,updated_at=now()
 where business_id=p_business_id and outlet_id=p_outlet_id and product_id=p_product_id;
 update public.products set stock_quantity=greatest(0,coalesce(stock_quantity,0)+v_delta),
 status=case when greatest(0,coalesce(stock_quantity,0)+v_delta)<=0 then 'out_of_stock'
 when reorder_level>0 and greatest(0,coalesce(stock_quantity,0)+v_delta)<=reorder_level then 'low_stock' else 'active' end,
 updated_at=now() where business_id=p_business_id and id=p_product_id;
 insert into public.inventory_movements(business_id,product_id,movement_type,quantity_change,balance_after,reason,created_by,outlet_id)
 values(p_business_id,p_product_id,'adjustment',v_delta,v_new,'Outlet stock adjustment: '||trim(p_reason),v_user,p_outlet_id);
 insert into public.outlet_inventory_movements(business_id,outlet_id,product_id,movement_type,quantity_change,balance_after,reason,created_by)
 values(p_business_id,p_outlet_id,p_product_id,'adjustment',v_delta,v_new,left(trim(p_reason),300),v_user);
 return jsonb_build_object('outlet_id',p_outlet_id,'product_id',p_product_id,'previous_quantity',v_old,'quantity_on_hand',v_new,'quantity_change',v_delta);
end; $$;
revoke all on function public.adjust_outlet_inventory(uuid,uuid,uuid,numeric,text) from public,anon;
grant execute on function public.adjust_outlet_inventory(uuid,uuid,uuid,numeric,text) to authenticated;