export type PosBusinessMode = 'restaurant' | 'salon' | 'retail' | 'general';

export function classifyPosBusiness(businessType?: string | null, industry?: string | null): PosBusinessMode {
  const value = [businessType, industry].filter(Boolean).join(' ').toLowerCase();
  if (/restaurant|cafe|café|food|cloud kitchen|hotel|bakery|qsr|quick service/.test(value)) return 'restaurant';
  if (/salon|spa|beauty|barber|wellness|clinic/.test(value)) return 'salon';
  if (/retail|fashion|apparel|clothing|grocery|supermarket|store|ecommerce|e-commerce|wholesale/.test(value)) return 'retail';
  return 'general';
}

export function calculatePosTotals(subtotal: number, discount: number, taxRatePercent: number) {
  const safeSubtotal = Math.max(0, Number(subtotal) || 0);
  const discountAmount = Math.min(safeSubtotal, Math.max(0, Number(discount) || 0));
  const taxAmount = Math.round((safeSubtotal - discountAmount) * Math.max(0, Number(taxRatePercent) || 0)) / 100;
  const total = Math.max(0, Math.round((safeSubtotal - discountAmount + taxAmount) * 100) / 100);
  return { subtotal: safeSubtotal, discountAmount, taxAmount, total };
}

export function buildPosRequestFingerprint(input: {
  businessId: string; customerId: string; cart: Array<{id:string;quantity:number}>;
  discount: number; taxRate: number; paymentMethod: string; notes: string;
  orderMode?: string; tableNumber?: string; guestCount?: string; kitchenNote?: string;
  serviceChannel?: string;
}): string {
  return JSON.stringify({
    businessId: input.businessId, customerId: input.customerId,
    cart: [...input.cart].map(item=>({id:item.id,quantity:item.quantity})).sort((a,b)=>a.id.localeCompare(b.id)),
    discount: input.discount, taxRate: input.taxRate, paymentMethod: input.paymentMethod,
    notes: input.notes, orderMode: input.orderMode || '', tableNumber: input.tableNumber || '',
    guestCount: input.guestCount || '', kitchenNote: input.kitchenNote || '',
    serviceChannel: input.serviceChannel || '',
  });
}
