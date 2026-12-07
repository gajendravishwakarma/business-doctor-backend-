create or replace function public.adjust_outlet_inventory(
 p_business_id uuid,p_outlet_id uuid,p_product_id uuid,p_quantity numeric,p_reason text
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_user uuid:=auth.uid(); v_old numeric(14,3); v_new numeric(14,3); v_delta numeric(14,3); v_reserved numeric(14,3); v_global numeric(14,3);
begin
 perform public.assert_user_outlet_access(p_business_id,p_outlet_id);
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Only owner, admin or manager can adjust stock'; end if;
 if p_quantity is null or p_quantity<0 then raise exception 'Stock quantity cannot be negative'; end if;
 if length(trim(coalesce(p_reason,'')))<3 or length(trim(p_reason))>300 then raise exception 'Enter a reason (3–300 characters)'; end if;
 perform 1 from public.products where business_id=p_business_id and id=p_product_id for update;
 if not found then raise exception 'Product not found'; end if;
 insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity_on_hand,reorder_level)
 values(p_business_id,p_outlet_id,p_product_id,0,0) on conflict do nothing;
 select quantity_on_hand,quantity_reserved into v_old,v_reserved from public.outlet_inventory
 where business_id=p_business_id and outlet_id=p_outlet_id and product_id=p_product_id for update;
 select stock_quantity into v_global from public.products where business_id=p_business_id and id=p_product_id for update;
 v_new:=p_quantity; v_delta:=v_new-v_old;
 if v_new<coalesce(v_reserved,0) then raise exception 'Target stock cannot be lower than reserved quantity'; end if;
 if coalesce(v_global,0)+v_delta<0 then raise exception 'Adjustment would make business-wide stock negative'; end if;
 update public.outlet_inventory set quantity_on_hand=v_new,updated_at=now()
 where business_id=p_business_id and outlet_id=p_outlet_id and product_id=p_product_id;
 update public.products set stock_quantity=stock_quantity+v_delta,
 status=case when stock_quantity+v_delta<=0 then 'out_of_stock'
 when reorder_level>0 and stock_quantity+v_delta<=reorder_level then 'low_stock' else 'active' end,
 updated_at=now() where business_id=p_business_id and id=p_product_id returning stock_quantity into v_global;
 insert into public.inventory_movements(business_id,product_id,movement_type,quantity_change,balance_after,reason,created_by,outlet_id)
 values(p_business_id,p_product_id,'adjustment',v_delta,v_new,'Outlet stock adjustment: '||trim(p_reason),v_user,p_outlet_id);
 insert into public.outlet_inventory_movements(business_id,outlet_id,product_id,movement_type,quantity_change,balance_after,reason,created_by)
 values(p_business_id,p_outlet_id,p_product_id,'adjustment',v_delta,v_new,left(trim(p_reason),300),v_user);
 return jsonb_build_object('outlet_id',p_outlet_id,'product_id',p_product_id,'previous_quantity',v_old,'quantity_on_hand',v_new,'quantity_change',v_delta);
end; $$;
revoke all on function public.adjust_outlet_inventory(uuid,uuid,uuid,numeric,text) from public,anon;
grant execute on function public.adjust_outlet_inventory(uuid,uuid,uuid,numeric,text) to authenticated;

create or replace function public.transfer_outlet_inventory(
 p_business_id uuid,p_product_id uuid,p_from_outlet_id uuid,p_to_outlet_id uuid,p_quantity numeric,p_reason text
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_from numeric(14,3); v_to numeric(14,3); v_reserved numeric(14,3);
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Owner, admin or manager access required'; end if;
 perform public.assert_user_outlet_access(p_business_id,p_from_outlet_id);
 perform public.assert_user_outlet_access(p_business_id,p_to_outlet_id);
 if p_quantity is null or p_quantity<=0 then raise exception 'Transfer quantity must be greater than zero'; end if;
 if p_from_outlet_id=p_to_outlet_id then raise exception 'Source and destination outlets must differ'; end if;
 if coalesce(length(trim(p_reason)),0)<3 then raise exception 'Transfer reason is required'; end if;
 if (select count(*) from public.outlets where business_id=p_business_id and status='active' and id in (p_from_outlet_id,p_to_outlet_id))<>2 then raise exception 'Both outlets must be active in this business'; end if;
 if not exists(select 1 from public.products where id=p_product_id and business_id=p_business_id) then raise exception 'Product not found in this business'; end if;
 insert into public.outlet_inventory(business_id,outlet_id,product_id,quantity_on_hand)
 values(p_business_id,p_from_outlet_id,p_product_id,0),(p_business_id,p_to_outlet_id,p_product_id,0) on conflict do nothing;
 perform 1 from public.outlet_inventory where business_id=p_business_id and product_id=p_product_id and outlet_id in (p_from_outlet_id,p_to_outlet_id) order by outlet_id for update;
 select quantity_on_hand,quantity_reserved into v_from,v_reserved from public.outlet_inventory where business_id=p_business_id and outlet_id=p_from_outlet_id and product_id=p_product_id;
 select quantity_on_hand into v_to from public.outlet_inventory where business_id=p_business_id and outlet_id=p_to_outlet_id and product_id=p_product_id;
 if v_from-coalesce(v_reserved,0)<p_quantity then raise exception 'Insufficient available stock at source outlet'; end if;
 update public.outlet_inventory set quantity_on_hand=quantity_on_hand-p_quantity,updated_at=now() where business_id=p_business_id and outlet_id=p_from_outlet_id and product_id=p_product_id returning quantity_on_hand into v_from;
 update public.outlet_inventory set quantity_on_hand=quantity_on_hand+p_quantity,updated_at=now() where business_id=p_business_id and outlet_id=p_to_outlet_id and product_id=p_product_id returning quantity_on_hand into v_to;
 insert into public.outlet_inventory_movements(business_id,outlet_id,product_id,movement_type,quantity_change,balance_after,reason,created_by)
 values(p_business_id,p_from_outlet_id,p_product_id,'transfer_out',-p_quantity,v_from,left(trim(p_reason),300),auth.uid()),
 (p_business_id,p_to_outlet_id,p_product_id,'transfer_in',p_quantity,v_to,left(trim(p_reason),300),auth.uid());
 return jsonb_build_object('success',true,'source_balance',v_from,'destination_balance',v_to);
end; $$;
revoke all on function public.transfer_outlet_inventory(uuid,uuid,uuid,uuid,numeric,text) from public,anon;
grant execute on function public.transfer_outlet_inventory(uuid,uuid,uuid,uuid,numeric,text) to authenticated;

create or replace function public.create_pos_sale_for_outlet(
 p_business_id uuid,p_customer_id uuid,p_items jsonb,p_discount_amount numeric default 0,
 p_tax_amount numeric default 0,p_payment_method text default 'cash',p_payment_status text default 'paid',
 p_idempotency_key text default null,p_notes text default null,p_outlet_id uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_result jsonb; v_order_id uuid; v_outlet_id uuid:=p_outlet_id; v_existing_outlet uuid; v_item jsonb;
 v_product_id uuid; v_qty numeric(14,3); v_balance numeric(14,3); v_reserved numeric(14,3);
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager','staff']) then raise exception 'Business access required'; end if;
 if v_outlet_id is not null and not exists(select 1 from public.outlets where id=v_outlet_id and business_id=p_business_id and status='active') then raise exception 'Selected outlet is not active in this business'; end if;
 if v_outlet_id is null then select id into v_outlet_id from public.outlets where business_id=p_business_id and is_default=true and status='active' limit 1; end if;
 if v_outlet_id is not null then perform public.assert_user_outlet_access(p_business_id,v_outlet_id); end if;
 v_result:=public.create_pos_sale(p_business_id,p_customer_id,p_items,p_discount_amount,p_tax_amount,p_payment_method,p_payment_status,p_idempotency_key,p_notes);
 v_order_id:=(v_result->>'order_id')::uuid;
 select outlet_id into v_existing_outlet from public.orders where id=v_order_id and business_id=p_business_id for update;
 if v_existing_outlet is not null and v_outlet_id is not null and v_existing_outlet<>v_outlet_id then raise exception 'Idempotency key was already used for a different outlet'; end if;
 update public.orders set outlet_id=coalesce(outlet_id,v_outlet_id) where id=v_order_id and business_id=p_business_id;
 update public.inventory_movements set outlet_id=coalesce(outlet_id,v_outlet_id) where business_id=p_business_id and reference_id=v_order_id;
 if coalesce((v_result->>'idempotent_replay')::boolean,false)=false and v_outlet_id is not null then
  for v_item in select value from jsonb_array_elements(p_items) as x(value) loop
   v_product_id:=(v_item->>'product_id')::uuid; v_qty:=(v_item->>'quantity')::numeric;
   select quantity_on_hand,quantity_reserved into v_balance,v_reserved from public.outlet_inventory where business_id=p_business_id and outlet_id=v_outlet_id and product_id=v_product_id for update;
   if not found or coalesce(v_balance,0)-coalesce(v_reserved,0)<v_qty then raise exception 'Insufficient outlet stock for product %; sale rolled back',v_product_id; end if;
   update public.outlet_inventory set quantity_on_hand=quantity_on_hand-v_qty,updated_at=now() where business_id=p_business_id and outlet_id=v_outlet_id and product_id=v_product_id returning quantity_on_hand into v_balance;
   insert into public.outlet_inventory_movements(business_id,outlet_id,product_id,movement_type,quantity_change,balance_after,reference_id,reason,created_by)
   values(p_business_id,v_outlet_id,v_product_id,'sale',-v_qty,v_balance,v_order_id,'POS sale '||(v_result->>'order_number'),auth.uid());
  end loop;
 end if;
 return v_result||jsonb_build_object('outlet_id',v_outlet_id);
end; $$;
revoke all on function public.create_pos_sale_for_outlet(uuid,uuid,jsonb,numeric,numeric,text,text,text,text,uuid) from public,anon;
grant execute on function public.create_pos_sale_for_outlet(uuid,uuid,jsonb,numeric,numeric,text,text,text,text,uuid) to authenticated;

create or replace function public.create_pos_service_sale_for_outlet(
 p_business_id uuid,p_customer_id uuid,p_items jsonb,p_payment_method text,p_idempotency_key text,
 p_notes text,p_discount_amount numeric,p_tax_amount numeric,p_outlet_id uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_result jsonb; v_order_id uuid; v_outlet_id uuid:=p_outlet_id; v_existing_outlet uuid;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager','staff']) then raise exception 'Business access required'; end if;
 if v_outlet_id is not null and not exists(select 1 from public.outlets where id=v_outlet_id and business_id=p_business_id and status='active') then raise exception 'Selected outlet is not active in this business'; end if;
 if v_outlet_id is null then select id into v_outlet_id from public.outlets where business_id=p_business_id and is_default=true and status='active' limit 1; end if;
 if v_outlet_id is not null then perform public.assert_user_outlet_access(p_business_id,v_outlet_id); end if;
 v_result:=public.create_pos_service_sale_v2(p_business_id,p_customer_id,p_items,p_payment_method,p_idempotency_key,p_notes,p_discount_amount,p_tax_amount);
 v_order_id:=(v_result->>'order_id')::uuid;
 select outlet_id into v_existing_outlet from public.orders where id=v_order_id and business_id=p_business_id for update;
 if v_existing_outlet is not null and v_outlet_id is not null and v_existing_outlet<>v_outlet_id then raise exception 'Idempotency key was already used for a different outlet'; end if;
 update public.orders set outlet_id=coalesce(outlet_id,v_outlet_id) where id=v_order_id and business_id=p_business_id;
 return v_result||jsonb_build_object('outlet_id',v_outlet_id);
end; $$;
revoke all on function public.create_pos_service_sale_for_outlet(uuid,uuid,jsonb,text,text,text,numeric,numeric,uuid) from public,anon;
grant execute on function public.create_pos_service_sale_for_outlet(uuid,uuid,jsonb,text,text,text,numeric,numeric,uuid) to authenticated;