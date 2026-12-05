import React, { useCallback, useEffect, useMemo, useState } from 'react';
import { Barcode, CheckCircle2, CreditCard, Minus, Package, Plus, ReceiptText, RefreshCw, Search, ShoppingCart, Trash2 } from 'lucide-react';
import { useBusinessStore } from '../../lib/store';
import { getSupabaseClient } from '../../lib/supabase';

type PosProduct = {
  id: string; name: string; sku: string | null; category: string | null;
  selling_price: number; stock_quantity: number; unit_of_measure?: string | null; status?: string;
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

  const currency = business.currency_symbol || '₹';
  const load = useCallback(async () => {
    if (!client || !business?.id || !isUuid(business.id)) { setLoading(false); return; }
    setLoading(true); setError('');
    try {
      const [p, c, o] = await Promise.all([
        client.from('products').select('id,name,sku,category,selling_price,stock_quantity,unit_of_measure,status')
          .eq('business_id', business.id).neq('status','discontinued').order('name').limit(500),
        client.from('customers').select('id,name,phone').eq('business_id', business.id).order('name').limit(500),
        client.from('orders').select('id,order_number,total,payment_status,order_status,ordered_at,source')
          .eq('business_id', business.id).eq('source','pos').order('ordered_at',{ascending:false}).limit(10),
      ]);
      for (const result of [p,c,o]) if (result.error) throw result.error;
      setProducts((p.data || []) as PosProduct[]);
      setCustomers((c.data || []) as Array<{id:string;name:string;phone?:string|null}>);
      setRecentSales((o.data || []) as PosOrder[]);
    } catch (e:any) { setError(e?.message || 'POS data could not be loaded.'); }
    finally { setLoading(false); }
  }, [client, business?.id]);

  useEffect(() => { void load(); }, [load]);

  const filteredProducts = useMemo(() => {
    const q = query.trim().toLowerCase();
    if (!q) return products;
    return products.filter(p => [p.name,p.sku,p.category].some(v => String(v || '').toLowerCase().includes(q)));
  }, [products,query]);

  const subtotal = cart.reduce((sum,line) => sum + Number(line.selling_price) * line.quantity, 0);
  const discountAmount = Math.min(subtotal, Math.max(0, Number(discount) || 0));
  const taxAmount = Math.round((subtotal - discountAmount) * Math.max(0, Number(taxRate) || 0) * 100) / 10000;
  const total = Math.max(0, Math.round((subtotal - discountAmount + taxAmount) * 100) / 100);

  const addToCart = (product: PosProduct) => {
    setError(''); setNotice('');
    if (Number(product.stock_quantity) <= 0) { setError(product.name + ' is out of stock.'); return; }
    setCart(prev => {
      const existing = prev.find(line => line.id === product.id);
      if (existing) return prev.map(line => line.id === product.id
        ? { ...line, quantity: Math.min(Number(line.stock_quantity), line.quantity + 1) } : line);
      return [...prev, { ...product, quantity: 1 }];
    });
  };

  const changeQuantity = (id: string, next: number) => {
    setCart(prev => prev.map(line => line.id === id
      ? { ...line, quantity: Math.max(1, Math.min(Number(line.stock_quantity), next || 1)) } : line));
  };

  const completeSale = async () => {
    if (!client || !isUuid(business.id)) { setError('Please sign in and select a connected business workspace.'); return; }
    if (!cart.length) { setError('Add at least one product to the cart.'); return; }
    if (paymentMethod === 'credit' && !customerId) { setError('Select a customer before recording a credit sale.'); return; }
    if (cart.some(line => line.quantity > Number(line.stock_quantity))) { setError('Cart quantity exceeds available stock. Refresh stock and try again.'); return; }
    setSaving(true); setError(''); setNotice('');
    try {
      const idempotencyKey = typeof crypto !== 'undefined' && crypto.randomUUID
        ? crypto.randomUUID() : 'pos-' + Date.now() + '-' + Math.random().toString(36).slice(2);
      const { data, error: rpcError } = await client.rpc('create_pos_sale', {
        p_business_id: business.id,
        p_customer_id: customerId || null,
        p_items: cart.map(line => ({ product_id: line.id, quantity: line.quantity })),
        p_discount_amount: discountAmount,
        p_tax_amount: taxAmount,
        p_payment_method: paymentMethod,
        p_payment_status: paymentMethod === 'credit' ? 'pending' : 'paid',
        p_idempotency_key: idempotencyKey,
        p_notes: notes.trim() || null,
      });
      if (rpcError) throw rpcError;
      const result = (Array.isArray(data) ? data[0] : data) as any;
      if (!result?.order_id || !result?.order_number) throw new Error('Sale response was incomplete; check recent sales before retrying.');
      const soldProductIds = cart.map(line => line.id);
      const refreshedStock = await client.from('products').select('id,stock_quantity').eq('business_id', business.id).in('id', soldProductIds);
      if (refreshedStock.error) throw refreshedStock.error;
      (refreshedStock.data || []).forEach((row: any) => updateProduct(row.id, { stock_quantity: Number(row.stock_quantity) }));
      setNotice('Sale ' + result.order_number + ' saved. Total ' + currency + Number(result.total).toLocaleString('en-IN') + '. Payment recorded as ' + result.payment_status + '.');
      setCart([]); setDiscount('0'); setTaxRate('0'); setNotes('');
      await load();
    } catch (e:any) {
      setError(e?.message || 'Sale could not be saved. No success has been assumed.');
    } finally { setSaving(false); }
  };

  if (!client) return <div className="rounded-2xl border border-amber-500/30 bg-amber-950/20 p-5 text-sm text-amber-200">Connect Supabase to use live POS billing.</div>;
  if (!isUuid(business.id)) return <div className="rounded-2xl border border-amber-500/30 bg-amber-950/20 p-5 text-sm text-amber-200">POS requires a verified business workspace. Please finish business onboarding first.</div>;

  return <div className="mx-auto max-w-7xl space-y-5 pb-12">
    <div className="flex flex-wrap items-center justify-between gap-3">
      <div><h1 className="flex items-center gap-2 text-xl font-bold text-slate-100"><ShoppingCart className="h-5 w-5 text-indigo-400"/> Point of Sale</h1>
        <p className="mt-1 text-xs text-slate-400">Live billing connected to this business inventory. Stock is deducted in the same database transaction as the sale.</p></div>
      <button onClick={() => void load()} disabled={loading} className="flex items-center gap-2 rounded-lg border border-slate-700 px-3 py-2 text-xs text-slate-300"><RefreshCw className={'h-3.5 w-3.5 '+(loading?'animate-spin':'')}/> Refresh</button>
    </div>
    {error && <div role="alert" className="rounded-lg border border-rose-500/30 bg-rose-950/20 p-3 text-xs text-rose-300">{error}</div>}
    {notice && <div role="status" className="rounded-lg border border-emerald-500/30 bg-emerald-950/20 p-3 text-xs text-emerald-300"><CheckCircle2 className="mr-1 inline h-4 w-4"/>{notice}</div>}
    <div className="grid grid-cols-1 gap-4 xl:grid-cols-[minmax(0,1.4fr)_minmax(340px,0.9fr)]">
      <section className="space-y-3 rounded-2xl border border-slate-800 bg-slate-900/70 p-4">
        <div className="flex items-center justify-between"><h2 className="font-semibold text-slate-100">Products</h2><span className="text-xs text-slate-400">{filteredProducts.length} available</span></div>
        <label className="flex items-center gap-2 rounded-xl border border-slate-700 bg-slate-950 px-3 py-2"><Search className="h-4 w-4 text-slate-500"/><input value={query} onChange={e=>setQuery(e.target.value)} placeholder="Search product, SKU or scan barcode…" className="w-full bg-transparent text-sm text-slate-100 outline-none placeholder:text-slate-500"/><Barcode className="h-4 w-4 text-slate-500"/></label>
        {loading ? <p className="py-8 text-center text-xs text-slate-500">Loading live products…</p> : filteredProducts.length===0 ? <div className="rounded-xl border border-dashed border-slate-700 p-8 text-center text-xs text-slate-500"><Package className="mx-auto mb-2 h-6 w-6"/>No products found. Add products in Inventory & Stock first.</div> :
          <div className="grid grid-cols-1 gap-2 sm:grid-cols-2 lg:grid-cols-3">
            {filteredProducts.map(product => <button key={product.id} onClick={()=>addToCart(product)} disabled={Number(product.stock_quantity)<=0} className="rounded-xl border border-slate-800 bg-slate-950/70 p-3 text-left transition hover:border-indigo-500/60 disabled:cursor-not-allowed disabled:opacity-40">
              <div className="flex items-start justify-between gap-2"><span className="line-clamp-2 text-sm font-semibold text-slate-100">{product.name}</span><Plus className="h-4 w-4 shrink-0 text-indigo-400"/></div>
              <div className="mt-2 text-sm font-bold text-indigo-300">{currency}{Number(product.selling_price||0).toLocaleString('en-IN')}</div>
              <div className="mt-1 flex justify-between gap-2 text-[11px] text-slate-500"><span>{product.sku || 'No SKU'}</span><span>{Number(product.stock_quantity)} {product.unit_of_measure || 'units'} left</span></div>
            </button>)}
          </div>}
      </section>

      <section className="space-y-4 rounded-2xl border border-slate-800 bg-slate-900/70 p-4">
        <div className="flex items-center justify-between"><h2 className="flex items-center gap-2 font-semibold text-slate-100"><ReceiptText className="h-4 w-4 text-indigo-400"/> Current Bill</h2><span className="text-xs text-slate-400">{cart.length} items</span></div>
        <label className="block text-xs text-slate-400">Customer (optional for walk-in)
          <select value={customerId} onChange={e=>setCustomerId(e.target.value)} className="mt-1 w-full rounded-lg border border-slate-700 bg-slate-950 px-3 py-2 text-sm text-slate-100"><option value="">Walk-in customer</option>{customers.map(c=><option key={c.id} value={c.id}>{c.name}{c.phone?' · '+c.phone:''}</option>)}</select>
        </label>
        <div className="max-h-[340px] space-y-2 overflow-y-auto">
          {cart.length===0 ? <div className="rounded-xl border border-dashed border-slate-700 p-7 text-center text-xs text-slate-500"><ShoppingCart className="mx-auto mb-2 h-6 w-6"/>Select products to start a bill</div> : cart.map(line=><div key={line.id} className="rounded-xl border border-slate-800 bg-slate-950/70 p-3">
            <div className="flex items-start justify-between gap-2"><div className="min-w-0"><p className="truncate text-sm font-medium text-slate-100">{line.name}</p><p className="text-[11px] text-slate-500">{currency}{Number(line.selling_price).toLocaleString('en-IN')} each</p></div><button aria-label={'Remove '+line.name} onClick={()=>setCart(prev=>prev.filter(x=>x.id!==line.id))} className="p-1 text-slate-500 hover:text-rose-400"><Trash2 className="h-4 w-4"/></button></div>
            <div className="mt-2 flex items-center justify-between"><div className="flex items-center gap-2"><button onClick={()=>changeQuantity(line.id,line.quantity-1)} className="rounded-lg border border-slate-700 p-1"><Minus className="h-3 w-3"/></button><span className="min-w-6 text-center text-sm tabular-nums">{line.quantity}</span><button onClick={()=>changeQuantity(line.id,line.quantity+1)} disabled={line.quantity>=Number(line.stock_quantity)} className="rounded-lg border border-slate-700 p-1 disabled:opacity-30"><Plus className="h-3 w-3"/></button></div><strong className="text-sm text-slate-100">{currency}{(line.quantity*Number(line.selling_price)).toLocaleString('en-IN')}</strong></div>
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
    <section className="rounded-2xl border border-slate-800 bg-slate-900/70 p-4">
      <div className="mb-3 flex items-center justify-between"><h2 className="font-semibold text-slate-100">Recent POS sales</h2><span className="text-xs text-slate-500">Latest 10</span></div>
      {recentSales.length===0 ? <p className="text-xs text-slate-500">No POS sales recorded yet.</p> : <div className="overflow-x-auto"><table className="w-full min-w-[560px] text-left text-xs"><thead className="text-slate-500"><tr><th className="py-2">Bill</th><th>Date</th><th>Payment</th><th>Status</th><th className="text-right">Total</th></tr></thead><tbody>{recentSales.map(s=><tr key={s.id} className="border-t border-slate-800 text-slate-300"><td className="py-3 font-medium">{s.order_number}</td><td>{new Date(s.ordered_at).toLocaleString('en-IN')}</td><td>{s.payment_status}</td><td>{s.order_status}</td><td className="text-right font-semibold">{currency}{Number(s.total||0).toLocaleString('en-IN')}</td></tr>)}</tbody></table></div>}
    </section>
  </div>;
};
