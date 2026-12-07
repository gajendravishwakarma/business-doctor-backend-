create or replace function public.register_external_pos_connection(
 p_business_id uuid,p_provider text,p_display_name text,p_external_account_id text default null,
 p_outlet_id uuid default null,p_credential_ref text default null,p_field_mapping jsonb default '{}'::jsonb
) returns uuid language plpgsql security definer set search_path=public,pg_temp as $$
declare v_id uuid; v_location_id text:=coalesce(nullif(trim(p_external_account_id),''),'default');
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Owner, admin or manager access required'; end if;
 if coalesce(length(trim(p_provider)),0)<2 or length(trim(p_provider))>80 then raise exception 'Provider key is invalid'; end if;
 if coalesce(length(trim(p_display_name)),0)<2 or length(trim(p_display_name))>120 then raise exception 'Connection name is required'; end if;
 if p_outlet_id is not null then
  if not exists(select 1 from public.outlets where id=p_outlet_id and business_id=p_business_id and status='active') then raise exception 'Outlet does not belong to this business'; end if;
  perform public.assert_user_outlet_access(p_business_id,p_outlet_id);
 end if;
 select id into v_id from public.external_pos_connections
 where business_id=p_business_id and provider_key=trim(p_provider)
 and external_account_id is not distinct from nullif(trim(p_external_account_id),'')
 order by created_at desc limit 1 for update;
 if v_id is null then
  insert into public.external_pos_connections(business_id,provider_key,display_name,external_account_id,status,capabilities,secret_ref,created_by)
  values(p_business_id,trim(p_provider),trim(p_display_name),nullif(trim(p_external_account_id),''),'pending_authorization',
   coalesce(p_field_mapping,'{}'::jsonb),nullif(trim(p_credential_ref),''),auth.uid())
  returning id into v_id;
 else
  update public.external_pos_connections set display_name=trim(p_display_name),
   capabilities=coalesce(p_field_mapping,capabilities),secret_ref=coalesce(nullif(trim(p_credential_ref),''),secret_ref),
   status=case when status='revoked' then 'pending_authorization' else status end,updated_at=now()
  where id=v_id and business_id=p_business_id;
 end if;
 if p_outlet_id is not null then
  insert into public.external_pos_outlet_mappings(business_id,connection_id,outlet_id,external_location_id,external_location_name,mapping_status)
  values(p_business_id,v_id,p_outlet_id,v_location_id,trim(p_display_name),'pending')
  on conflict(connection_id,external_location_id) do update set outlet_id=excluded.outlet_id,
   external_location_name=excluded.external_location_name,mapping_status='pending',updated_at=now();
 end if;
 return v_id;
end; $$;
revoke all on function public.register_external_pos_connection(uuid,text,text,text,uuid,text,jsonb) from public,anon;
grant execute on function public.register_external_pos_connection(uuid,text,text,text,uuid,text,jsonb) to authenticated;

create or replace function public.ingest_external_pos_sales(
 p_business_id uuid,p_connection_id uuid,p_source_type text,p_sales jsonb
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_user uuid:=auth.uid(); v_connection public.external_pos_connections%rowtype; v_batch_id uuid:=gen_random_uuid();
 v_item jsonb; v_inserted integer:=0; v_duplicates integer:=0; v_rejected integer:=0;
 v_sale_id text; v_total numeric(14,2); v_ordered_at timestamptz; v_access_outlet uuid;
begin
 if v_user is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Owner, admin or manager access required'; end if;
 if p_source_type not in ('csv','api','webhook','manual') then raise exception 'Unsupported import source'; end if;
 if p_sales is null or jsonb_typeof(p_sales)<>'array' or jsonb_array_length(p_sales)=0 then raise exception 'At least one external sale is required'; end if;
 if jsonb_array_length(p_sales)>1000 then raise exception 'Import batch limit is 1000 sales'; end if;
 select * into v_connection from public.external_pos_connections where id=p_connection_id and business_id=p_business_id for update;
 if not found then raise exception 'External POS connection not found for this business'; end if;
 if v_connection.status not in ('connected','pending_authorization','syncing') then raise exception 'External POS connection is not active'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin']) then
  select m.outlet_id into v_access_outlet from public.external_pos_outlet_mappings m
  where m.business_id=p_business_id and m.connection_id=p_connection_id and m.mapping_status<>'disabled'
   and public.can_access_business_outlet(m.business_id,m.outlet_id) limit 1;
  if v_access_outlet is null then raise exception 'Connection is not mapped to an outlet assigned to your account'; end if;
 end if;
 insert into public.external_pos_import_batches(business_id,connection_id,source_type,status,received_count)
 values(p_business_id,p_connection_id,p_source_type,'processing',jsonb_array_length(p_sales)) returning id into v_batch_id;
 for v_item in select value from jsonb_array_elements(p_sales) as x(value) loop
  begin
   v_sale_id:=nullif(trim(v_item->>'external_sale_id'),''); v_total:=nullif(v_item->>'total','')::numeric;
   v_ordered_at:=nullif(v_item->>'ordered_at','')::timestamptz;
   if v_sale_id is null or v_total is null or v_total<0 then v_rejected:=v_rejected+1; continue; end if;
   insert into public.external_pos_sales_inbox(business_id,connection_id,batch_id,external_sale_id,external_outlet_id,external_ordered_at,currency,subtotal,discount,tax,total,payment_method,payment_status,raw_payload)
   values(p_business_id,p_connection_id,v_batch_id,v_sale_id,nullif(v_item->>'external_outlet_id',''),v_ordered_at,
    coalesce(nullif(v_item->>'currency',''),'INR'),greatest(0,coalesce(nullif(v_item->>'subtotal','')::numeric,0)),
    greatest(0,coalesce(nullif(v_item->>'discount','')::numeric,0)),greatest(0,coalesce(nullif(v_item->>'tax','')::numeric,0)),
    v_total,nullif(v_item->>'payment_method',''),nullif(v_item->>'payment_status',''),v_item)
   on conflict(business_id,connection_id,external_sale_id) do nothing;
   if found then v_inserted:=v_inserted+1; else v_duplicates:=v_duplicates+1; end if;
  exception when others then v_rejected:=v_rejected+1;
  end;
 end loop;
 update public.external_pos_import_batches set inserted_count=v_inserted,duplicate_count=v_duplicates,rejected_count=v_rejected,
 status=case when v_rejected>0 and v_inserted>0 then 'partial' when v_rejected>0 and v_inserted=0 then 'failed' else 'completed' end,
 completed_at=now() where id=v_batch_id and business_id=p_business_id;
 update public.external_pos_connections set last_synced_at=now(),status='connected',last_error=null,updated_at=now()
 where id=p_connection_id and business_id=p_business_id;
 return jsonb_build_object('batch_id',v_batch_id,'received',jsonb_array_length(p_sales),'inserted',v_inserted,
 'duplicates',v_duplicates,'rejected',v_rejected,'canonical_orders_created',0,'requires_reconciliation',true);
end; $$;
revoke all on function public.ingest_external_pos_sales(uuid,uuid,text,jsonb) from public,anon;
grant execute on function public.ingest_external_pos_sales(uuid,uuid,text,jsonb) to authenticated;

create or replace function public.review_external_pos_sale(
 p_business_id uuid,p_external_sale_row_id uuid,p_status text,p_canonical_order_id uuid default null
) returns jsonb language plpgsql security definer set search_path=public,pg_temp as $$
declare v_row public.external_pos_sales_inbox%rowtype; v_order public.orders%rowtype; v_access boolean;
begin
 if auth.uid() is null then raise exception 'Authentication required'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin','manager']) then raise exception 'Owner, admin or manager access required'; end if;
 if p_status not in ('matched','ignored','needs_review') then raise exception 'Unsupported reconciliation status'; end if;
 select * into v_row from public.external_pos_sales_inbox where id=p_external_sale_row_id and business_id=p_business_id for update;
 if not found then raise exception 'External sale not found in this business'; end if;
 if not public.is_authorized_business_member(p_business_id,array['owner','admin']) then
  select exists(select 1 from public.external_pos_outlet_mappings m
   where m.business_id=p_business_id and m.connection_id=v_row.connection_id and m.mapping_status<>'disabled'
   and (v_row.external_outlet_id is null or m.external_location_id=v_row.external_outlet_id)
   and public.can_access_business_outlet(m.business_id,m.outlet_id)) into v_access;
  if not coalesce(v_access,false) then raise exception 'You are not assigned to the mapped outlet for this external bill'; end if;
 end if;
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