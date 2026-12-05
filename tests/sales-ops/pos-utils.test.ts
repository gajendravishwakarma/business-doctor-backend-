import { describe, expect, it } from 'vitest';
import { buildPosRequestFingerprint, calculatePosTotals, classifyPosBusiness } from '../../src/lib/pos-utils';

describe('POS calculation and business routing', () => {
  it('calculates subtotal, flat discount and percentage tax', () => {
    expect(calculatePosTotals(1000,100,18)).toEqual({subtotal:1000,discountAmount:100,taxAmount:162,total:1062});
  });
  it('caps discount at subtotal and never returns negative totals', () => {
    expect(calculatePosTotals(100,500,18)).toEqual({subtotal:100,discountAmount:100,taxAmount:0,total:0});
  });
  it('routes restaurants, salons and retail businesses to their workflows', () => {
    expect(classifyPosBusiness('Food & Beverage','Restaurant')).toBe('restaurant');
    expect(classifyPosBusiness('Beauty','Salon')).toBe('salon');
    expect(classifyPosBusiness('Fashion','Retail')).toBe('retail');
    expect(classifyPosBusiness('Other','Consulting')).toBe('general');
  });
  it('produces the same retry fingerprint for identical carts independent of line order', () => {
    const base={businessId:'biz-1',customerId:'cust-1',cart:[{id:'b',quantity:1},{id:'a',quantity:2}],discount:5,taxRate:5,paymentMethod:'cash',notes:'',orderMode:'dine_in',tableNumber:'T1',guestCount:'2'};
    const swapped={...base,cart:[...base.cart].reverse()};
    expect(buildPosRequestFingerprint(base)).toBe(buildPosRequestFingerprint(swapped));
    expect(buildPosRequestFingerprint(base)).not.toBe(buildPosRequestFingerprint({...base,tableNumber:'T2'}));
  });
});
