import React, { useCallback, useEffect, useMemo, useRef, useState } from 'react';
import { buildPosRequestFingerprint, calculatePosTotals, classifyPosBusiness } from '../../lib/pos-utils';
import { Barcode, CheckCircle2, CreditCard, Minus, Package, Plus, ReceiptText, RefreshCw, Search, ShoppingCart, Trash2 } from 'lucide-react';
import { useBusinessStore } from '../../lib/store';
import { getSupabaseClient } from '../../lib/supabase';
import { ExternalPosPanel } from './ExternalPosPanel';
import { OfflinePosQueue } from './OfflinePosQueue';
import { OutletStockPanel } from './OutletStockPanel';

type PosProduct = {
  id: string; name: string; sku: string | null; category: string | null;
  selling_price: number; stock_quantity: number; unit_of_measure?: string | null; status?: string; kind?: 'product' | 'service'; duration_minutes?: number | null;
};
type CartLine = PosProduct & { quantity: number };
type PosOrder = {
  id: string; order_number: string; total: number; payment_status: string;
  order_status: string; ordered_at: string; source?: string;
};

const isUuid = (value: string) => /^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/i.test(value);

export const POSView: React.FC = () => {
  const { business, updateProduct } = useBusinessStore();
  const client = getSupabaseClient();
  const [products, setProducts] = useState<PosProduct[]>([]);
  const [customers, setCustomers] = useState<Array<{id:string;name:string;phone?:string|null}>>([]);
  const [recentSales, setRecentSales] = useState<PosOrder[]>([]);
  const [cart, setCart] = useState<CartLine[]>([]);
  const [query, setQuery] = useState('');
  const [customerId, setCustomerId] = useState('');
  const [paymentMethod, setPaymentMethod] = useState('cash');
  const [discount, setDiscount] = useState('0');
  const [taxRate, setTaxRate] = useState('0');
  const [notes, setNotes] = useState('');
  const [loading, setLoading] = useState(true);
  const [saving, setSaving] = useState(false);
  const [error, setError] = useState('');
  const [notice, setNotice] = useState('');
  const [lastReceipt, setLastReceipt] = useState<any>(null);
  const [orderMode, setOrderMode] = useState('dine_in');
  const [tableNumber, setTableNumber] = useState('');
  const [guestCount, setGuestCount] = useState('1');
  const [serviceChannel, setServiceChannel] = useState('walk_in');
  const [kitchenNote, setKitchenNote] = useState('');
  const [kitchenTickets, setKitchenTickets] = useState<any[]>([]);
  const [restaurantTables, setRestaurantTables] = useState<Array<{id:string;table_number:string;seats:number;is_active:boolean}>>([]);
  const [newTableNumber, setNewTableNumber] = useState('');
  const [newTableSeats, setNewTableSeats] = useState('2');
  const [tableSaving, setTableSaving] = useState(false);
  const [cancellingOrderId, setCancellingOrderId] = useState<string | null>(null);
  const [outlets, setOutlets] = useState<Array<{id:string;name:string;code:string;is_default:boolean}>>([]);
  const [selectedOutletId, setSelectedOutletId] = useState('');
  const pendingRequest = useRef<{ fingerprint: string; key: string } | null>(null);

  const currency = business.currency_symbol || '₹';
  const posMode = classifyPosBusiness(business.business_type, business.industry);
  const isRestaurant = posMode === 'restaurant';
  const isRetail = posMode === 'retail';
  const isSalon = posMode === 'salon';
  const posTitle = isRestaurant ? 'Restaurant POS & KOT' : isSalon ? 'Salon & Service Counter' : isRetail ? 'Retail POS & Checkout' : 'Business POS & Billing';
  const productHeading = isRestaurant ? 'Menu items' : isSalon ? 'Services & retail items' : isRetail ? 'Products & variants' : 'Sellable items';
  const load = useCallback(async () => {
    if (!client || !business?.id || !isUuid(business.id)) { setLoading(false); return; }
    setLoading(true); setError('');
    try {
      const [p, c, o, svc] = await Promise.all([
        client.from('products').select('id,name,sku,category,selling_price,stock_quantity,unit_of_measure,status')
          .eq('business_id', business.id).neq('status','discontinued').order('name').limit(500),
        client.from('customers').select('id,name,phone').eq('business_id', business.id).order('name').limit(500),
        client.from('orders').select('id,order_number,total,payment_status,order_status,ordered_at,source')
          .eq('business_id', business.id).eq('source','pos').order('ordered_at',{ascending:false}).limit(10),
        client.from('services').select('id,name,category,price,duration_minutes,status').eq('business_id',business.id).order('name').limit(300),
      ]);
      for (const result of [p,c,o,svc]) if (result.error) throw result.error;
      const serviceItems: PosProduct[] = (svc.data || []).filter((item:any)=>!['inactive','archived','discontinued'].includes(String(item.status||'active'))).map((item:any)=>({id:'svc-'+item.id,name:item.name,sku:'SERVICE',category:item.category||'Service',selling_price:Number(item.price||0),stock_quantity:999999,unit_of_measure:'service',status:item.status||'active',kind:'service',duration_minutes:item.duration_minutes}));
      setCustomers((c.data || []) as Array<{id:string;name:string;phone?:string|null}>);
      setRecentSales((o.data || []) as PosOrder[]);
      const outletResult = await client.from('outlets').select('id,name,code,is_default')
        .eq('business_id',business.id).eq('status','active').order('is_default',{ascending:false}).order('name');
      if (outletResult.error) throw outletResult.error;
      setOutlets(outletResult.data || []);
      const activeOutletId = (outletResult.data || []).some((x:any)=>x.id===selectedOutletId) ? selectedOutletId : outletResult.data?.find((x:any)=>x.is_default)?.id || outletResult.data?.[0]?.id || '';
      setSelectedOutletId(activeOutletId);
      const outletStock = activeOutletId ? await client.from('outlet_inventory').select('product_id,quantity_on_hand,quantity_reserved').eq('business_id',business.id).eq('outlet_id',activeOutletId) : {data:[],error:null};
      if (outletStock.error) throw outletStock.error;
      const stockByProduct = new Map((outletStock.data || []).map((row:any)=>[row.product_id,Math.max(0,Number(row.quantity_on_hand||0)-Number(row.quantity_reserved||0))]));
      setProducts([...(p.data || []).map((item:any)=>({...item,stock_quantity:stockByProduct.get(item.id) ?? 0,kind:'product' as const})),...serviceItems] as PosProduct[]);
      if (isRestaurant) {
        const [k,t] = await Promise.all([
          client.from('kitchen_tickets').select('id,ticket_number,order_mode,table_number,guest_count,kitchen_note,items,status,created_at').eq('business_id', business.id).not('status','in','(served,cancelled)').order('created_at',{ascending:true}).limit(40),
          client.from('restaurant_tables').select('id,table_number,seats,is_active').eq('business_id',business.id).eq('is_active',true).order('table_number').limit(100),
        ]);
        if (k.error) throw k.error;
        if (t.error) throw t.error;
        setKitchenTickets(k.data || []);
        setRestaurantTables(t.data || []);
      } else { setKitchenTickets([]); setRestaurantTables([]); }
    } catch (e:any) { setError(e?.message || 'POS data could not be loaded.'); }
    finally { setLoading(false); }
  }, [client, business?.id, isRestaurant, selectedOutletId]);

  useEffect(() => { void load(); }, [load]);

  const filteredProducts = useMemo(() => {
    const q = query.trim().toLowerCase();
    if (!q) return products;
    return products.filter(p => [p.name,p.sku,p.category].some(v => String(v || '').toLowerCase().includes(q)));
  }, [products,query]);

  const { subtotal, discountAmount, taxAmount, total } = calculatePosTotals(
    cart.reduce((sum,line) => sum + Number(line.selling_price) * line.quantity, 0), Number(discount), Number(taxRate)
  );

  const addToCart = (product: PosProduct) => {
    setError(''); setNotice('');
    if (product.kind !== 'service' && Number(product.stock_quantity) <= 0) { setError(product.name + ' is out of stock.'); return; }
    setCart(prev => {
      const existing = prev.find(line => line.id === product.id);
      if (existing) return prev.map(line => line.id === product.id
        ? { ...line, quantity: line.kind === 'service' ? line.quantity + 1 : Math.min(Number(line.stock_quantity), line.quantity + 1) } : line);
      return [...prev, { ...product, quantity: 1 }];
    });
  };

  const changeQuantity = (id: string, next: number) => {
    setCart(prev => prev.map(line => line.id === id
      ? { ...line, quantity: line.kind === 'service' ? Math.max(1,next||1) : Math.max(1, Math.min(Number(line.stock_quantity), next || 1)) } : line));
  };

  const saveRestaurantTable = async () => {
    const table = newTableNumber.trim();
    if (!client || !business?.id || !table) return;
    setTableSaving(true); setError('');
    const { data, error: insertError } = await client.from('restaurant_tables').insert({business_id:business.id,table_number:table,seats:Math.max(1,Math.min(30,Number(newTableSeats)||2))}).select('id,table_number,seats,is_active').single();
    if (insertError) setError(insertError.code==='23505' ? 'This table number already exists.' : 'Could not add table: '+insertError.message);
    else { setRestaurantTables(prev=>[...prev,data].sort((a,b)=>a.table_number.localeCompare(b.table_number,undefined,{numeric:true}))); setTableNumber(data.table_number); setNewTableNumber(''); setNotice('Table '+data.table_number+' added.'); }
    setTableSaving(false);
  };

  const updateKitchenStatus = async (ticketId: string, status: string) => {
    if (!client || !business?.id) return;
    const { data, error: updateError } = await client.from('kitchen_tickets').update({ status, updated_at: new Date().toISOString() }).eq('business_id', business.id).eq('id', ticketId).select('id,status').single();
    if (updateError) { setError('Kitchen ticket could not be updated: ' + updateError.message); return; }
    setKitchenTickets(prev => prev.map(ticket => ticket.id === ticketId ? { ...ticket, status: data.status } : ticket).filter(ticket => !['served','cancelled'].includes(ticket.status)));
  };


  const cancelPendingOrder = async (order: PosOrder) => {
    if (!client || !business?.id || order.payment_status !== 'pending') return;
    const reason = window.prompt('Cancellation reason (required, 3–300 characters):', 'Customer cancelled before payment');
    if (reason === null) return;
    if (reason.trim().length < 3 || reason.trim().length > 300) { setError('Enter a cancellation reason between 3 and 300 characters.'); return; }
    if (!window.confirm('Cancel ' + order.order_number + '? Its stock will be restored. Paid bills cannot be cancelled here.')) return;
    setCancellingOrderId(order.id); setError(''); setNotice('');
    try {
      const { data, error: rpcError } = await client.rpc('cancel_pos_pending_order', {
        p_business_id: business.id, p_order_id: order.id, p_reason: reason.trim(),
      });
      if (rpcError) throw rpcError;
      const result = (Array.isArray(data) ? data[0] : data) as any;
      if (!result?.cancelled) throw new Error('Cancellation response was incomplete.');
      setNotice('Bill ' + order.order_number + ' cancelled. Stock restoration and audit record saved.');
      await load();
    } catch (e:any) {
      setError(e?.message || 'Order cancellation failed. No change has been assumed.');
    } finally { setCancellingOrderId(null); }
  };

  const completeSale = async () => {
    if (!client || !isUuid(business.id)) { setError('Please sign in and select a connected business workspace.'); return; }
    if (!cart.length) { setError('Add at least one product to the cart.'); return; }
    if (paymentMethod === 'credit' && !customerId) { setError('Select a customer before recording a credit sale.'); return; }
    if (cart.some(line => line.kind !== 'service' && line.quantity > Number(line.stock_quantity))) { setError('Cart quantity exceeds available stock. Refresh stock and try again.'); return; }
    if (cart.some(line=>line.kind==='service') && cart.some(line=>line.kind!=='service')) { setError('Please bill services and stock products separately for now.'); return; }
    setSaving(true); setError(''); setNotice('');
    let saleCommitted = false;
    let offlineRpcName = '';
    let offlineRpcArgs: Record<string,any> | null = null;
    try {
      const fingerprint = buildPosRequestFingerprint({ businessId: business.id, customerId, cart, discount: discountAmount, taxRate: Number(taxRate)||0, paymentMethod, notes: notes.trim(), orderMode, tableNumber: tableNumber.trim(), guestCount, kitchenNote: kitchenNote.trim(), serviceChannel });
      if (!pendingRequest.current || pendingRequest.current.fingerprint !== fingerprint) {
        const key = typeof crypto !== 'undefined' && crypto.randomUUID ? crypto.randomUUID() : 'pos-' + Date.now() + '-' + Math.random().toString(36).slice(2);
        pendingRequest.current = { fingerprint, key };
      }
      const idempotencyKey = pendingRequest.current.key;
      const isServiceSale = cart.every(line=>line.kind==='service');
      const rpcName = isServiceSale ? 'create_pos_service_sale_for_outlet' : 'create_pos_sale_for_outlet';
      const rpcArgs = isServiceSale ? {
        p_business_id: business.id,
        p_customer_id: customerId || null,
        p_items: cart.map(line => ({ service_id: line.id.replace(/^svc-/,''), quantity: line.quantity })),
        p_payment_method: paymentMethod,
        p_idempotency_key: idempotencyKey,
        p_notes: notes.trim() || null,
        p_discount_amount: discountAmount,
        p_tax_amount: taxAmount,
        p_outlet_id: selectedOutletId || null,
      } : {
        p_business_id: business.id,
        p_customer_id: customerId || null,
        p_items: cart.map(line => ({ product_id: line.id, quantity: line.quantity })),
        p_discount_amount: discountAmount,
        p_tax_amount: taxAmount,
        p_payment_method: paymentMethod,
        p_payment_status: paymentMethod === 'credit' ? 'pending' : 'paid',
        p_idempotency_key: idempotencyKey,
        p_notes: [notes.trim(), isRestaurant ? ('ORDER_TYPE=' + orderMode + '; TABLE=' + (tableNumber.trim() || 'NA') + '; GUESTS=' + guestCount + '; KITCHEN_NOTE=' + kitchenNote.trim()) : ('CHANNEL=' + serviceChannel)].filter(Boolean).join(' | ').slice(0, 500),
        p_outlet_id: selectedOutletId || null,
      };
      offlineRpcName = rpcName;
      offlineRpcArgs = rpcArgs;
      const { data, error: rpcError } = await client.rpc(rpcName, rpcArgs);
      if (rpcError) throw rpcError;
      const result = (Array.isArray(data) ? data[0] : data) as any;
      if (!result?.order_id || !result?.order_number) throw new Error('Sale response was incomplete; check recent sales before retrying.');
      pendingRequest.current = null;
      saleCommitted = true;
      setCart([]); setDiscount('0'); setTaxRate('0'); setNotes(''); setKitchenNote('');
      const receiptItems = cart.map(line => ({ name: line.name, sku: line.kind==='service' ? 'SERVICE' : line.sku, quantity: line.quantity, unit_price: Number(line.selling_price), line_total: Number(line.selling_price) * line.quantity }));
      const selectedCustomer = customers.find(c => c.id === customerId);
      const orderContext = isRestaurant ? { order_mode: orderMode, table_number: tableNumber.trim(), guest_count: guestCount, kitchen_note: kitchenNote.trim() } : { service_channel: serviceChannel };
      setLastReceipt({ order_number: result.order_number, ordered_at: new Date().toISOString(), customer_name: selectedCustomer?.name || 'Walk-in customer', items: receiptItems, subtotal, discount: discountAmount, tax: taxAmount, total: Number(result.total), payment_method: paymentMethod, payment_status: result.payment_status, notes: notes.trim(), ...orderContext });
      const soldProductIds = cart.filter(line=>line.kind!=='service').map(line => line.id);
      if (soldProductIds.length) {
        const refreshedStock = await client.from('products').select('id,stock_quantity').eq('business_id', business.id).in('id', soldProductIds);
        if (refreshedStock.error) setError('Sale saved. Stock display refresh is pending: ' + refreshedStock.error.message);
        else (refreshedStock.data || []).forEach((row: any) => updateProduct(row.id, { stock_quantity: Number(row.stock_quantity) }));
      }
      setNotice('Sale ' + result.order_number + ' saved. Total ' + currency + Number(result.total).toLocaleString('en-IN') + '. Payment recorded as ' + result.payment_status + '.');
      await load();
    } catch (e:any) {
      if (!saleCommitted && typeof navigator !== 'undefined' && !navigator.onLine && offlineRpcName && offlineRpcArgs) {
        try {
          const key = 'business-doctor-pos-offline-v1:' + business.id;
          const queue = JSON.parse(localStorage.getItem(key) || '[]');
          queue.push({ id: typeof crypto !== 'undefined' && crypto.randomUUID ? crypto.randomUUID() : String(Date.now()), rpcName: offlineRpcName, rpcArgs: offlineRpcArgs, createdAt: new Date().toISOString() });
          localStorage.setItem(key, JSON.stringify(queue));
          setCart([]); pendingRequest.current = null;
          setNotice('Internet unavailable. Bill saved as an offline draft on this device; it is not a completed sale yet. It will sync when internet returns.');
          window.dispatchEvent(new Event('storage'));
        } catch (storageError:any) {
          setError('Internet unavailable and offline draft could not be saved on this device: ' + (storageError?.message || 'local storage unavailable'));
        }
      } else {
        setError(saleCommitted ? 'Sale was saved successfully, but a follow-up refresh failed. Check Recent POS Sales before taking any further payment. ' + (e?.message || '') : (e?.message || 'Sale could not be saved. No success has been assumed.'));
      }
    } finally { setSaving(false); }
  };

  if (!client) return <div className="rounded-2xl border border-amber-500/30 bg-amber-950/20 p-5 text-sm text-amber-200">Connect Supabase to use live POS billing.</div>;
  if (!isUuid(business.id)) return <div className="rounded-2xl border border-amber-500/30 bg-amber-950/20 p-5 text-sm text-amber-200">POS requires a verified business workspace. Please finish business onboarding first.</div>;

  return <div className="mx-auto max-w-7xl space-y-5 pb-12">
    <div className="flex flex-wrap items-center justify-between gap-3">
      <div><h1 className="flex items-center gap-2 text-xl font-bold text-slate-100"><ShoppingCart className="h-5 w-5 text-indigo-400"/> {posTitle}</h1>
        <p className="mt-1 text-xs text-slate-400">{isRestaurant ? 'Dine-in, takeaway and delivery billing with kitchen ticket details and live stock deduction.' : isSalon ? 'Counter billing for retail products and add-ons; appointments and service bookings stay in the booking workflow.' : isRetail ? 'Fast product checkout with SKU/barcode search, customer, discount and stock sync.' : 'Business-specific checkout connected to this workspace inventory.'}</p></div>
      <button onClick={() => void load()} disabled={loading} className="flex items-center gap-2 rounded-lg border border-slate-700 px-3 py-2 text-xs text-slate-300"><RefreshCw className={'h-3.5 w-3.5 '+(loading?'animate-spin':'')}/> Refresh</button>
    </div>
    {outlets.length > 0 && <div className="flex flex-wrap items-center gap-2 rounded-xl border border-slate-800 bg-slate-900/70 p-3"><label className="text-xs text-slate-400">Active branch / outlet<select value={selectedOutletId} onChange={e=>{setCart([]);setSelectedOutletId(e.target.value);}} className="ml-2 min-w-[180px] rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100">{outlets.map(outlet=><option key={outlet.id} value={outlet.id}>{outlet.name} · {outlet.code}{outlet.is_default?' (Default)':''}</option>)}</select></label><span className="text-[10px] text-slate-500">New bills and stock movements are tagged to this outlet.</span></div>}
    {error && <div role="alert" className="rounded-lg border border-rose-500/30 bg-rose-950/20 p-3 text-xs text-rose-300">{error}</div>}
    {notice && <div role="status" className="rounded-lg border border-emerald-500/30 bg-emerald-950/20 p-3 text-xs text-emerald-300"><CheckCircle2 className="mr-1 inline h-4 w-4"/>{notice}</div>}
    <div className="grid grid-cols-1 gap-4 xl:grid-cols-[minmax(0,1.4fr)_minmax(340px,0.9fr)]">
      <section className="space-y-3 rounded-2xl border border-slate-800 bg-slate-900/70 p-4">
        <div className="flex items-center justify-between"><h2 className="font-semibold text-slate-100">{productHeading}</h2><span className="text-xs text-slate-400">{filteredProducts.length} available</span></div>
        <label className="flex items-center gap-2 rounded-xl border border-slate-700 bg-slate-950 px-3 py-2"><Search className="h-4 w-4 text-slate-500"/><input value={query} onChange={e=>setQuery(e.target.value)} placeholder={isRestaurant ? 'Search menu item, item code or scan barcode…' : 'Search item, SKU or scan barcode…'} className="w-full bg-transparent text-sm text-slate-100 outline-none placeholder:text-slate-500"/><Barcode className="h-4 w-4 text-slate-500"/></label>
        {loading ? <p className="py-8 text-center text-xs text-slate-500">Loading live products…</p> : filteredProducts.length===0 ? <div className="rounded-xl border border-dashed border-slate-700 p-8 text-center text-xs text-slate-500"><Package className="mx-auto mb-2 h-6 w-6"/>No products found. Add products in Inventory & Stock first.</div> :
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3">
            {filteredProducts.map(product => <button key={product.id} onClick={()=>addToCart(product)} disabled={product.kind!=='service' && Number(product.stock_quantity)<=0} className="rounded-xl border border-slate-800 bg-slate-950/70 p-3 text-left transition hover:border-indigo-500/60 disabled:cursor-not-allowed disabled:opacity-40">
              <div className="flex items-start justify-between gap-2"><span className="line-clamp-2 text-sm font-semibold text-slate-100">{product.name}</span><Plus className="h-4 w-4 shrink-0 text-indigo-400"/></div>
              <div className="mt-2 text-sm font-bold text-indigo-300">{currency}{Number(product.selling_price||0).toLocaleString('en-IN')}</div>
              <div className="mt-1 flex justify-between gap-2 text-[11px] text-slate-500"><span>{product.sku || 'No SKU'}</span><span>{product.kind==='service' ? (product.duration_minutes ? product.duration_minutes+' min service' : 'Service') : Number(product.stock_quantity)+' '+(product.unit_of_measure || 'units')+' left'}</span></div>
            </button>)}
          </div>}
      </section>

      <section className="space-y-4 rounded-2xl border border-slate-800 bg-slate-900/70 p-4">
        <div className="flex items-center justify-between"><h2 className="flex items-center gap-2 font-semibold text-slate-100"><ReceiptText className="h-4 w-4 text-indigo-400"/> Current Bill</h2><span className="text-xs text-slate-400">{cart.length} items</span></div>
        <label className="block text-xs text-slate-400">Customer (optional for walk-in)
          <select value={customerId} onChange={e=>setCustomerId(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"><option value="">Walk-in customer</option>{customers.map(c=><option key={c.id} value={c.id}>{c.name}{c.phone?' · '+c.phone:''}</option>)}</select>
        </label>
        {isRestaurant ? <div className="space-y-3 rounded-xl border border-amber-500/20 bg-amber-950/10 p-3">
          <div className="text-xs font-semibold uppercase tracking-wide text-amber-200">Restaurant order details</div>
          <div className="grid grid-cols-3 gap-2">
            <label className="text-xs text-slate-400">Order type<select value={orderMode} onChange={e=>setOrderMode(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2 py-2 text-sm text-slate-100"><option value="dine_in">Dine-in</option><option value="takeaway">Takeaway</option><option value="delivery">Delivery</option></select></label>
            <label className="text-xs text-slate-400">Table no.<input list="restaurant-table-options" value={tableNumber} onChange={e=>setTableNumber(e.target.value)} disabled={orderMode!=='dine_in'} placeholder="T-01" maxLength={20} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2 py-2 text-sm text-slate-100 disabled:opacity-40"/><datalist id="restaurant-table-options">{restaurantTables.map(table=><option key={table.id} value={table.table_number}>{table.seats} seats</option>)}</datalist></label>
            <label className="text-xs text-slate-400">Guests<input type="number" min="1" max="100" value={guestCount} onChange={e=>setGuestCount(String(Math.max(1,Math.min(100,Number(e.target.value)||1))))} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-2 py-2 text-sm text-slate-100"/></label>
          </div>
          <label className="block text-xs text-slate-400">Kitchen / preparation note<textarea value={kitchenNote} onChange={e=>setKitchenNote(e.target.value)} maxLength={250} rows={2} placeholder="No onion, less spicy, pack separately…" className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"/></label>
          <div className="rounded-lg border border-slate-700 bg-slate-950/70 p-2">
            <p className="mb-2 text-[11px] font-semibold text-slate-300">Restaurant table setup</p>
            <div className="flex gap-2"><input value={newTableNumber} onChange={e=>setNewTableNumber(e.target.value)} maxLength={20} placeholder="Add table e.g. T-01" className="min-w-0 flex-1 rounded-lg border border-slate-700 bg-slate-900 px-2 py-2 text-xs text-slate-100"/><input type="number" min="1" max="30" value={newTableSeats} onChange={e=>setNewTableSeats(e.target.value)} aria-label="Table seats" className="w-16 rounded-lg border border-slate-700 bg-slate-900 px-2 py-2 text-xs text-slate-100"/><button type="button" onClick={()=>void saveRestaurantTable()} disabled={tableSaving||!newTableNumber.trim()} className="rounded-lg bg-amber-600 px-3 py-2 text-xs font-semibold text-white disabled:opacity-40">{tableSaving?'Saving…':'Add'}</button></div>
            <p className="mt-2 text-[10px] text-slate-500">{restaurantTables.length} active tables configured. You can also enter a temporary table number above.</p>
          </div>
          <p className="text-[10px] text-amber-200/70">Orders create kitchen tickets automatically after their line items are saved. Kitchen staff can move tickets through preparation and service states.</p>
        </div> : <label className="block text-xs text-slate-400">Sales channel<select value={serviceChannel} onChange={e=>setServiceChannel(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"><option value="walk_in">Walk-in / counter</option><option value="phone">Phone order</option><option value="online">Website / online</option><option value="marketplace">Marketplace</option><option value="whatsapp">WhatsApp</option></select></label>}
        <div className="max-h-[340px] space-y-2 overflow-y-auto">
          {cart.length===0 ? <div className="rounded-xl border border-dashed border-slate-700 p-7 text-center text-xs text-slate-500"><ShoppingCart className="mx-auto mb-2 h-6 w-6"/>Select products to start a bill</div> : cart.map(line=><div key={line.id} className="rounded-xl border border-slate-800 bg-slate-950/70 p-3">
            <div className="flex items-start justify-between gap-2"><div className="min-w-0"><p className="truncate text-sm font-medium text-slate-100">{line.name}</p><p className="text-[11px] text-slate-500">{currency}{Number(line.selling_price).toLocaleString('en-IN')} each</p></div><button aria-label={'Remove '+line.name} onClick={()=>setCart(prev=>prev.filter(x=>x.id!==line.id))} className="p-1 text-slate-500 hover:text-rose-400"><Trash2 className="h-4 w-4"/></button></div>
            <div className="mt-2 flex items-center justify-between"><div className="flex items-center gap-2"><button onClick={()=>changeQuantity(line.id,line.quantity-1)} className="rounded-lg border border-slate-700 p-1"><Minus className="h-3 w-3"/></button><span className="min-w-6 text-center text-sm tabular-nums">{line.quantity}</span><button onClick={()=>changeQuantity(line.id,line.quantity+1)} disabled={line.kind!=='service' && line.quantity>=Number(line.stock_quantity)} className="rounded-lg border border-slate-700 p-1 disabled:opacity-30"><Plus className="h-3 w-3"/></button></div><strong className="text-sm text-slate-100">{currency}{(line.quantity*Number(line.selling_price)).toLocaleString('en-IN')}</strong></div>
          </div>)}
        </div>
        <div className="grid grid-cols-2 gap-2">
          <label className="text-xs text-slate-400">Discount ({currency})<input type="number" min="0" max={subtotal} step="0.01" value={discount} onChange={e=>setDiscount(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"/></label>
          <label className="text-xs text-slate-400">Tax rate (%)<input type="number" min="0" max="100" step="0.01" value={taxRate} onChange={e=>setTaxRate(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"/></label>
        </div>
        <label className="block text-xs text-slate-400">Payment method<select value={paymentMethod} onChange={e=>setPaymentMethod(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"><option value="cash">Cash</option><option value="upi">UPI (manual confirmation)</option><option value="card">Card (manual confirmation)</option><option value="bank_transfer">Bank transfer (manual confirmation)</option><option value="credit">Customer credit / Udhaar</option></select></label>
        <label className="block text-xs text-slate-400">Notes (optional)<input value={notes} onChange={e=>setNotes(e.target.value)} maxLength={500} placeholder="Bill notes…" className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"/></label>
        <div className="space-y-1 rounded-xl bg-slate-950 p-3 text-sm">
          <div className="flex justify-between text-slate-400"><span>Subtotal</span><span>{currency}{subtotal.toLocaleString('en-IN')}</span></div>
          <div className="flex justify-between text-slate-400"><span>Discount</span><span>-{currency}{discountAmount.toLocaleString('en-IN')}</span></div>
          <div className="flex justify-between text-slate-400"><span>Tax</span><span>{currency}{taxAmount.toLocaleString('en-IN')}</span></div>
          <div className="flex justify-between border-t border-slate-800 pt-2 text-base font-bold text-slate-100"><span>Total</span><span>{currency}{total.toLocaleString('en-IN')}</span></div>
        </div>
        <button onClick={()=>void completeSale()} disabled={saving||loading||cart.length===0} className="flex w-full items-center justify-center gap-2 rounded-xl bg-indigo-600 px-4 py-3 text-sm font-bold text-white hover:bg-indigo-500 disabled:cursor-not-allowed disabled:opacity-50">{saving?<RefreshCw className="h-4 w-4 animate-spin"/>:<CreditCard className="h-4 w-4"/>}{saving?'Saving sale…':paymentMethod==='credit'?'Record credit sale':'Complete sale'}</button>
        <p className="text-[10px] leading-relaxed text-slate-500">Cash and non-cash methods are recorded as manually confirmed at the counter. This screen does not verify a UPI/bank/card payment with a payment provider. Online gateway verification is a separate integration.</p>
      </section>
    </div>
    {lastReceipt && <section className="rounded-2xl border border-emerald-500/30 bg-slate-900/70 p-4">
      <div className="mb-3 flex flex-wrap items-center justify-between gap-2"><div><h2 className="font-semibold text-slate-100">Sale receipt</h2><p className="text-xs text-slate-400">{lastReceipt.order_number} · {new Date(lastReceipt.ordered_at).toLocaleString('en-IN')}</p></div><button onClick={()=>window.print()} className="rounded-lg bg-emerald-600 px-4 py-2 text-xs font-bold text-white print:hidden">Print receipt</button></div>
      <div id="pos-print-receipt" className="rounded-xl bg-white p-5 text-slate-900">
        <div className="text-center"><h3 className="text-lg font-bold">{business.name || 'Business'}</h3><p className="text-xs">Sales receipt</p><p className="mt-2 text-sm font-semibold">{lastReceipt.order_number}</p><p className="text-xs">{new Date(lastReceipt.ordered_at).toLocaleString('en-IN')}</p></div>
        <div className="my-3 border-t border-dashed border-slate-400 pt-2 text-xs">Customer: {lastReceipt.customer_name}</div>
        <table className="w-full text-xs"><thead><tr className="border-b border-slate-300 text-left"><th className="py-2">Item</th><th>Qty</th><th className="text-right">Amount</th></tr></thead><tbody>{lastReceipt.items.map((item:any,i:number)=><tr key={i} className="border-b border-slate-200"><td className="py-2">{item.name}<div className="text-[10px]">{item.sku || ''}</div></td><td>{item.quantity}</td><td className="text-right">{currency}{Number(item.line_total).toLocaleString('en-IN')}</td></tr>)}</tbody></table>
        <div className="ml-auto mt-3 max-w-xs space-y-1 text-xs"><div className="flex justify-between"><span>Subtotal</span><span>{currency}{lastReceipt.subtotal.toLocaleString('en-IN')}</span></div><div className="flex justify-between"><span>Discount</span><span>-{currency}{lastReceipt.discount.toLocaleString('en-IN')}</span></div><div className="flex justify-between"><span>Tax</span><span>{currency}{lastReceipt.tax.toLocaleString('en-IN')}</span></div><div className="flex justify-between border-t border-slate-400 pt-2 text-sm font-bold"><span>Total</span><span>{currency}{lastReceipt.total.toLocaleString('en-IN')}</span></div></div>
        <p className="mt-4 text-center text-[10px]">Payment: {lastReceipt.payment_method} · {lastReceipt.payment_status}</p>{isRestaurant && <p className="mt-2 text-center text-[10px]">Order: {lastReceipt.order_mode} · Table: {lastReceipt.table_number || '—'} · Guests: {lastReceipt.guest_count}</p>}{isRestaurant && lastReceipt.kitchen_note && <p className="mt-2 text-xs">Kitchen note: {lastReceipt.kitchen_note}</p>}{lastReceipt.notes && <p className="mt-2 text-xs">Notes: {lastReceipt.notes}</p>}<p className="mt-4 text-center text-[10px]">Thank you for your business</p>
      </div>
      <style>{'@media print { body * { visibility: hidden !important; } #pos-print-receipt, #pos-print-receipt * { visibility: visible !important; } #pos-print-receipt { position: absolute; inset: 0; width: 100%; color: #111 !important; background: white !important; } }'}</style>
    </section>}
    <section className="rounded-2xl border border-slate-800 bg-slate-900/70 p-4">
      <div className="mb-3 flex items-center justify-between"><h2 className="font-semibold text-slate-100">Recent POS sales</h2><span className="text-xs text-slate-500">Latest 10</span></div>
      {recentSales.length===0 ? <p className="text-xs text-slate-500">No POS sales recorded yet.</p> : <div className="overflow-x-auto"><table className="w-full min-w-[560px] text-left text-xs"><thead className="text-slate-500"><tr><th className="py-2">Bill</th><th>Date</th><th>Payment</th><th>Status</th><th className="text-right">Total</th><th>Action</th></tr></thead><tbody>{recentSales.map(s=><tr key={s.id} className="border-t border-slate-800 text-slate-300"><td className="py-3 font-medium">{s.order_number}</td><td>{new Date(s.ordered_at).toLocaleString('en-IN')}</td><td>{s.payment_status}</td><td>{s.order_status}</td><td className="text-right font-semibold">{currency}{Number(s.total||0).toLocaleString('en-IN')}</td><td className="text-right">{s.payment_status==='pending' && s.order_status!=='cancelled' ? <button type="button" onClick={()=>void cancelPendingOrder(s)} disabled={cancellingOrderId===s.id} className="rounded-lg border border-rose-500/40 px-2 py-1 text-[11px] text-rose-300 disabled:opacity-50">{cancellingOrderId===s.id?'Cancelling…':'Cancel bill'}</button> : <span className="text-[10px] text-slate-500">{s.payment_status==='paid'?'Paid · refund workflow required':'—'}</span>}</td></tr>)}</tbody></table></div>}
    </section>
    <OfflinePosQueue businessId={business.id} />
    <OutletStockPanel businessId={business.id} />
    <ExternalPosPanel businessId={business.id} currency={business.currency || "INR"} />
    {isRestaurant && <section className="rounded-2xl border border-amber-500/20 bg-slate-900/70 p-4">
      <div className="mb-3 flex items-center justify-between"><div><h2 className="font-semibold text-slate-100">Kitchen Order Tickets (KOT)</h2><p className="text-[11px] text-slate-500">Live pending and preparing tickets for this restaurant</p></div><span className="rounded-full bg-amber-500/10 px-3 py-1 text-xs text-amber-200">{kitchenTickets.length} active</span></div>
      {kitchenTickets.length===0 ? <p className="text-xs text-slate-500">No active kitchen tickets. Restaurant POS bills create tickets automatically.</p> : <div className="grid gap-3 md:grid-cols-2 xl:grid-cols-3">{kitchenTickets.map(ticket=><article key={ticket.id} className="rounded-xl border border-slate-700 bg-slate-950 p-3">
        <div className="flex items-start justify-between gap-2"><div><p className="text-sm font-bold text-amber-200">{ticket.ticket_number}</p><p className="text-[11px] text-slate-500">{ticket.order_mode?.replace('_',' ')}{ticket.table_number ? ' · Table '+ticket.table_number : ''} · {ticket.guest_count} guest(s)</p></div><span className="text-[10px] text-slate-400">{new Date(ticket.created_at).toLocaleTimeString('en-IN',{hour:'2-digit',minute:'2-digit'})}</span></div>
        <div className="my-3 space-y-1 text-xs text-slate-200">{(Array.isArray(ticket.items)?ticket.items:[]).map((item:any,index:number)=><div key={index} className="flex justify-between gap-2"><span>{item.name || item.product_name || 'Menu item'}</span><b>×{item.quantity || 1}</b></div>)}</div>
        {ticket.kitchen_note && <p className="mb-3 rounded-lg bg-amber-950/30 p-2 text-xs text-amber-100">Note: {ticket.kitchen_note}</p>}
        <div className="flex items-center justify-between gap-2"><span className="text-[10px] uppercase text-slate-500">{ticket.status}</span><select aria-label={'Update kitchen ticket '+ticket.ticket_number} value={ticket.status} onChange={e=>void updateKitchenStatus(ticket.id,e.target.value)} className="rounded-lg border border-slate-700 bg-slate-900 px-2 py-2 text-xs text-slate-100"><option value="pending">Pending</option><option value="preparing">Preparing</option><option value="ready">Ready</option><option value="served">Served</option><option value="cancelled">Cancelled</option></select></div>
      </article>)}</div>}
    </section>}
  </div>;
};
