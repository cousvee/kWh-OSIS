"use client";

import { useEffect, useState } from "react";
import { createPortal } from "react-dom";
import {
  describeConditions,
  describeDiscount,
  expiryLabel,
  serialLabel,
  type VoucherBatch,
  type VoucherRow,
} from "@/lib/kwh/voucher-types";

const PER_PAGE = 10; // 2 columns x 5 rows on A4

const CSS = `
.vp-root{position:fixed;inset:0;z-index:100;background:#d1d5db;overflow:auto;color:#000;font-family:var(--font-sans),system-ui,sans-serif}
.vp-toolbar{position:sticky;top:0;z-index:1;display:flex;flex-wrap:wrap;gap:8px;align-items:center;justify-content:space-between;background:#111827;color:#fff;padding:10px 16px}
.vp-toolbar button{min-height:44px;border-radius:12px;padding:0 18px;font-weight:700}
.vp-page{width:210mm;height:296mm;padding:10mm;box-sizing:border-box;margin:14px auto;background:#fff;display:grid;grid-template-columns:1fr 1fr;grid-template-rows:repeat(5,1fr)}
.vp-card{border:1px dashed #6b7280;padding:3.5mm 4.5mm;display:flex;flex-direction:column;justify-content:space-between;overflow:hidden;box-sizing:border-box}
.vp-top{display:flex;justify-content:space-between;gap:8px;font-size:9pt;color:#374151}
.vp-title{font-size:11pt;font-weight:800;letter-spacing:.08em}
.vp-disc{font-size:13pt;font-weight:800;line-height:1.15}
.vp-code{font-family:var(--font-geist-mono),ui-monospace,Menlo,Consolas,monospace;font-size:19pt;font-weight:800;letter-spacing:.06em;text-align:center;border:1.5px solid #000;border-radius:6px;padding:2mm 0}
.vp-small{font-size:8.5pt;color:#374151;line-height:1.3}
@media print{
  @page{size:A4;margin:0}
  html,body{background:#fff!important}
  body>*:not(#vp-portal){display:none!important}
  .vp-root{position:static!important;overflow:visible!important;background:#fff!important}
  .vp-toolbar{display:none!important}
  .vp-page{margin:0!important;break-after:page;page-break-after:always;box-shadow:none}
  .vp-page:last-child{break-after:auto;page-break-after:auto}
  .vp-card,.vp-code{-webkit-print-color-adjust:exact;print-color-adjust:exact}
}
`;

interface Props {
  batch: VoucherBatch;
  vouchers: VoucherRow[];
  onClose: () => void;
}

/**
 * Full-screen preview of the printable A4 sheets. The sheet is a portal on
 * <body>; while printing, every other child of <body> is display:none, so
 * ONLY the cards print (no blank pages from hidden app layout).
 */
export function VoucherPrint({ batch, vouchers, onClose }: Props) {
  const [mounted, setMounted] = useState(false);
  useEffect(() => setMounted(true), []);
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => e.key === "Escape" && onClose();
    window.addEventListener("keydown", onKey);
    return () => window.removeEventListener("keydown", onKey);
  }, [onClose]);
  if (!mounted) return null;

  const pages: VoucherRow[][] = [];
  for (let i = 0; i < vouchers.length; i += PER_PAGE) pages.push(vouchers.slice(i, i + PER_PAGE));

  return createPortal(
    <div id="vp-portal">
      <style>{CSS}</style>
      <div className="vp-root" role="dialog" aria-modal="true" aria-label="Cetak voucher">
        <div className="vp-toolbar">
          <span>
            {vouchers.length} kartu · {pages.length} halaman A4 (2 × 5). Di dialog cetak pilih ukuran A4, skala 100%, tanpa header/footer.
          </span>
          <span style={{ display: "flex", gap: 8 }}>
            <button type="button" style={{ background: "#fff", color: "#000" }} onClick={() => window.print()}>
              CETAK
            </button>
            <button type="button" style={{ background: "#374151", color: "#fff" }} onClick={onClose}>
              Tutup
            </button>
          </span>
        </div>
        {pages.map((page, pi) => (
          <div className="vp-page" key={pi}>
            {page.map((v) => (
              <div className="vp-card" key={v.id}>
                <div className="vp-top">
                  <span>{batch.event_name ?? "KWh"}</span>
                  <b>{serialLabel(v.serial)}</b>
                </div>
                <div>
                  <div className="vp-title">VOUCHER</div>
                  <div className="vp-disc">{describeDiscount(batch)}</div>
                </div>
                <div className="vp-code">{v.code}</div>
                <div className="vp-small">
                  {describeConditions(batch)}
                  <br />
                  {expiryLabel(batch.expires_on)} · Tunjukkan ke kasir
                </div>
              </div>
            ))}
          </div>
        ))}
      </div>
    </div>,
    document.body,
  );
}
