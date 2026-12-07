import React, { useCallback, useEffect, useState } from 'react';
import * as XLSX from 'xlsx';
import { getSupabaseClient } from '../../lib/supabase';

type Props = { businessId: string; currency?: string };
type Connection = { id: string; provider_key: string; display_name: string; status: string; external_account_id?: string | null; last_synced_at?: string | null; last_error?: string | null };
type Outlet = { id:string; name:string; code:string; is_default:boolean };
type ImportedSale = { id:string; external_sale_id:string; total:number; currency:string; payment_method?:string|null; reconciliation_status:string; external_ordered_at?:string|null; received_at:string; canonical_order_id?:string|null };
type InternalOrder = { id:string; order_number:string; total:number };

const providers = [
  { group: 'Restaurant POS', values: [['petpooja','Petpooja'],['posist','Posist'],['rista','Rista']] },
  { group: 'Retail / Billing', values: [['gofrugal','GoFrugal'],['marg','Marg'],['zoho','Zoho'],['vyapar','Vyapar'],['mybillbook','myBillBook']] },
  { group: 'Other', values: [['generic_csv','Generic CSV / Excel'],['custom_api','Custom API']] },
];

export const ExternalPosPanel: React.FC<Props> = ({ businessId, currency = 'INR' }) => {
  const client = getSupabaseClient();
  const [connections,setConnections] = useState<Connection[]>([]);
  const [sales,setSales] = useState<ImportedSale[]>([]);
  const [internalOrders,setInternalOrders] = useState<InternalOrder[]>([]);
  const [matchOrderId,setMatchOrderId] = useState('');
  const [outlets,setOutlets] = useState<Outlet[]>([]);
  const [outletId,setOutletId] = useState('');
  const [provider,setProvider] = useState('petpooja');
  const [displayName,setDisplayName] = useState('');
  const [accountId,setAccountId] = useState('');
  const [selectedId,setSelectedId] = useState('');
  const [saving,setSaving] = useState(false);
  const [importing,setImporting] = useState(false);
  const [error,setError] = useState('');
  const [report,setReport] = useState<any>(null);

  const load = useCallback(async () => {
    if (!client || !businessId) return;
    const {data,error:loadError} = await client.from('external_pos_connections')
      .select('id,provider_key,display_name,status,external_account_id,last_synced_at,last_error')
      .eq('business_id',businessId).order('created_at',{ascending:false}).limit(100);
    if (loadError) { setError(loadError.message); return; }
    const rows = (data || []) as Connection[];
    setConnections(rows);
    const saleResult = await client.from('external_pos_sales_inbox').select('id,external_sale_id,total,currency,payment_method,reconciliation_status,external_ordered_at,received_at,canonical_order_id').eq('business_id',businessId).order('received_at',{ascending:false}).limit(100);
    if (saleResult.error) { setError(saleResult.error.message); return; }
    setSales((saleResult.data || []) as ImportedSale[]);
    const orderResult = await client.from('orders').select('id,order_number,total').eq('business_id',businessId).eq('source','pos').order('ordered_at',{ascending:false}).limit(100);
    if (orderResult.error) { setError(orderResult.error.message); return; }
    setInternalOrders((orderResult.data || []) as InternalOrder[]);
    const outletResult = await client.from('outlets').select('id,name,code,is_default').eq('business_id',businessId).eq('status','active').order('is_default',{ascending:false}).order('name');
    if (outletResult.error) { setError(outletResult.error.message); return; }
    const outletRows = (outletResult.data || []) as Outlet[];
    setOutlets(outletRows);
    setOutletId(current => outletRows.some(item=>item.id===current)?current:outletRows.find(item=>item.is_default)?.id || outletRows[0]?.id || '');
    setSelectedId(current => rows.some(item=>item.id===current)?current:rows[0]?.id || '');
  },[client,businessId]);

  useEffect(()=>{ void load(); },[load]);

  const register = async () => {
    if (!client || !displayName.trim()) return;
    setSaving(true); setError(''); setReport(null);
    try {
      const {data,error:rpcError} = await client.rpc('register_external_pos_connection',{
        p_business_id:businessId,p_provider:provider,p_display_name:displayName.trim(),
        p_external_account_id:accountId.trim() || null,p_outlet_id:outletId || null,p_credential_ref:null,
        p_field_mapping:{import_mode:'csv_or_provider_adapter',currency},
      });
      if (rpcError) throw rpcError;
      if (!data) throw new Error('Connection registration returned no ID.');
      setSelectedId(String(data)); setDisplayName(''); setAccountId('');
      setReport({message:'Connection profile saved. Official provider authentication and automatic sync still require that provider adapter/API access.'});
      await load();
    } catch(e:any) { setError(e?.message || 'Could not save POS connection.'); }
    finally { setSaving(false); }
  };

  const reviewSale = async (saleId:string,status:'matched'|'ignored'|'needs_review') => {
    if (!client) return;
    setError('');
    const canonicalOrderId = status==='matched'?matchOrderId.trim():null;
    if(status==='matched' && !canonicalOrderId) { setError('Enter the internal order UUID to match this imported bill.'); return; }
    const {error:reviewError}=await client.rpc('review_external_pos_sale',{p_business_id:businessId,p_external_sale_row_id:saleId,p_status:status,p_canonical_order_id:canonicalOrderId});
    if(reviewError) { setError(reviewError.message); return; }
    setMatchOrderId('');
    await load();
  };

  const importFile = async (file?: File) => {
    if (!file || !client) return;
    if (!selectedId) { setError('Create or select a POS connection first.'); return; }
    setImporting(true); setError(''); setReport(null);
    try {
      const workbook = XLSX.read(await file.arrayBuffer(),{type:'array',cellDates:true});
      const sheet = workbook.Sheets[workbook.SheetNames[0]];
      if (!sheet) throw new Error('No readable worksheet found.');
      const rows = XLSX.utils.sheet_to_json<Record<string,any>>(sheet,{defval:'',raw:false});
      if (!rows.length) throw new Error('No sales rows found.');
      if (rows.length > 1000) throw new Error('Import one batch of up to 1,000 rows at a time.');
      const pick = (row:Record<string,any>,keys:string[]) => {
        const normalized = new Map(Object.entries(row).map(([key,value])=>[key.trim().toLowerCase().replace(/[\\s-]+/g,'_'),value]));
        for (const key of keys) { const value=normalized.get(key); if(value!==undefined && value!=='') return value; }
        return '';
      };
      const sales = rows.map((row,index)=>{
        const number = (keys:string[],missingAsNull=false) => {
          const raw=String(pick(row,keys)).replace(/[,₹\\s]/g,'');
          if(!raw) return missingAsNull?null:0;
          const parsed=Number(raw);
          return Number.isFinite(parsed)?parsed:null;
        };
        const rawDate=pick(row,['ordered_at','date','bill_date','invoice_date','created_at']);
        const parsedDate=rawDate?new Date(String(rawDate)):null;
        return {
          external_sale_id:String(pick(row,['external_sale_id','sale_id','bill_no','bill_number','invoice_no','invoice_number','order_id','order_number'])).trim(),
          total:number(['total','grand_total','net_amount','amount','bill_amount'],true),
          subtotal:number(['subtotal','sub_total','gross_amount']),
          discount:number(['discount','discount_amount']),
          tax:number(['tax','gst','tax_amount','gst_amount']),
          ordered_at:parsedDate && !Number.isNaN(parsedDate.getTime())?parsedDate.toISOString():null,
          external_outlet_id:String(pick(row,['outlet_id','branch_id','store_id'])||'').trim()||null,
          payment_method:String(pick(row,['payment_method','payment_mode','tender_type'])||'').trim()||null,
          payment_status:String(pick(row,['payment_status','status'])||'').trim()||null,
          currency:String(pick(row,['currency'])||currency),
          source_row:index+2,
        };
      });
      const {data,error:rpcError}=await client.rpc('ingest_external_pos_sales',{
        p_business_id:businessId,p_connection_id:selectedId,p_source_type:'csv',p_sales:sales,
      });
      if(rpcError) throw rpcError;
      setReport(Array.isArray(data)?data[0]:data);
      await load();
    } catch(e:any) { setError(e?.message || 'Import failed.'); }
    finally { setImporting(false); }
  };

  return <section className="space-y-4 rounded-2xl border border-cyan-500/20 bg-slate-900/70 p-4">
    <div><h2 className="font-semibold text-slate-100">Connect your existing POS</h2><p className="text-[11px] text-slate-500">Keep using your current POS. CSV / Excel sales are imported to a reconciliation inbox; they do not become live orders or revenue until verified.</p></div>
    {error && <div role="alert" className="rounded-lg border border-rose-500/30 p-2 text-xs text-rose-300">{error}</div>}
    {outlets.length>0 && <label className="block max-w-sm text-xs text-slate-400">Map connection to outlet<select value={outletId} onChange={e=>setOutletId(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100">{outlets.map(item=><option key={item.id} value={item.id}>{item.name} · {item.code}{item.is_default?' (Default)':''}</option>)}</select></label>}
    <div className="grid gap-2 sm:grid-cols-2 lg:grid-cols-3">
      <label className="text-xs text-slate-400">Provider<select value={provider} onChange={e=>setProvider(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2 py-2 text-sm text-slate-100">{providers.map(group=><optgroup key={group.group} label={group.group}>{group.values.map(([value,label])=><option key={value} value={value}>{label}</option>)}</optgroup>)}</select></label>
      <label className="text-xs text-slate-400">Connection name<input value={displayName} onChange={e=>setDisplayName(e.target.value)} maxLength={120} placeholder="Main outlet POS" className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"/></label>
      <label className="text-xs text-slate-400">External account / store ID<input value={accountId} onChange={e=>setAccountId(e.target.value)} maxLength={120} placeholder="Optional provider ID" className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"/></label>
    </div>
    <div className="flex flex-wrap gap-2">
      <button type="button" onClick={()=>void register()} disabled={saving || !displayName.trim()} className="rounded-lg bg-cyan-700 px-4 py-2 text-xs font-semibold text-white disabled:opacity-40">{saving?'Saving…':'Save POS connection'}</button>
      <select aria-label="Select existing POS connection" value={selectedId} onChange={e=>setSelectedId(e.target.value)} className="min-w-[220px] rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"><option value="">Select saved connection</option>{connections.map(item=><option key={item.id} value={item.id}>{item.display_name} · {item.provider_key}</option>)}</select>
      <label className="cursor-pointer rounded-lg border border-slate-600 px-4 py-2 text-xs text-slate-200 hover:bg-slate-800">{importing?'Importing…':'Import CSV / Excel'}<input type="file" accept=".csv,.xlsx,.xls" disabled={importing || !selectedId} onChange={e=>{const file=e.target.files?.[0];if(file)void importFile(file);e.currentTarget.value='';}} className="hidden"/></label>
    </div>
    <p className="text-[10px] text-slate-500">Import headers accepted: Bill No / Invoice No / Order ID + Total / Grand Total / Net Amount. Optional columns: Date, Subtotal, Discount, GST/Tax, Payment Method, Payment Status, Outlet ID, Currency. Maximum 1,000 sales per file.</p>
    {connections.length>0 && <div className="grid gap-2 md:grid-cols-2">{connections.map(item=><div key={item.id} className="rounded-lg border border-slate-800 bg-slate-950 p-3 text-xs"><div className="flex justify-between gap-2"><b className="text-slate-200">{item.display_name}</b><span className="text-amber-300">{item.status}</span></div><p className="mt-1 text-slate-500">{item.provider_key}{item.external_account_id?' · '+item.external_account_id:''}</p><p className="mt-1 text-[10px] text-slate-600">{item.last_synced_at?'Last import: '+new Date(item.last_synced_at).toLocaleString('en-IN'):'No import yet'}</p></div>)}</div>}
    {sales.length>0 && <div className="space-y-2">
      <div className="flex flex-wrap items-center justify-between gap-2"><h3 className="text-sm font-semibold text-slate-200">Imported sales · reconciliation inbox</h3><span className="text-[10px] text-slate-500">Latest 100 records</span></div>
      <div className="overflow-x-auto rounded-lg border border-slate-800"><table className="w-full min-w-[720px] text-left text-xs"><thead className="bg-slate-950 text-slate-500"><tr><th className="p-2">External bill</th><th>Bill date</th><th>Payment</th><th className="text-right">Total</th><th>Status</th><th>Review</th></tr></thead><tbody>{sales.map(sale=><tr key={sale.id} className="border-t border-slate-800 text-slate-300"><td className="p-2 font-medium">{sale.external_sale_id}</td><td>{sale.external_ordered_at?new Date(sale.external_ordered_at).toLocaleString('en-IN'):'—'}</td><td>{sale.payment_method||'—'}</td><td className="text-right">{sale.currency} {Number(sale.total).toLocaleString('en-IN')}</td><td className="text-amber-300">{sale.reconciliation_status}</td><td><div className="flex flex-wrap gap-1">{sale.reconciliation_status!=='ignored' && <button type="button" onClick={()=>void reviewSale(sale.id,'ignored')} className="rounded border border-slate-700 px-2 py-1 text-[10px]">Ignore</button>}{sale.reconciliation_status!=='needs_review' && <button type="button" onClick={()=>void reviewSale(sale.id,'needs_review')} className="rounded border border-amber-500/30 px-2 py-1 text-[10px] text-amber-200">Review</button>}{sale.reconciliation_status!=='matched' && <button type="button" onClick={()=>void reviewSale(sale.id,'matched')} className="rounded border border-emerald-500/30 px-2 py-1 text-[10px] text-emerald-200">Match</button>}</div></td></tr>)}</tbody></table></div>
      <label className="block max-w-lg text-[10px] text-slate-500">Internal POS bill to match (bill total must be equal)<select value={matchOrderId} onChange={e=>setMatchOrderId(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-xs text-slate-100"><option value="">Choose internal bill</option>{internalOrders.map(order=><option key={order.id} value={order.id}>{order.order_number} · {currency} {Number(order.total).toLocaleString('en-IN')} · {order.id.slice(0,8)}</option>)}</select></label>
    </div>}
    {report && <div role="status" className="rounded-lg border border-emerald-500/20 bg-emerald-950/20 p-3 text-xs text-emerald-200">{report.message || 'Import complete: '+(report.inserted||0)+' new rows, '+(report.duplicates||0)+' duplicates, '+(report.rejected||0)+' rejected. Reconciliation is required before accounting import.'}</div>}
  </section>;
};
