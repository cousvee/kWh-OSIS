"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { callRpc } from "@/lib/kwh/rpc";
import { messageFor } from "@/lib/kwh/errors";
import { formatRupiah } from "@/lib/kwh/format";
import { staffRpc } from "@/lib/kwh/staff";
import {
  CATEGORY_LABELS,
  CATEGORY_ORDER,
  type ActiveEvent,
  type AdminProduct,
  type AdminVariant,
  type Category,
} from "@/lib/kwh/types";
import { StateSwitch } from "../state-switch";
import { Card, ErrorBanner, Modal, btnDanger, btnGhost, btnPrimary, digits, inputClass } from "./ui";

type Report = (message: string | null) => void;

/** Runs one action at a time (blocks double taps) and exposes a busy flag. */
function useAction() {
  const lock = useRef(false);
  const [busy, setBusy] = useState(false);
  const run = useCallback(async (fn: () => Promise<void>) => {
    if (lock.current) return;
    lock.current = true;
    setBusy(true);
    try {
      await fn();
    } finally {
      lock.current = false;
      setBusy(false);
    }
  }, []);
  return { busy, run };
}

/* ------------------------------------------------------------------ */
/* Categories shown to customers for the current event                 */
/* ------------------------------------------------------------------ */

function CategoriesCard({ event, menu, onChanged, onError }: { event: ActiveEvent | null | undefined; menu: AdminProduct[]; onChanged: () => Promise<void>; onError: Report }) {
  const { busy, run } = useAction();
  const active: Category[] = event?.active_categories ?? CATEGORY_ORDER;

  function toggle(c: Category, on: boolean) {
    const next = on ? CATEGORY_ORDER.filter((x) => x === c || active.includes(x)) : active.filter((x) => x !== c);
    if (next.length === 0) return;
    void run(async () => {
      onError(null);
      try {
        await staffRpc("admin_set_active_categories", { p_categories: next });
        await onChanged();
      } catch (e) {
        onError(messageFor(e));
      }
    });
  }

  return (
    <Card title="Kategori yang tampil di acara ini" label="Kategori acara">
      {event === undefined ? (
        <p className="text-muted-foreground">Memuat…</p>
      ) : event === null ? (
        <p className="text-muted-foreground">Belum ada acara aktif. Mulai acara dulu di tab Acara.</p>
      ) : (
        <>
          <p className="mb-3 text-sm text-muted-foreground">
            Hanya kategori yang menyala yang muncul di halaman pelanggan. Contoh: jika hanya Lainnya yang menyala, pelanggan hanya melihat menu Lainnya.
          </p>
          <ul className="grid gap-x-6 md:grid-cols-2">
            {CATEGORY_ORDER.map((c) => {
              const on = active.includes(c);
              const count = menu.filter((p) => !p.archived && p.category === c).length;
              return (
                <li key={c} className="flex items-center justify-between gap-3 border-b py-1">
                  <span>
                    <span className="font-semibold">{CATEGORY_LABELS[c]}</span>
                    <span className="ml-2 text-xs text-muted-foreground">{count} menu</span>
                  </span>
                  <StateSwitch
                    checked={on}
                    onChange={(next) => toggle(c, next)}
                    onLabel="Tampil"
                    offLabel="Disembunyikan"
                    offTone="muted"
                    label={`Kategori ${CATEGORY_LABELS[c]}`}
                    disabled={busy || (on && active.length === 1)}
                    testId={`category-${c}`}
                  />
                </li>
              );
            })}
          </ul>
          {active.length === 1 && <p className="mt-2 text-xs text-muted-foreground">Minimal satu kategori harus tampil.</p>}
        </>
      )}
    </Card>
  );
}

/* ------------------------------------------------------------------ */
/* Variants of one product                                             */
/* ------------------------------------------------------------------ */

function VariantRow({ productId, variant, onChanged, onError }: { productId: string; variant: AdminVariant; onChanged: () => Promise<void>; onError: Report }) {
  const [name, setName] = useState(variant.name);
  const [opt, setOpt] = useState<boolean | null>(null);
  const rename = useAction();
  const flip = useAction();
  const archive = useAction();
  const available = opt ?? variant.available;
  const dirty = name.trim() !== variant.name;

  function saveName() {
    void rename.run(async () => {
      onError(null);
      try {
        await staffRpc("admin_save_variant", { p_product_id: productId, p_variant_id: variant.id, p_name: name, p_available: variant.available });
        await onChanged();
      } catch (e) {
        onError(messageFor(e));
      }
    });
  }

  function setAvailable(next: boolean) {
    void flip.run(async () => {
      onError(null);
      setOpt(next);
      try {
        await staffRpc("set_variant_availability", { p_variant_id: variant.id, p_available: next });
        await onChanged();
      } catch (e) {
        onError(messageFor(e));
      } finally {
        setOpt(null);
      }
    });
  }

  function archiveIt() {
    void archive.run(async () => {
      onError(null);
      try {
        await staffRpc("admin_archive_variant", { p_variant_id: variant.id, p_archived: true });
        await onChanged();
      } catch (e) {
        onError(messageFor(e));
      }
    });
  }

  return (
    <li data-testid={`variant-${variant.name}`} className="grid items-center gap-2 sm:grid-cols-[1fr_auto_auto]">
      <div className="flex gap-2">
        <input value={name} onChange={(e) => setName(e.target.value)} maxLength={40} aria-label={`Nama varian ${variant.name}`} className={inputClass} />
        {dirty && (
          <button type="button" disabled={rename.busy} onClick={saveName} aria-label={`Simpan varian ${variant.name}`} className={btnPrimary}>
            Simpan
          </button>
        )}
      </div>
      <StateSwitch checked={available} onChange={setAvailable} onLabel="Tersedia" offLabel="Habis" label={`Ketersediaan varian ${variant.name}`} disabled={flip.busy} />
      <button type="button" disabled={archive.busy} onClick={archiveIt} aria-label={`Arsipkan varian ${variant.name}`} className={btnGhost}>
        Arsipkan
      </button>
    </li>
  );
}

function AddVariant({ productId, onChanged, onError }: { productId: string; onChanged: () => Promise<void>; onError: Report }) {
  const [name, setName] = useState("");
  const { busy, run } = useAction();

  function add() {
    if (name.trim() === "") return;
    void run(async () => {
      onError(null);
      try {
        await staffRpc("admin_save_variant", { p_product_id: productId, p_variant_id: null, p_name: name, p_available: true });
        setName("");
        await onChanged();
      } catch (e) {
        onError(messageFor(e));
      }
    });
  }

  return (
    <div className="mt-3 flex gap-2">
      <input
        value={name}
        onChange={(e) => setName(e.target.value)}
        onKeyDown={(e) => {
          if (e.key === "Enter") {
            e.preventDefault();
            add();
          }
        }}
        maxLength={40}
        placeholder="Nama varian baru, mis. Strawberry"
        aria-label="Nama varian baru"
        className={inputClass}
      />
      <button type="button" disabled={busy || name.trim() === ""} onClick={add} className={btnPrimary}>
        Tambah varian
      </button>
    </div>
  );
}

function RestoreVariant({ variant, onChanged, onError }: { variant: AdminVariant; onChanged: () => Promise<void>; onError: Report }) {
  const { busy, run } = useAction();
  return (
    <li className="flex items-center justify-between gap-2">
      <span>{variant.name}</span>
      <button
        type="button"
        disabled={busy}
        aria-label={`Pulihkan varian ${variant.name}`}
        className={btnGhost}
        onClick={() =>
          void run(async () => {
            onError(null);
            try {
              await staffRpc("admin_archive_variant", { p_variant_id: variant.id, p_archived: false });
              await onChanged();
            } catch (e) {
              onError(messageFor(e));
            }
          })
        }
      >
        Pulihkan
      </button>
    </li>
  );
}

function VariantSection({ product, onChanged, onError }: { product: AdminProduct; onChanged: () => Promise<void>; onError: Report }) {
  const active = product.variants.filter((v) => !v.archived);
  const archived = product.variants.filter((v) => v.archived);
  return (
    <div className="mt-3 rounded-xl bg-secondary/40 p-3" data-testid={`variants-${product.name}`}>
      <p className="text-sm font-bold">Varian{active.length > 0 ? ` (${active.length})` : ""}</p>
      <p className="mb-2 text-xs text-muted-foreground">
        {active.length === 0
          ? "Tanpa varian: pelanggan langsung memilih jumlah. Tambah varian (mis. rasa) jika menu ini punya pilihan."
          : "Harga sama untuk semua varian. Jika semua varian habis, menu tampil habis di halaman pelanggan."}
      </p>
      {active.length > 0 && (
        <ul className="space-y-2">
          {active.map((v) => (
            <VariantRow key={`${v.id}-${v.name}`} productId={product.id} variant={v} onChanged={onChanged} onError={onError} />
          ))}
        </ul>
      )}
      <AddVariant productId={product.id} onChanged={onChanged} onError={onError} />
      {archived.length > 0 && (
        <details className="mt-3 text-sm">
          <summary className="cursor-pointer font-semibold">Varian diarsipkan ({archived.length})</summary>
          <ul className="mt-2 space-y-2">
            {archived.map((v) => (
              <RestoreVariant key={v.id} variant={v} onChanged={onChanged} onError={onError} />
            ))}
          </ul>
        </details>
      )}
    </div>
  );
}

/* ------------------------------------------------------------------ */
/* One product (or the "new product" form when product = null)        */
/* ------------------------------------------------------------------ */

function ProductCard({ product, onSaved, onError }: { product: AdminProduct | null; onSaved: () => Promise<void>; onError: Report }) {
  const [name, setName] = useState(product?.name ?? "");
  const [price, setPrice] = useState(product ? String(product.price) : "");
  const [category, setCategory] = useState<Category>(product?.category ?? "makanan");
  const [newAvailable, setNewAvailable] = useState(true);
  const [opt, setOpt] = useState<boolean | null>(null);
  const [confirmArchive, setConfirmArchive] = useState(false);
  const save = useAction();
  const flip = useAction();
  const archive = useAction();

  const available = product ? (opt ?? product.available) : newAvailable;
  const dirty = !product || name !== product.name || price !== String(product.price) || category !== product.category;

  function saveProduct() {
    void save.run(async () => {
      onError(null);
      try {
        await staffRpc("admin_save_product", {
          p_id: product?.id ?? null,
          p_name: name,
          p_category: category,
          p_price: Number(price === "" ? NaN : price),
          // Editing keeps the current availability (the switch saves it by itself).
          p_available: product ? product.available : newAvailable,
        });
        if (!product) {
          setName("");
          setPrice("");
          setNewAvailable(true);
        }
        await onSaved();
      } catch (e) {
        onError(messageFor(e));
      }
    });
  }

  function setAvailable(next: boolean) {
    if (!product) {
      setNewAvailable(next);
      return;
    }
    void flip.run(async () => {
      onError(null);
      setOpt(next);
      try {
        await staffRpc("set_product_availability", { p_product_id: product.id, p_available: next });
        await onSaved();
      } catch (e) {
        onError(messageFor(e));
      } finally {
        setOpt(null);
      }
    });
  }

  function archiveProduct() {
    if (!product) return;
    void archive.run(async () => {
      onError(null);
      try {
        await staffRpc("admin_archive_product", { p_product_id: product.id, p_archived: true });
        setConfirmArchive(false);
        await onSaved();
      } catch (e) {
        onError(messageFor(e));
        setConfirmArchive(false);
      }
    });
  }

  const who = product ? product.name : "menu baru";
  return (
    <li data-testid={product ? `product-${product.name}` : "product-new"} className="rounded-xl border p-3">
      <div className="grid items-end gap-2 md:grid-cols-[1fr_9rem_9rem_auto]">
        <label className="block">
          <span className="mb-1 block text-xs text-muted-foreground">Nama menu</span>
          <input value={name} onChange={(e) => setName(e.target.value)} maxLength={80} aria-label={product ? `Nama ${product.name}` : "Nama menu baru"} className={inputClass} />
        </label>
        <label className="block">
          <span className="mb-1 block text-xs text-muted-foreground">Harga (Rp)</span>
          <input inputMode="numeric" value={price} onChange={(e) => setPrice(digits(e.target.value))} aria-label={product ? `Harga ${product.name}` : "Harga menu baru"} className={inputClass} />
        </label>
        <label className="block">
          <span className="mb-1 block text-xs text-muted-foreground">Kategori</span>
          <select value={category} onChange={(e) => setCategory(e.target.value as Category)} aria-label={product ? `Kategori ${product.name}` : "Kategori menu baru"} className={inputClass}>
            {CATEGORY_ORDER.map((c) => (
              <option key={c} value={c}>
                {CATEGORY_LABELS[c]}
              </option>
            ))}
          </select>
        </label>
        <button type="button" disabled={save.busy || !dirty} onClick={saveProduct} aria-label={product ? `Simpan ${product.name}` : "Tambah menu"} className={btnPrimary}>
          {product ? "Simpan" : "Tambah"}
        </button>
      </div>

      <div className="mt-2 flex flex-wrap items-center justify-between gap-3">
        <StateSwitch checked={available} onChange={setAvailable} onLabel="Tersedia" offLabel="Habis" label={`Ketersediaan ${who}`} disabled={flip.busy} testId={product ? `available-${product.name}` : "available-new"} />
        {product && (
          <button type="button" onClick={() => setConfirmArchive(true)} aria-label={`Arsipkan ${product.name}`} className={btnGhost}>
            Arsipkan menu
          </button>
        )}
      </div>

      {product && <VariantSection product={product} onChanged={onSaved} onError={onError} />}

      {confirmArchive && product && (
        <Modal title={`Arsipkan ${product.name}?`} onClose={() => setConfirmArchive(false)}>
          <p className="mb-4 text-sm text-muted-foreground">
            Menu ini tidak akan tampil lagi di halaman pelanggan. Pesanan lama dan laporan tetap benar. Kapan saja bisa dipulihkan dari bagian “Menu diarsipkan”.
          </p>
          <div className="flex justify-end gap-2">
            <button type="button" onClick={() => setConfirmArchive(false)} className={btnGhost}>
              Batal
            </button>
            <button type="button" disabled={archive.busy} onClick={archiveProduct} className={btnDanger}>
              Arsipkan
            </button>
          </div>
        </Modal>
      )}
    </li>
  );
}

function ArchivedProductRow({ product, onSaved, onError }: { product: AdminProduct; onSaved: () => Promise<void>; onError: Report }) {
  const { busy, run } = useAction();
  return (
    <li data-testid={`archived-${product.name}`} className="flex items-center justify-between gap-3 rounded-xl border p-3">
      <span>
        <span className="font-semibold">{product.name}</span>
        <span className="ml-2 text-sm text-muted-foreground">
          {CATEGORY_LABELS[product.category]} · {formatRupiah(product.price)}
        </span>
      </span>
      <button
        type="button"
        disabled={busy}
        aria-label={`Pulihkan ${product.name}`}
        className={btnGhost}
        onClick={() =>
          void run(async () => {
            onError(null);
            try {
              await staffRpc("admin_archive_product", { p_product_id: product.id, p_archived: false });
              await onSaved();
            } catch (e) {
              onError(messageFor(e));
            }
          })
        }
      >
        Pulihkan
      </button>
    </li>
  );
}

/* ------------------------------------------------------------------ */

export function MenuTab() {
  const [menu, setMenu] = useState<AdminProduct[] | null>(null);
  const [event, setEvent] = useState<ActiveEvent | null | undefined>(undefined);
  const [error, setError] = useState<string | null>(null);

  const load = useCallback(async () => {
    try {
      const [m, e] = await Promise.all([staffRpc<AdminProduct[]>("admin_list_menu"), callRpc<ActiveEvent | null>("get_active_event")]);
      setMenu(m);
      setEvent(e);
    } catch (e) {
      setError(messageFor(e));
    }
  }, []);
  useEffect(() => {
    void load();
  }, [load]);

  const live = (menu ?? []).filter((p) => !p.archived);
  const archived = (menu ?? []).filter((p) => p.archived);

  return (
    <div className="grid gap-4">
      <ErrorBanner message={error} />
      <CategoriesCard event={event} menu={menu ?? []} onChanged={load} onError={setError} />
      <Card title="Tambah menu baru" label="Tambah menu">
        <ul>
          <ProductCard product={null} onSaved={load} onError={setError} />
        </ul>
      </Card>
      <Card title="Daftar menu" label="Daftar menu">
        <p className="mb-3 text-sm text-muted-foreground">
          Mengubah nama atau harga tidak mengubah pesanan lama: riwayat tetap memakai nama dan harga saat dipesan. Menu yang tidak dipakai di acara ini sebaiknya diarsipkan, bukan dihapus.
        </p>
        {menu === null ? (
          <p className="text-muted-foreground">Memuat…</p>
        ) : live.length === 0 ? (
          <p className="text-muted-foreground">Belum ada menu aktif.</p>
        ) : (
          CATEGORY_ORDER.map((c) => {
            const items = live.filter((p) => p.category === c);
            if (items.length === 0) return null;
            return (
              <div key={c} className="mb-4 last:mb-0">
                <h3 className="mb-2 text-sm font-extrabold uppercase tracking-wide text-muted-foreground">{CATEGORY_LABELS[c]}</h3>
                <ul className="space-y-2">
                  {items.map((p) => (
                    <ProductCard key={`${p.id}-${p.name}-${p.price}-${p.category}`} product={p} onSaved={load} onError={setError} />
                  ))}
                </ul>
              </div>
            );
          })
        )}
      </Card>
      {archived.length > 0 && (
        <Card title={`Menu diarsipkan (${archived.length})`} label="Menu diarsipkan">
          <details>
            <summary className="cursor-pointer text-sm font-semibold">Tampilkan daftar</summary>
            <ul className="mt-3 space-y-2">
              {archived.map((p) => (
                <ArchivedProductRow key={p.id} product={p} onSaved={load} onError={setError} />
              ))}
            </ul>
          </details>
        </Card>
      )}
    </div>
  );
}
