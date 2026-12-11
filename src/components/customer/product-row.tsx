"use client";

import { memo } from "react";
import { formatRupiah } from "@/lib/kwh/format";
import { MAX_PER_ITEM, hasVariants, keysOf } from "@/lib/kwh/cart";
import type { Product } from "@/lib/kwh/types";
import { QtyControl } from "./qty-control";

interface ProductRowProps {
  product: Product;
  /** Quantities of this product's rows, aligned with keysOf(product). */
  qtys: number[];
  disabled: boolean;
  onSet: (key: string, qty: number) => void;
}

const SoldOut = () => <span className="shrink-0 font-bold text-destructive">Habis</span>;

function sameQtys(a: number[], b: number[]): boolean {
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i++) if (a[i] !== b[i]) return false;
  return true;
}

/** One menu item: a plain stepper, or one stepper per variant under the item. */
function ProductRowView({ product, qtys, disabled, onSet }: ProductRowProps) {
  const header = (
    <div className="flex items-center justify-between gap-3">
      <div className="min-w-0">
        <p className="wrap-break-word text-lg font-semibold leading-snug">{product.name}</p>
        <p className="font-semibold tabular-nums text-soga">{formatRupiah(product.price)}</p>
      </div>
    </div>
  );

  if (!hasVariants(product)) {
    const qty = qtys[0] ?? 0;
    return (
      <li className="flex items-center justify-between gap-3 border-b py-3 last:border-b-0">
        <div className="min-w-0">
          <p className="wrap-break-word text-lg font-semibold leading-snug">{product.name}</p>
          <p className="font-semibold tabular-nums text-soga">{formatRupiah(product.price)}</p>
        </div>
        {product.available ? (
          <QtyControl value={qty} max={MAX_PER_ITEM} onChange={(n) => onSet(product.id, n)} label={product.name} disabled={disabled} />
        ) : (
          <SoldOut />
        )}
      </li>
    );
  }

  const keys = keysOf(product);
  const total = qtys.reduce((s, n) => s + n, 0);
  return (
    <li className="border-b py-3 last:border-b-0">
      {header}
      <ul className="mt-2 space-y-2 border-l-2 border-primary/30 pl-3">
        {product.variants!.map((v, i) => {
          const ok = product.available && v.available;
          const max = MAX_PER_ITEM - (total - (qtys[i] ?? 0));
          return (
            <li key={v.id} className="flex items-center justify-between gap-3">
              <span className="min-w-0 wrap-break-word text-base">{v.name}</span>
              {ok ? (
                <QtyControl value={qtys[i] ?? 0} max={max} onChange={(n) => onSet(keys[i], n)} label={`${product.name} (${v.name})`} disabled={disabled} />
              ) : (
                <SoldOut />
              )}
            </li>
          );
        })}
      </ul>
      <p className="mt-2 text-sm text-muted-foreground" aria-live="polite">
        {total >= MAX_PER_ITEM
          ? `Maksimal ${MAX_PER_ITEM} tercapai`
          : total > 0
            ? `${total} dari maksimal ${MAX_PER_ITEM}`
            : "Pilih jumlah untuk tiap varian"}
      </p>
    </li>
  );
}

/** Re-renders only when this item, its quantities or the busy flag change (typing in the form never touches it). */
export const ProductRow = memo(
  ProductRowView,
  (a, b) => a.product === b.product && a.disabled === b.disabled && a.onSet === b.onSet && sameQtys(a.qtys, b.qtys),
);
