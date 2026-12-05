"use client";

import { useCallback, useEffect, useRef, useState } from "react";
import { cn } from "@/lib/utils";
import { messageFor } from "@/lib/kwh/errors";
import { formatRupiah } from "@/lib/kwh/format";
import { staffRpc } from "@/lib/kwh/staff";
import { todayWib, wibDateTime } from "@/lib/kwh/time";
import { buildVoucherRows, buildVoucherUsageRows, downloadCsv, safeFilename } from "@/lib/kwh/csv";
import {
  VOUCHER_STATUS_LABELS,
  describeConditions,
  describeDiscount,
  expiryLabel,
  serialLabel,
  type GenerateResult,
  type VoucherBatchSummary,
  type VoucherRow,
  type VoucherStatus,
  type VoucherUsage,
} from "@/lib/kwh/voucher-types";
import { Card, ErrorBanner, Modal, Stat, btnDanger, btnGhost, btnPrimary, digits, inputClass } from "./ui";
import { VoucherPrint } from "./voucher-print";

const STATUS_FILTERS: { v: "all" | VoucherStatus; l: string }[] = [
  { v: "all", l: "Semua" },
  { v: "available", l: "Tersedia" },
  { v: "used", l: "Terpakai" },
  { v: "expired", l: "Kedaluwarsa" },
  { v: "inactive", l: "Nonaktif" },
  { v: "voided", l: "Dibatalkan" },
];

const STATUS_TONE: Record<VoucherStatus, string> = {
  available: "bg-emerald-600 text-white",
  used: "bg-secondary",
  expired: "bg-amber-500 text-black",
  inactive: "bg-amber-500 text-black",
  voided: "bg-destructive text-white",
};

/** Light-switch: the label always names the CURRENT state, never the action. */
function Switch({ on, onLabel, offLabel, onToggle, disabled }: { on: boolean; onLabel: string; offLabel: string; onToggle: () => void; disabled?: boolean }) {
  return (
    <button
      type="button"
      role="switch"
      aria-checked={on}
      onClick={onToggle}
      disabled={disabled}
      className="inline-flex min-h-12 items-center gap-3 rounded-full border px-2 pr-4 disabled:opacity-50"
    >
      <span className={cn("relative h-8 w-14 shrink-0 rounded-full transition-colors", on ? "bg-emerald-600" : "bg-muted-foreground/50")}>
        <span className={cn("absolute top-1 h-6 w-6 rounded-full bg-white transition-all", on ? "left-7" : "left-1")} />
      </span>
      <span className="text-sm font-extrabold">{on ? onLabel : offLabel}</span>
    </button>
  );
}

async function copyText(text: string): Promise<boolean> {
  try {
    await navigator.clipboard.writeText(text);
    return true;
  } catch {
    try {
      const ta = document.createElement("textarea");
      ta.value = text;
      ta.style.position = "fixed";
      ta.style.opacity = "0";
      document.body.appendChild(ta);
      ta.select();
      const ok = document.execCommand("copy");
      ta.remove();
      return ok;
    } catch {
      return false;
    }
  }
}

export function VouchersTab() {
  const [batches, setBatches] = useState<VoucherBatchSummary[] | null>(null);
  const [selected, setSelected] = useState<string | null>(null);
  const [rows, setRows] = useState<VoucherRow[] | null>(null);
  const [usage, setUsage] = useState<VoucherUsage[] | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [notice, setNotice] = useState<string | null>(null);
  const [status, setStatus] = useState<"all" | VoucherStatus>("all");
  const [search, setSearch] = useState("");
  const [q, setQ] = useState("");
  const [printing, setPrinting] = useState<{ batch: VoucherBatchSummary; vouchers: VoucherRow[] } | null>(null);
  const [voidFor, setVoidFor] = useState<VoucherRow | null>(null);
  const [voidNote, setVoidNote] = useState("");
  const [busy, setBusy] = useState(false);
  const lock = useRef(false);
  const view = useRef({ selected: null as string | null, status: "all" as "all" | VoucherStatus, q: "" });
  view.current = { selected, status, q };

  // form
  const [label, setLabel] = useState("");
  const [count, setCount] = useState("10");
  const [type, setType] = useState<"percent" | "rupiah">("percent");
  const [value, setValue] = useState("");
  const [cap, setCap] = useState("");
  const [minSpend, setMinSpend] = useState("0");
  const [maxUses, setMaxUses] = useState("1");
  const [expires, setExpires] = useState("");

  useEffect(() => {
    const id = window.setTimeout(() => setQ(search), 250);
    return () => window.clearTimeout(id);
  }, [search]);

  const loadBatches = useCallback(async () => {
    try {
      setBatches(await staffRpc<VoucherBatchSummary[]>("admin_list_voucher_batches"));
    } catch (e) {
      setError(messageFor(e));
    }
  }, []);

  const loadRows = useCallback(async () => {
    const v = view.current;
    try {
      const list = await staffRpc<VoucherRow[]>("admin_list_vouchers", { p_batch_id: v.selected, p_search: v.q, p_status: v.status });
      if (view.current.selected === v.selected && view.current.status === v.status && view.current.q === v.q) setRows(list);
    } catch (e) {
      setError(messageFor(e));
    }
  }, []);

  const loadUsage = useCallback(async () => {
    const v = view.current;
    try {
      const list = await staffRpc<VoucherUsage[]>("admin_list_voucher_usage", { p_batch_id: v.selected });
      if (view.current.selected === v.selected) setUsage(list);
    } catch (e) {
      setError(messageFor(e));
    }
  }, []);

  const reloadAll = useCallback(async () => {
    await Promise.all([loadBatches(), loadRows(), loadUsage()]);
  }, [loadBatches, loadRows, loadUsage]);

  useEffect(() => {
    void reloadAll();
    const id = window.setInterval(() => document.visibilityState === "visible" && void reloadAll(), 8000);
    return () => window.clearInterval(id);
  }, [reloadAll, selected, status, q]);

  async function guarded(fn: () => Promise<void>) {
    if (lock.current) return;
    lock.current = true;
    setBusy(true);
    setError(null);
    try {
      await fn();
    } catch (e) {
      setError(messageFor(e));
    } finally {
      lock.current = false;
      setBusy(false);
    }
  }

  async function generate() {
    await guarded(async () => {
      const res = await staffRpc<GenerateResult>("admin_generate_vouchers", {
        p_label: label,
        p_count: Number(count),
        p_type: type,
        p_value: Number(value),
        p_max_discount: type === "percent" && cap !== "" ? Number(cap) : null,
        p_min_spend: Number(minSpend || "0"),
        p_max_uses: Number(maxUses || "1"),
        p_expires_on: expires === "" ? null : expires,
      });
      setNotice(`Berhasil membuat ${res.vouchers.length} kode untuk batch "${res.batch.label}". Tekan CETAK pada batch di bawah.`);
      setSelected(res.batch.id);
      setStatus("all");
      setSearch("");
      setLabel("");
      await reloadAll();
    });
  }

  async function fetchAll(batchId: string): Promise<VoucherRow[]> {
    return staffRpc<VoucherRow[]>("admin_list_vouchers", { p_batch_id: batchId, p_search: "", p_status: "all" });
  }

  async function doPrint(b: VoucherBatchSummary) {
    await guarded(async () => {
      const all = (await fetchAll(b.id)).filter((v) => v.status !== "voided");
      if (all.length === 0) {
        setError("Tidak ada kartu aktif untuk dicetak di batch ini.");
        return;
      }
      setPrinting({ batch: b, vouchers: all });
    });
  }

  async function doCsv(b: VoucherBatchSummary) {
    await guarded(async () => {
      downloadCsv(`voucher_${safeFilename(b.label)}.csv`, buildVoucherRows(await fetchAll(b.id), b));
    });
  }

  async function doCopy(b: VoucherBatchSummary) {
    await guarded(async () => {
      const all = await fetchAll(b.id);
      const ok = await copyText(all.map((v) => v.code).join("\n"));
      setNotice(ok ? `${all.length} kode disalin.` : "Gagal menyalin. Gunakan Unduh CSV.");
    });
  }

  async function toggleBatch(b: VoucherBatchSummary) {
    await guarded(async () => {
      await staffRpc("admin_set_batch_active", { p_batch_id: b.id, p_active: !b.is_active });
      await reloadAll();
    });
  }

  async function setVoided(v: VoucherRow, voided: boolean, note: string) {
    await guarded(async () => {
      await staffRpc("admin_set_voucher_voided", { p_voucher_id: v.id, p_voided: voided, p_note: note });
      setVoidFor(null);
      setVoidNote("");
      await reloadAll();
    });
  }

  const sel = batches?.find((b) => b.id === selected) ?? null;
  const percentNoCap = type === "percent" && cap === "";
  const formOk = label.trim() !== "" && Number(count) >= 1 && Number(value) >= 1 && (type === "rupiah" || Number(value) <= 100);

  return (
    <div className="grid gap-4">
      <ErrorBanner message={error} />
      {notice && (
        <p role="status" className="rounded-xl bg-emerald-600/10 px-4 py-3 text-sm text-emerald-800">
          {notice}
        </p>
      )}

      <Card title="Buat voucher baru">
        <div className="grid gap-3 md:grid-cols-2">
          <label className="block">
            <span className="mb-1 block text-sm font-medium">Label batch</span>
            <input value={label} onChange={(e) => setLabel(e.target.value)} maxLength={60} placeholder="mis. Guru, Panitia, Lomba" className={inputClass} />
          </label>
          <label className="block">
            <span className="mb-1 block text-sm font-medium">Jumlah kode (1–1000)</span>
            <input inputMode="numeric" value={count} onChange={(e) => setCount(digits(e.target.value).slice(0, 4))} className={inputClass} />
          </label>
          <label className="block">
            <span className="mb-1 block text-sm font-medium">Jenis potongan</span>
            <select value={type} onChange={(e) => setType(e.target.value as "percent" | "rupiah")} className={inputClass}>
              <option value="percent">Persen (%)</option>
              <option value="rupiah">Rupiah (Rp)</option>
            </select>
          </label>
          <label className="block">
            <span className="mb-1 block text-sm font-medium">{type === "percent" ? "Persen (1–100)" : "Potongan (Rp)"}</span>
            <input inputMode="numeric" value={value} onChange={(e) => setValue(digits(e.target.value))} className={inputClass} />
          </label>
          {type === "percent" && (
            <label className="block">
              <span className="mb-1 block text-sm font-medium">Potongan maksimal (Rp), kosong = tanpa batas</span>
              <input inputMode="numeric" value={cap} onChange={(e) => setCap(digits(e.target.value))} placeholder="mis. 10000" className={inputClass} />
            </label>
          )}
          <label className="block">
            <span className="mb-1 block text-sm font-medium">Minimal belanja (Rp)</span>
            <input inputMode="numeric" value={minSpend} onChange={(e) => setMinSpend(digits(e.target.value))} className={inputClass} />
          </label>
          <label className="block">
            <span className="mb-1 block text-sm font-medium">Maksimal pemakaian per kode</span>
            <input inputMode="numeric" value={maxUses} onChange={(e) => setMaxUses(digits(e.target.value).slice(0, 5))} className={inputClass} />
          </label>
          <label className="block">
            <span className="mb-1 block text-sm font-medium">Berlaku sampai (kosong = tanpa batas)</span>
            <input type="date" min={todayWib()} value={expires} onChange={(e) => setExpires(e.target.value)} className={inputClass} />
          </label>
        </div>
        {percentNoCap && (
          <p className="mt-3 rounded-xl bg-amber-500/15 px-4 py-3 text-sm">
            ⚠ Persen tanpa batas maksimal: pesanan besar bisa mendapat potongan sangat besar dan eksposur tidak bisa dihitung. Disarankan isi potongan maksimal.
          </p>
        )}
        <p className="mt-3 text-sm text-muted-foreground">
          Kode dibuat acak di server (format KWH-XXXX-XXXX). Potongan berlaku pada subtotal pesanan, satu voucher per pesanan.
        </p>
        <button type="button" className={cn(btnPrimary, "mt-3 w-full md:w-auto")} disabled={busy || !formOk} onClick={() => void generate()}>
          BUAT KODE
        </button>
      </Card>

      <Card title="Batch voucher">
        {batches === null ? (
          <p className="text-muted-foreground">Memuat…</p>
        ) : batches.length === 0 ? (
          <p className="text-muted-foreground">Belum ada voucher.</p>
        ) : (
          <ul className="grid gap-3">
            {batches.map((b) => (
              <li key={b.id} data-testid={`batch-${b.label}`} className={cn("rounded-2xl border p-4", selected === b.id && "border-primary ring-2 ring-primary/30")}>
                <div className="flex flex-wrap items-start justify-between gap-3">
                  <div>
                    <p className="text-lg font-extrabold">{b.label}</p>
                    <p className="text-sm text-muted-foreground">
                      {describeDiscount(b)} · {describeConditions(b)} · {expiryLabel(b.expires_on)}
                    </p>
                  </div>
                  <Switch on={b.is_active} onLabel="BATCH AKTIF" offLabel="BATCH NONAKTIF" onToggle={() => void toggleBatch(b)} disabled={busy} />
                </div>
                <div className="mt-3 grid grid-cols-2 gap-2 md:grid-cols-5">
                  <Stat label="Dibuat" value={String(b.generated)} />
                  <Stat label="Terpakai" value={String(b.used)} />
                  <Stat label="Sisa tersedia" value={String(b.remaining)} />
                  <Stat label="Total didiskon" value={formatRupiah(b.discount_total)} />
                  <Stat label="Eksposur maks. (sisa)" value={b.exposure_left === null ? "Tak terbatas" : formatRupiah(b.exposure_left)} tone={b.exposure_left === null ? "warn" : undefined} />
                </div>
                <p className="mt-1 text-xs text-muted-foreground">
                  Eksposur awal (kode × pemakaian × potongan maks.): {b.exposure_max === null ? "tak terbatas (tanpa batas maksimal)" : formatRupiah(b.exposure_max)}
                </p>
                <div className="mt-3 flex flex-wrap gap-2">
                  <button type="button" className={cn(btnPrimary)} disabled={busy} onClick={() => void doPrint(b)}>CETAK</button>
                  <button type="button" className={btnGhost} disabled={busy} onClick={() => void doCsv(b)}>Unduh CSV</button>
                  <button type="button" className={btnGhost} disabled={busy} onClick={() => void doCopy(b)}>Salin semua kode</button>
                  <button type="button" className={btnGhost} onClick={() => setSelected(selected === b.id ? null : b.id)}>
                    {selected === b.id ? "Tampilkan semua batch" : "Lihat kode batch ini"}
                  </button>
                </div>
              </li>
            ))}
          </ul>
        )}
      </Card>

      <Card title={sel ? `Daftar kode · ${sel.label}` : "Daftar kode · semua batch"}>
        <div className="mb-3 flex flex-col gap-3 md:flex-row md:items-center">
          <input type="search" value={search} onChange={(e) => setSearch(e.target.value)} placeholder="Cari kode atau nomor seri (#0001)" aria-label="Cari voucher" className={cn(inputClass, "md:max-w-sm")} />
          <div className="flex flex-wrap gap-2" role="tablist" aria-label="Filter status">
            {STATUS_FILTERS.map((f) => (
              <button key={f.v} type="button" role="tab" aria-selected={status === f.v} onClick={() => setStatus(f.v)}
                className={cn("min-h-12 rounded-xl border px-4 font-semibold", status === f.v ? "border-primary bg-primary text-primary-foreground" : "bg-card")}>
                {f.l}
              </button>
            ))}
          </div>
        </div>
        {rows === null ? (
          <p className="text-muted-foreground">Memuat…</p>
        ) : rows.length === 0 ? (
          <p className="text-muted-foreground">Tidak ada kode yang cocok.</p>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left text-sm">
              <thead className="text-muted-foreground">
                <tr><th className="py-1">Seri</th><th>Kode</th><th>Batch</th><th>Status</th><th className="text-right">Pakai</th><th className="text-right">Kartu</th></tr>
              </thead>
              <tbody>
                {rows.slice(0, 300).map((v) => (
                  <tr key={v.id} className="border-t" data-testid={`voucher-${v.serial}`}>
                    <td className="py-2 font-mono">{serialLabel(v.serial)}</td>
                    <td className="font-mono font-bold">{v.code}</td>
                    <td>{v.batch_label}</td>
                    <td><span className={cn("rounded-full px-3 py-1 text-xs font-extrabold", STATUS_TONE[v.status])}>{VOUCHER_STATUS_LABELS[v.status].toUpperCase()}</span></td>
                    <td className="text-right tabular-nums">{v.uses_count}/{v.max_uses}</td>
                    <td className="text-right">
                      <Switch on={!v.voided} onLabel="AKTIF" offLabel="DIBATALKAN" disabled={busy}
                        onToggle={() => (v.voided ? void setVoided(v, false, "") : (setVoidFor(v), setVoidNote("")))} />
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
            {rows.length > 300 && <p className="mt-2 text-xs text-muted-foreground">Menampilkan 300 pertama dari {rows.length}. Gunakan pencarian atau filter.</p>}
          </div>
        )}
      </Card>

      <Card title="Voucher terpakai">
        <div className="mb-3">
          <button type="button" className={btnGhost} disabled={!usage || usage.length === 0}
            onClick={() => usage && downloadCsv(`voucher_terpakai_${safeFilename(sel?.label ?? "semua")}.csv`, buildVoucherUsageRows(usage))}>
            Unduh CSV terpakai
          </button>
        </div>
        {usage === null ? (
          <p className="text-muted-foreground">Memuat…</p>
        ) : usage.length === 0 ? (
          <p className="text-muted-foreground">Belum ada voucher yang dipakai.</p>
        ) : (
          <div className="overflow-x-auto">
            <table className="w-full text-left text-sm">
              <thead className="text-muted-foreground">
                <tr><th className="py-1">Seri</th><th>Kode</th><th>Nama · Kelas</th><th>No.</th><th className="text-right">Diskon</th><th className="text-right">Waktu</th></tr>
              </thead>
              <tbody>
                {usage.map((u) => (
                  <tr key={u.serial + u.queue_number + u.applied_at} className="border-t">
                    <td className="py-2 font-mono">{serialLabel(u.serial)}</td>
                    <td className="font-mono">{u.code}</td>
                    <td>{u.customer_name} · {u.customer_class}</td>
                    <td>#{u.queue_number}</td>
                    <td className="text-right tabular-nums">{formatRupiah(u.discount_amount)}</td>
                    <td className="text-right">{wibDateTime(u.applied_at)}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        )}
      </Card>

      {voidFor && (
        <Modal title={`Batalkan kartu ${serialLabel(voidFor.serial)}?`} onClose={() => setVoidFor(null)}>
          <p className="mb-3 text-sm text-muted-foreground">
            Kode <b className="font-mono">{voidFor.code}</b> tidak bisa dipakai lagi. Bisa diaktifkan kembali kapan saja.
          </p>
          <label className="block">
            <span className="mb-1 block text-sm font-medium">Catatan (opsional, mis. hilang)</span>
            <input value={voidNote} onChange={(e) => setVoidNote(e.target.value)} maxLength={200} className={inputClass} />
          </label>
          <div className="mt-4 flex gap-3">
            <button type="button" className={cn(btnGhost, "flex-1")} onClick={() => setVoidFor(null)}>Kembali</button>
            <button type="button" className={cn(btnDanger, "flex-1")} disabled={busy} onClick={() => void setVoided(voidFor, true, voidNote)}>BATALKAN KARTU</button>
          </div>
        </Modal>
      )}

      {printing && <VoucherPrint batch={printing.batch} vouchers={printing.vouchers} onClose={() => setPrinting(null)} />}
    </div>
  );
}
