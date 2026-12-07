create or replace function public.review_external_pos_sale(
 p_business_id uuid,p_external_sale_row_id uuid,p_status text,p_canonical_order_id uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_row public.external_pos_sales_inbox%rowtype; v_order public.orders%rowtype;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Owner, admin or manager access required'; end if;
 if p_status not in ('matched','ignored','needs_review') then raise exception 'Unsupported reconciliation status'; end if;
 select * into v_row from public.external_pos_sales_inbox where id=p_external_sale_row_id and business_id=p_business_id for update;
 if not found then raise exception 'External sale not found in this business'; end if;
 if p_status='matched' then
  if p_canonical_order_id is null then raise exception 'Matching requires an internal order'; end if;
  select * into v_order from public.orders where id=p_canonical_order_id and business_id=p_business_id for update;
  if not found then raise exception 'Matching order does not belong to this business'; end if;
  if abs(coalesce(v_order.total,0)-coalesce(v_row.total,0))>0.01 then raise exception 'Bill totals do not match; review the difference before matching'; end if;
  if exists(select 1 from public.external_pos_sales_inbox where business_id=p_business_id and canonical_order_id=p_canonical_order_id and reconciliation_status='matched' and id<>p_external_sale_row_id) then
   raise exception 'This internal order is already matched to another external bill';
  end if;
 elsif p_canonical_order_id is not null then raise exception 'Only matched records can reference an internal order'; end if;
 update public.external_pos_sales_inbox set reconciliation_status=p_status,canonical_order_id=p_canonical_order_id
 where id=p_external_sale_row_id and business_id=p_business_id;
 return jsonb_build_object('success',true,'status',p_status,'external_sale_id',v_row.external_sale_id,'order_number',v_order.order_number);
end; $$;
revoke all on function public.review_external_pos_sale(uuid,uuid,text,uuid) from public,anon;
grant execute on function public.review_external_pos_sale(uuid,uuid,text,uuid) to authenticated;