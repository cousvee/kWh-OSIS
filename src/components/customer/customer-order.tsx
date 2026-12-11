"use client";

import { useCallback, useEffect, useId, useMemo, useRef, useState } from "react";
import dynamic from "next/dynamic";
import { cn } from "@/lib/utils";
import { callRpc } from "@/lib/kwh/rpc";
import { KwhError, messageFor } from "@/lib/kwh/errors";
import { formatRupiah } from "@/lib/kwh/format";
import { MAX_PER_ITEM, rowQtys, summarize, toOrderItems, type Cart } from "@/lib/kwh/cart";
import {
  clearPending,
  clearSavedTicket,
  loadPending,
  loadSavedTicket,
  newIdempotencyKey,
  savePending,
  saveTicket,
} from "@/lib/kwh/idempotency";
import {
  CATEGORY_LABELS,
  CATEGORY_ORDER,
  type ActiveEvent,
  type Category,
  type CreateOrderResponse,
  type Product,
  type Storefront,
  type Ticket,
} from "@/lib/kwh/types";
import { unlockAudio } from "@/lib/kwh/sound";
import { ProductRow } from "./product-row";

// The ticket screen is only needed after an order exists, so it is not part of the first download.
const QueueTicket = dynamic(() => import("./queue-ticket").then((m) => m.QueueTicket), {
  loading: () => <p className="kwh-customer flex-1 bg-background p-8 text-center text-muted-foreground">Memuat tiket…</p>,
});

const POLL_MS = 15000;
const NOTE_MAX = 200;
const REFRESH_ON = new Set(["PRODUCT_UNAVAILABLE", "PRODUCT_NOT_FOUND", "NO_ACTIVE_EVENT", "EVENT_CLOSED", "ORDERS_PAUSED", "CATEGORY_CLOSED", "VARIANT_REQUIRED"]);
const fieldClass = "min-h-14 w-full rounded-xl border bg-background px-4 text-lg focus-visible:outline-2 focus-visible:outline-primary";

interface SavedTicket {
  ticket: Ticket;
  eventName: string;
}

export function CustomerOrder({ initial }: { initial?: Storefront | null }) {
  const uid = useId();
  const [event, setEvent] = useState<ActiveEvent | null | undefined>(initial ? initial.event : undefined); // undefined = loading
  const [menu, setMenu] = useState<Product[] | null>(initial ? initial.menu : null);
  const [loadError, setLoadError] = useState<string | null>(null);
  const lastSig = useRef<string | null>(initial ? JSON.stringify(initial) : null);
  const inFlight = useRef(false);

  const [category, setCategory] = useState<Category | null>(null);
  const [cart, setCart] = useState<Cart>({});
  const [name, setName] = useState("");
  const [klass, setKlass] = useState("");
  const [note, setNote] = useState("");
  const [fieldError, setFieldError] = useState<{ name?: string; klass?: string }>({});
  const [formError, setFormError] = useState<string | null>(null);
  const [submitting, setSubmitting] = useState(false);
  const submitLock = useRef(false);

  const [saved, setSaved] = useState<SavedTicket | null>(null);

  // Restore a ticket after an accidental refresh so the customer never loses their number.
  useEffect(() => {
    const t = loadSavedTicket<SavedTicket>();
    if (t?.ticket?.queue_number) setSaved(t);
  }, []);

  // One request for event + menu. State only changes when the answer changed, so a quiet poll costs no re-render.
  const refresh = useCallback(async () => {
    if (inFlight.current) return;
    inFlight.current = true;
    try {
      const sf = await callRpc<Storefront>("get_storefront");
      const sig = JSON.stringify(sf);
      if (sig !== lastSig.current) {
        lastSig.current = sig;
        setEvent(sf.event ?? null);
        setMenu(Array.isArray(sf.menu) ? sf.menu : []);
      }
      setLoadError(null);
    } catch (e) {
      setLoadError(messageFor(e));
    } finally {
      inFlight.current = false;
    }
  }, []);

  // Refresh once on load, then lightly while visible. Paused while the ticket is shown.
  useEffect(() => {
    if (saved) return;
    void refresh();
    const tick = () => {
      if (document.visibilityState === "visible") void refresh();
    };
    const id = window.setInterval(tick, POLL_MS);
    document.addEventListener("visibilitychange", tick);
    return () => {
      window.clearInterval(id);
      document.removeEventListener("visibilitychange", tick);
    };
  }, [refresh, saved]);

  const categories = useMemo(() => {
    const present = new Set((menu ?? []).map((p) => p.category));
    return CATEGORY_ORDER.filter((c) => present.has(c));
  }, [menu]);

  const activeCategory: Category | null = category && categories.includes(category) ? category : (categories[0] ?? null);

  const visibleProducts = useMemo(() => (menu ?? []).filter((p) => p.category === activeCategory), [menu, activeCategory]);
  const allSoldOut = visibleProducts.length > 0 && visibleProducts.every((p) => !p.available);

  const { lines, total, itemCount, soldOut } = useMemo(() => summarize(menu ?? [], cart), [menu, cart]);

  const setQty = useCallback((key: string, qty: number) => {
    setFormError(null);
    setCart((prev) => {
      if ((prev[key] ?? 0) === qty) return prev;
      const copy = { ...prev };
      if (qty <= 0) delete copy[key];
      else copy[key] = qty;
      return copy;
    });
  }, []);

  async function submit() {
    if (submitLock.current) return; // double-tap guard
    unlockAudio(); // this tap lets the ticket play a "ready" sound later
    const cleanName = name.trim();
    const cleanClass = klass.trim();
    const cleanNote = note.trim();

    const errs: { name?: string; klass?: string } = {};
    if (!cleanName) errs.name = "Nama wajib diisi";
    if (!cleanClass) errs.klass = "Kelas wajib diisi";
    setFieldError(errs);
    if (lines.length === 0) {
      setFormError(messageFor(new KwhError("EMPTY_CART")));
      return;
    }
    if (errs.name || errs.klass) {
      setFormError(null);
      return;
    }

    submitLock.current = true;
    setSubmitting(true);
    setFormError(null);

    // Same order content => same key (safe retries). Changed content => new key.
    const signature = JSON.stringify({
      n: cleanName,
      c: cleanClass,
      t: cleanNote,
      l: lines.map((x) => [x.key, x.qty]).sort(),
    });
    const pending = loadPending();
    const key = pending && pending.signature === signature ? pending.key : newIdempotencyKey();
    savePending({ key, signature });

    try {
      const res = await callRpc<CreateOrderResponse>("create_customer_order", {
        p_idempotency_key: key,
        p_customer_name: cleanName,
        p_customer_class: cleanClass,
        p_items: toOrderItems(lines),
        p_note: cleanNote || null,
      });
      clearPending();
      const t: SavedTicket = { ticket: res.order, eventName: res.event_name };
      saveTicket(t);
      setSaved(t);
      setCart({});
      setName("");
      setKlass("");
      setNote("");
      setFieldError({});
    } catch (e) {
      const code = e instanceof KwhError ? e.code : "UNKNOWN";
      setFormError(messageFor(e));
      // A definite rejection means the next attempt is a new checkout (new key).
      // Network/server uncertainty keeps the key so a retry can never double-order.
      if (code !== "NETWORK" && code !== "UNKNOWN") clearPending();
      if (REFRESH_ON.has(code)) void refresh();
    } finally {
      submitLock.current = false;
      setSubmitting(false);
    }
  }

  function newOrder() {
    clearSavedTicket();
    clearPending();
    setSaved(null);
    setFormError(null);
  }

  if (saved) {
    return <QueueTicket ticket={saved.ticket} eventName={saved.eventName} onNewOrder={newOrder} />;
  }

  const noEvent = event === null;
  const paused = !!event && event.accepting_orders === false;
  const loading = event === undefined && !loadError;

  return (
    <div className="kwh-customer flex flex-1 flex-col bg-background text-foreground">
      <div className="kwh-batik" aria-hidden="true" />
      <div className="mx-auto flex w-full max-w-6xl flex-1 flex-col px-4 pb-28 pt-4 lg:pb-6">
        <header className="mb-4">
          {event ? <p className="text-sm font-semibold text-primary">KWh Antrian</p> : null}
          <h1 className="text-3xl font-extrabold leading-tight">{event ? event.name : loading ? "Memuat…" : "KWh Antrian"}</h1>
        </header>

        {loadError ? (
          <div role="alert" className="mb-4 rounded-xl border border-destructive/40 bg-destructive/10 px-4 py-3 text-sm text-destructive">
            {loadError}
            {menu === null ? (
              <button type="button" onClick={() => void refresh()} className="ml-3 font-semibold underline">
                Coba lagi
              </button>
            ) : null}
          </div>
        ) : null}

        {paused ? (
          <div role="status" className="mb-4 rounded-xl border border-amber-500/50 bg-amber-500/10 px-4 py-3 font-semibold">
            Pemesanan sedang ditutup sementara. Menu tetap bisa dilihat; silakan coba lagi sebentar lagi.
          </div>
        ) : null}

        {noEvent && !loadError ? (
          <div role="status" className="rounded-2xl border bg-card px-6 py-12 text-center">
            <p className="text-xl font-bold">Belum ada acara yang berlangsung</p>
            <p className="mt-2 text-muted-foreground">Silakan hubungi panitia.</p>
          </div>
        ) : null}

        {!noEvent ? (
          <div className="grid flex-1 items-start gap-6 lg:grid-cols-[1fr_380px]">
            {/* MENU */}
            <section aria-label="Menu">
              {categories.length > 1 ? (
                <div className="sticky top-0 z-20 -mx-4 mb-2 flex gap-2 overflow-x-auto bg-background px-4 py-2" role="tablist">
                  {categories.map((c) => (
                    <button
                      key={c}
                      type="button"
                      role="tab"
                      aria-selected={c === activeCategory}
                      onClick={() => setCategory(c)}
                      className={cn(
                        "min-h-12 shrink-0 rounded-full border px-5 text-base font-semibold",
                        c === activeCategory ? "border-primary bg-primary text-primary-foreground" : "bg-card text-foreground",
                      )}
                    >
                      {CATEGORY_LABELS[c]}
                    </button>
                  ))}
                </div>
              ) : null}

              {menu === null && !loadError ? <p className="py-10 text-center text-muted-foreground">Memuat menu…</p> : null}
              {menu !== null && menu.length === 0 ? <p className="py-10 text-center text-muted-foreground">Belum ada menu yang dilayani.</p> : null}
              {allSoldOut ? (
                <p role="status" className="mb-2 rounded-xl bg-destructive/10 px-4 py-3 font-semibold text-destructive">
                  Stok {activeCategory ? CATEGORY_LABELS[activeCategory] : ""} sedang habis.
                </p>
              ) : null}

              <ul className="rounded-2xl border bg-card px-4">
                {visibleProducts.map((p) => (
                  <ProductRow key={p.id} product={p} qtys={rowQtys(p, cart)} disabled={submitting} onSet={setQty} />
                ))}
              </ul>
            </section>

            {/* ORDER */}
            <aside id="pesanan" aria-label="Pesanan Anda" className="h-fit rounded-2xl border bg-card p-5 lg:sticky lg:top-4">
              <h2 className="mb-3 text-xl font-extrabold">Pesanan Anda</h2>

              {soldOut.length > 0 ? (
                <p role="alert" className="mb-3 rounded-xl bg-destructive/10 px-3 py-2 text-sm text-destructive">
                  {soldOut.join(", ")} baru saja habis dan tidak dimasukkan ke pesanan.
                </p>
              ) : null}

              {lines.length === 0 ? (
                <p className="py-4 text-center text-muted-foreground">Belum ada menu dipilih.</p>
              ) : (
                <ul className="space-y-2">
                  {lines.map((l) => (
                    <li key={l.key} className="flex items-baseline justify-between gap-3">
                      <span className="min-w-0 wrap-break-word">
                        {l.label} <span className="text-muted-foreground">× {l.qty}</span>
                      </span>
                      <span className="shrink-0 tabular-nums">{formatRupiah(l.subtotal)}</span>
                    </li>
                  ))}
                </ul>
              )}

              <div className="mt-4 flex items-baseline justify-between border-t pt-3">
                <span className="font-medium">Total</span>
                <span className="text-3xl font-extrabold tabular-nums" data-testid="cart-total">
                  {formatRupiah(total)}
                </span>
              </div>

              <div className="mt-5 space-y-3">
                <label className="block">
                  <span className="mb-1 block text-sm font-medium">Nama</span>
                  <input
                    value={name}
                    onChange={(e) => setName(e.target.value)}
                    maxLength={60}
                    autoComplete="off"
                    enterKeyHint="next"
                    disabled={submitting}
                    aria-invalid={!!fieldError.name}
                    className={fieldClass}
                  />
                  {fieldError.name ? <span className="mt-1 block text-sm text-destructive">{fieldError.name}</span> : null}
                </label>
                <label className="block">
                  <span className="mb-1 block text-sm font-medium">Kelas</span>
                  <input
                    value={klass}
                    onChange={(e) => setKlass(e.target.value)}
                    maxLength={20}
                    autoComplete="off"
                    enterKeyHint="next"
                    disabled={submitting}
                    aria-invalid={!!fieldError.klass}
                    className={fieldClass}
                  />
                  {fieldError.klass ? <span className="mt-1 block text-sm text-destructive">{fieldError.klass}</span> : null}
                </label>
                <div>
                  <div className="mb-1 flex items-baseline justify-between text-sm">
                    <label htmlFor={`${uid}-note`} className="font-medium">
                      Catatan (opsional)
                    </label>
                    <span className="text-muted-foreground tabular-nums" aria-hidden="true">
                      {note.length}/{NOTE_MAX}
                    </span>
                  </div>
                  <textarea
                    id={`${uid}-note`}
                    value={note}
                    onChange={(e) => setNote(e.target.value)}
                    maxLength={NOTE_MAX}
                    rows={3}
                    disabled={submitting}
                    aria-describedby={`${uid}-note-hint`}
                    placeholder="Contoh: tanpa es, atau antar ke kelas 8B bangku belakang"
                    className={cn(fieldClass, "min-h-24 py-3 text-base")}
                  />
                  <p id={`${uid}-note-hint`} className="mt-1 text-sm text-muted-foreground">
                    Tulis permintaan khusus atau lokasi Anda agar pesanan bisa diantar. Maksimal {NOTE_MAX} karakter.
                  </p>
                </div>
              </div>

              {formError ? (
                <p role="alert" className="mt-4 rounded-xl bg-destructive/10 px-3 py-2 text-sm text-destructive">
                  {formError}
                </p>
              ) : null}

              <button
                type="button"
                onClick={() => void submit()}
                disabled={submitting || loading || noEvent || paused}
                className="mt-5 min-h-16 w-full rounded-2xl bg-primary px-6 text-xl font-extrabold text-primary-foreground active:scale-[0.98] disabled:opacity-50"
              >
                {submitting ? "Memproses…" : paused ? "Pemesanan ditutup" : "Buat pesanan"}
              </button>
              <p className="mt-2 text-center text-xs text-muted-foreground">Maksimal {MAX_PER_ITEM} per menu.</p>
            </aside>
          </div>
        ) : null}
      </div>

      {/* Small screens: sticky summary that jumps to the order panel */}
      {!noEvent && itemCount > 0 ? (
        <div className="fixed inset-x-0 bottom-0 z-40 border-t bg-background p-3 lg:hidden">
          <a href="#pesanan" className="mx-auto flex min-h-14 max-w-xl items-center justify-between rounded-2xl bg-primary px-5 text-primary-foreground">
            <span className="font-semibold">{itemCount} item</span>
            <span className="text-lg font-extrabold tabular-nums">{formatRupiah(total)}</span>
            <span className="font-semibold">Lihat pesanan</span>
          </a>
        </div>
      ) : null}
    </div>
  );
}
