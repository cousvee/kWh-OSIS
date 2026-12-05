import { formatRupiah } from "./format";

export type VoucherStatus = "available" | "used" | "expired" | "inactive" | "voided";

export const VOUCHER_STATUS_LABELS: Record<VoucherStatus, string> = {
  available: "Tersedia",
  used: "Terpakai",
  expired: "Kedaluwarsa",
  inactive: "Nonaktif",
  voided: "Dibatalkan",
};

export interface VoucherBatch {
  id: string;
  label: string;
  event_name: string | null;
  discount_type: "percent" | "rupiah";
  discount_value: number;
  max_discount: number | null;
  min_spend: number;
  max_uses: number;
  expires_on: string | null;
  is_active: boolean;
  created_at: string;
}

export interface VoucherBatchSummary extends VoucherBatch {
  generated: number;
  used: number;
  remaining: number;
  discount_total: number;
  /** Largest discount one use can give; null = percent without a cap. */
  max_per_use: number | null;
  exposure_max: number | null;
  exposure_left: number | null;
}

export interface VoucherRow {
  id: string;
  serial: number;
  code: string;
  batch_id: string;
  batch_label: string;
  status: VoucherStatus;
  uses_count: number;
  max_uses: number;
  voided: boolean;
  void_note: string | null;
}

export interface VoucherUsage {
  serial: number;
  code: string;
  batch_label: string;
  customer_name: string;
  customer_class: string;
  queue_number: string;
  event_name: string;
  discount_amount: number;
  payment_status: "paid" | "unpaid";
  applied_at: string;
}

export interface GenerateResult {
  batch: VoucherBatch;
  vouchers: VoucherRow[];
}

export const serialLabel = (n: number) => `#${String(n).padStart(4, "0")}`;

/** "Diskon 50% (maks. Rp10.000)" / "Potongan Rp5.000" */
export function describeDiscount(b: Pick<VoucherBatch, "discount_type" | "discount_value" | "max_discount">): string {
  if (b.discount_type === "rupiah") return `Potongan ${formatRupiah(b.discount_value)}`;
  return `Diskon ${b.discount_value}%` + (b.max_discount ? ` (maks. ${formatRupiah(b.max_discount)})` : "");
}

export function describeConditions(b: Pick<VoucherBatch, "min_spend" | "max_uses">): string {
  const parts: string[] = [];
  if (b.min_spend > 0) parts.push(`Min. belanja ${formatRupiah(b.min_spend)}`);
  parts.push(b.max_uses === 1 ? "Sekali pakai" : `Maks. ${b.max_uses}× pemakaian`);
  return parts.join(" · ");
}

export function expiryLabel(iso: string | null): string {
  if (!iso) return "Tanpa batas waktu";
  const [y, m, d] = iso.split("-").map(Number);
  const mon = ["Jan", "Feb", "Mar", "Apr", "Mei", "Jun", "Jul", "Agu", "Sep", "Okt", "Nov", "Des"][m - 1];
  return `Berlaku s/d ${d} ${mon} ${y}`;
}
