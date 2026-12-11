import type { Product, ProductVariant } from "./types";

/** Max quantity per menu item. For items with variants this is the total across all variants. */
export const MAX_PER_ITEM = 50;

/** Cart rows by key: the variant id for variant rows, the product id for plain items. */
export type Cart = Record<string, number>;

export interface CartLine {
  key: string;
  product: Product;
  variant: ProductVariant | null;
  qty: number;
  subtotal: number;
  label: string;
}

export const hasVariants = (p: Product): boolean => (p.variants?.length ?? 0) > 0;

/** Row keys of a product, in display order. */
export function keysOf(p: Product): string[] {
  return hasVariants(p) ? p.variants!.map((v) => v.id) : [p.id];
}

/**
 * Quantities of a product's rows (aligned with keysOf). Rows that are sold out
 * count as 0, so a variant that just ran out never blocks the cap.
 */
export function rowQtys(p: Product, cart: Cart): number[] {
  if (!hasVariants(p)) return [p.available ? (cart[p.id] ?? 0) : 0];
  return p.variants!.map((v) => (p.available && v.available ? (cart[v.id] ?? 0) : 0));
}

export function clampQty(n: number, max: number): number {
  if (!Number.isFinite(n)) return 0;
  return Math.max(0, Math.min(max, Math.trunc(n)));
}

/** "−" pressed. At 0 it jumps to the highest allowed amount (requested behaviour). */
export function stepDown(value: number, max: number): number {
  return value > 0 ? value - 1 : Math.max(0, max);
}

export function stepUp(value: number, max: number): number {
  return Math.min(Math.max(0, max), value + 1);
}

/** Typed text -> digits only, no leading zeros, snapped to max. Empty text means 0. */
export function parseTyped(raw: string, max: number): { value: number; text: string } {
  const digits = raw.replace(/[^0-9]/g, "").slice(0, 3);
  if (digits === "") return { value: 0, text: "" };
  const n = Math.min(parseInt(digits, 10), Math.max(0, max));
  return { value: n, text: String(n) };
}

export interface CartSummary {
  lines: CartLine[];
  total: number;
  itemCount: number;
  /** Names of chosen items that sold out after being chosen (they are left out of the order). */
  soldOut: string[];
}

/** Turns the cart into order lines using the CURRENT menu (menu order). */
export function summarize(menu: Product[], cart: Cart): CartSummary {
  const lines: CartLine[] = [];
  const soldOut: string[] = [];
  let total = 0;
  let itemCount = 0;
  const add = (key: string, product: Product, variant: ProductVariant | null) => {
    const qty = cart[key] ?? 0;
    if (qty <= 0) return;
    const label = variant ? `${product.name} (${variant.name})` : product.name;
    if (!product.available || (variant && !variant.available)) {
      soldOut.push(label);
      return;
    }
    const subtotal = product.price * qty;
    lines.push({ key, product, variant, qty, subtotal, label });
    total += subtotal;
    itemCount += qty;
  };
  for (const p of menu) {
    if (hasVariants(p)) for (const v of p.variants!) add(v.id, p, v);
    else add(p.id, p, null);
  }
  return { lines, total, itemCount, soldOut };
}

/** Order payload for create_customer_order. */
export function toOrderItems(lines: CartLine[]): { product_id: string; variant_id?: string; quantity: number }[] {
  return lines.map((l) =>
    l.variant
      ? { product_id: l.product.id, variant_id: l.variant.id, quantity: l.qty }
      : { product_id: l.product.id, quantity: l.qty },
  );
}
