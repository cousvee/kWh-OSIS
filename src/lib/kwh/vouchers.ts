import { KwhError } from "./errors";
import { staffRpc } from "./staff";

interface ApplyResponse {
  ok: boolean;
  error?: string;
  detail?: string;
}

/**
 * Cashier redeems a code on an unpaid order. Code problems come back as
 * {ok:false,error} (so the server can log the failed attempt); we turn them
 * into KwhError so screens use the usual messageFor().
 */
export async function applyVoucher(orderId: string, code: string): Promise<void> {
  const res = await staffRpc<ApplyResponse>("apply_voucher", { p_order_id: orderId, p_code: code });
  if (!res.ok) throw new KwhError(res.error ?? "VOUCHER_INVALID", res.detail);
}

export async function removeVoucher(orderId: string): Promise<void> {
  await staffRpc("remove_voucher", { p_order_id: orderId });
}
