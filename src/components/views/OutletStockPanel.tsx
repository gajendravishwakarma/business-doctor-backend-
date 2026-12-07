import React,{useCallback,useEffect,useState} from 'react';
import {getSupabaseClient} from '../../lib/supabase';

type Outlet={id:string;name:string;code:string;is_default:boolean};
type Product={id:string;name:string;sku?:string|null};
type StockRow={id:string;product_id:string;quantity_on_hand:number;quantity_reserved:number;reorder_level:number;product?:Product};

export const OutletStockPanel:React.FC<{businessId:string}>=({businessId})=>{
 const client=getSupabaseClient();
 const [outlets,setOutlets]=useState<Outlet[]>([]);
 const [products,setProducts]=useState<Product[]>([]);
 const [rows,setRows]=useState<StockRow[]>([]);
 const [outletId,setOutletId]=useState('');
 const [productId,setProductId]=useState('');
 const [targetQuantity,setTargetQuantity]=useState('0');
 const [reason,setReason]=useState('');
 const [fromOutlet,setFromOutlet]=useState('');
 const [toOutlet,setToOutlet]=useState('');
 const [transferQty,setTransferQty]=useState('1');
 const [busy,setBusy]=useState(false);
 const [error,setError]=useState('');
 const [notice,setNotice]=useState('');

 const load=useCallback(async()=>{
  if(!client||!businessId)return;
  const [o,p]=await Promise.all([
   client.from('outlets').select('id,name,code,is_default').eq('business_id',businessId).eq('status','active').order('is_default',{ascending:false}).order('name'),
   client.from('products').select('id,name,sku').eq('business_id',businessId).neq('status','discontinued').order('name').limit(1000),
  ]);
  if(o.error||p.error){setError(o.error?.message||p.error?.message||'Could not load outlet stock setup');return;}
  const outletRows=(o.data||[]) as Outlet[];
  setOutlets(outletRows);setProducts((p.data||[]) as Product[]);
  const defaultId=outletRows.find(x=>x.is_default)?.id||outletRows[0]?.id||'';
  const otherId=outletRows.find(x=>x.id!==defaultId)?.id||'';
  setOutletId(current=>outletRows.some(x=>x.id===current)?current:defaultId);
  setFromOutlet(current=>outletRows.some(x=>x.id===current)?current:defaultId);
  setToOutlet(current=>outletRows.some(x=>x.id===current)?current:otherId);
 },[client,businessId]);

 const loadRows=useCallback(async()=>{
  if(!client||!businessId||!outletId)return;
  const {data,error:queryError}=await client.from('outlet_inventory')
   .select('id,product_id,quantity_on_hand,quantity_reserved,reorder_level,product:products(id,name,sku)')
   .eq('business_id',businessId).eq('outlet_id',outletId).order('updated_at',{ascending:false}).limit(1000);
  if(queryError){setError(queryError.message);return;}
  setRows((data||[]) as unknown as StockRow[]);
 },[client,businessId,outletId]);

 useEffect(()=>{void load();},[load]);
 useEffect(()=>{void loadRows();},[loadRows]);

 const adjust=async()=>{
  if(!client||!outletId||!productId)return;
  const qty=Number(targetQuantity);
  if(!Number.isFinite(qty)||qty<0||!reason.trim()){setError('Valid target stock quantity and reason are required.');return;}
  setBusy(true);setError('');setNotice('');
  const {data,error:rpcError}=await client.rpc('adjust_outlet_inventory',{p_business_id:businessId,p_outlet_id:outletId,p_product_id:productId,p_quantity:qty,p_reason:reason.trim()});
  if(rpcError)setError(rpcError.message);else{setNotice('Outlet stock updated: '+(data?.quantity_on_hand??qty));setReason('');await loadRows();}
  setBusy(false);
 };
 const transfer=async()=>{
  if(!client||!productId||!fromOutlet||!toOutlet)return;
  const qty=Number(transferQty);
  if(!Number.isFinite(qty)||qty<=0||!reason.trim()){setError('Valid transfer quantity and reason are required.');return;}
  setBusy(true);setError('');setNotice('');
  const {data,error:rpcError}=await client.rpc('transfer_outlet_inventory',{p_business_id:businessId,p_product_id:productId,p_from_outlet_id:fromOutlet,p_to_outlet_id:toOutlet,p_quantity:qty,p_reason:reason.trim()});
  if(rpcError)setError(rpcError.message);else{setNotice('Stock transferred. Source: '+data.source_balance+' · Destination: '+data.destination_balance);setReason('');await loadRows();}
  setBusy(false);
 };

 return <section className="space-y-3 rounded-2xl border border-violet-500/20 bg-slate-900/70 p-4">
  <div><h2 className="font-semibold text-slate-100">Branch-wise inventory</h2><p className="text-[11px] text-slate-500">Outlet stock is tracked separately. Checkout deducts from the selected outlet and from business-wide product stock atomically.</p></div>
  {error&&<p role="alert" className="rounded-lg border border-rose-500/30 p-2 text-xs text-rose-300">{error}</p>}
  {notice&&<p role="status" className="rounded-lg border border-emerald-500/20 p-2 text-xs text-emerald-300">{notice}</p>}
  <label className="block max-w-sm text-xs text-slate-400">View outlet stock<select value={outletId} onChange={e=>setOutletId(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100">{outlets.map(o=><option key={o.id} value={o.id}>{o.name} · {o.code}</option>)}</select></label>
  <div className="overflow-x-auto rounded-lg border border-slate-800"><table className="w-full min-w-[480px] text-left text-xs"><thead className="bg-slate-950 text-slate-500"><tr><th className="p-2">Product</th><th>On hand</th><th>Reserved</th><th>Available</th><th>Reorder at</th></tr></thead><tbody>{rows.map(row=><tr key={row.id} className="border-t border-slate-800 text-slate-300"><td className="p-2">{row.product?.name||row.product_id}</td><td>{Number(row.quantity_on_hand)}</td><td>{Number(row.quantity_reserved)}</td><td className="font-semibold">{Number(row.quantity_on_hand)-Number(row.quantity_reserved)}</td><td>{Number(row.reorder_level)}</td></tr>)}{!rows.length&&<tr><td colSpan={5} className="p-4 text-center text-slate-500">No outlet stock rows yet. Add opening stock or transfer stock below.</td></tr>}</tbody></table></div>
  <div className="grid gap-3 lg:grid-cols-2">
   <div className="space-y-2 rounded-xl border border-slate-800 bg-slate-950/60 p-3">
    <h3 className="text-xs font-semibold text-slate-200">Set opening / corrected stock</h3>
    <select value={productId} onChange={e=>setProductId(e.target.value)} className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"><option value="">Choose product</option>{products.map(p=><option key={p.id} value={p.id}>{p.name}{p.sku?' · '+p.sku:''}</option>)}</select>
    <input type="number" min="0" step="0.001" value={targetQuantity} onChange={e=>setTargetQuantity(e.target.value)} placeholder="Target quantity on hand" className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"/>
    <input value={reason} onChange={e=>setReason(e.target.value)} maxLength={300} placeholder="Reason (opening stock / count correction)" className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"/>
    <button type="button" onClick={()=>void adjust()} disabled={busy||!productId||!reason.trim()} className="rounded-lg bg-violet-700 px-3 py-2 text-xs font-semibold text-white disabled:opacity-40">Save stock quantity</button>
   </div>
   <div className="space-y-2 rounded-xl border border-slate-800 bg-slate-950/60 p-3">
    <h3 className="text-xs font-semibold text-slate-200">Transfer between branches</h3>
    <select value={productId} onChange={e=>setProductId(e.target.value)} className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"><option value="">Choose product</option>{products.map(p=><option key={p.id} value={p.id}>{p.name}</option>)}</select>
    <div className="grid grid-cols-2 gap-2"><select value={fromOutlet} onChange={e=>setFromOutlet(e.target.value)} className="min-w-0 rounded-lg border border-slate-700 bg-slate-950 px-2 py-2 text-xs text-slate-100">{outlets.map(o=><option key={o.id} value={o.id}>From: {o.name}</option>)}</select><select value={toOutlet} onChange={e=>setToOutlet(e.target.value)} className="min-w-0 rounded-lg border border-slate-700 bg-slate-950 px-2 py-2 text-xs text-slate-100">{outlets.map(o=><option key={o.id} value={o.id}>To: {o.name}</option>)}</select></div>
    <input type="number" min="0.001" step="0.001" value={transferQty} onChange={e=>setTransferQty(e.target.value)} className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"/>
    <input value={reason} onChange={e=>setReason(e.target.value)} maxLength={300} placeholder="Transfer reason" className="w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"/>
    <button type="button" onClick={()=>void transfer()} disabled={busy||!productId||!fromOutlet||!toOutlet||fromOutlet===toOutlet||!reason.trim()} className="rounded-lg border border-violet-500/40 px-3 py-2 text-xs text-violet-200 disabled:opacity-40">Transfer stock</button>
   </div>
  </div>
 </section>;
};
