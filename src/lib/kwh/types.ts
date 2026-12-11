export type Category = "makanan" | "minuman" | "snack" | "lainnya";
export type PaymentStatus = "unpaid" | "paid";
export type ProductionStatus =
  | "waiting"
  | "processing"
  | "ready"
  | "completed"
  | "cancelled";

export interface ActiveEvent {
  id: string;
  name: string;
  status: string;
  accepting_orders: boolean;
  /** Present after migration 005: categories the customer sees for this event. */
  active_categories?: Category[];
}

/** get_storefront (migration 005): the event and its menu in ONE request. */
export interface Storefront {
  event: ActiveEvent | null;
  menu: Product[];
}

/** Only statuses: what the live ticket polls (needs the order's secret id). */
export interface TicketStatus {
  queue_number: string;
  payment_status: PaymentStatus;
  production_status: ProductionStatus;
  /** Present after migration 004: what the ticket holder pays after any voucher. */
  total_amount?: number;
  discount_amount?: number;
  amount_due?: number;
}

/** Public pickup screen: queue numbers only. */
export interface PickupBoardData {
  event_name: string;
  preparing: string[];
  ready: string[];
}

/** Present after migration 005. The price never depends on the variant. */
export interface ProductVariant {
  id: string;
  name: string;
  available: boolean;
}

export interface Product {
  id: string;
  name: string;
  category: Category;
  price: number;
  available: boolean;
  /** Present after migration 005 (empty array = product has no variants). */
  variants?: ProductVariant[];
}

/** admin_list_menu: includes archived products and archived variants. */
export interface AdminVariant extends ProductVariant {
  archived: boolean;
}

export interface AdminProduct {
  id: string;
  name: string;
  category: Category;
  price: number;
  available: boolean;
  archived: boolean;
  variants: AdminVariant[];
}

export interface TicketItem {
  product_name: string;
  /** Present after migration 005 for lines that have a variant. */
  variant_name?: string | null;
  unit_price: number;
  quantity: number;
  subtotal: number;
}

/** Order as returned to customers by create_customer_order (server-authoritative). */
export interface Ticket {
  id: string;
  queue_number: string;
  queue_seq: number;
  customer_name: string;
  customer_class: string;
  /** Present after migration 005. */
  customer_note?: string | null;
  order_type: string;
  total_amount: number;
  payment_status: PaymentStatus;
  production_status: ProductionStatus;
  created_at: string;
  items: TicketItem[];
}

export interface CreateOrderResponse {
  replayed: boolean;
  event_name: string;
  order: Ticket;
}

export const CATEGORY_LABELS: Record<Category, string> = {
  makanan: "Makanan",
  minuman: "Minuman",
  snack: "Snack",
  lainnya: "Lainnya",
};

export const CATEGORY_ORDER: Category[] = [
  "makanan",
  "minuman",
  "snack",
  "lainnya",
];

export const PAYMENT_LABELS: Record<PaymentStatus, string> = {
  unpaid: "BELUM DIBAYAR",
  paid: "SUDAH DIBAYAR",
};

export const PRODUCTION_LABELS: Record<ProductionStatus, string> = {
  waiting: "MENUNGGU",
  processing: "DIPROSES",
  ready: "SIAP DIAMBIL",
  completed: "SELESAI",
  cancelled: "DIBATALKAN",
};
