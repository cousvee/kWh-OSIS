"use client";

import { useState } from "react";
import { cn } from "@/lib/utils";
import { parseTyped, stepDown, stepUp } from "@/lib/kwh/cart";

interface QtyControlProps {
  value: number;
  /** Highest value allowed for this row right now (50 minus the item's other variants). */
  max: number;
  onChange: (next: number) => void;
  /** What the control is for, e.g. "Pop Ice (Strawberry)". Used by screen readers. */
  label: string;
  disabled?: boolean;
}

const btn =
  "flex size-12 shrink-0 items-center justify-center rounded-xl text-2xl font-bold leading-none active:scale-95 disabled:opacity-30";

/**
 * Stepper with a typeable number, for bulk orders.
 * "−" at 0 jumps to the highest allowed amount; the number flashes so the jump is noticed.
 * Typing past the limit snaps to the limit; an empty field counts as 0.
 */
export function QtyControl({ value, max, onChange, label, disabled }: QtyControlProps) {
  const [draft, setDraft] = useState<string | null>(null); // text while the field is being edited
  const [flash, setFlash] = useState(0);

  function dec() {
    setDraft(null);
    const next = stepDown(value, max);
    if (value === 0 && next > 0) setFlash((f) => f + 1);
    onChange(next);
  }

  function inc() {
    setDraft(null);
    onChange(stepUp(value, max));
  }

  function typed(raw: string) {
    const { value: n, text } = parseTyped(raw, max);
    setDraft(text);
    if (n !== value) onChange(n);
  }

  return (
    <div role="group" aria-label={label} className="flex shrink-0 items-center gap-1.5">
      <button
        type="button"
        aria-label={`Kurangi ${label}`}
        onClick={dec}
        disabled={disabled || (value === 0 && max === 0)}
        className={cn(btn, "bg-secondary text-secondary-foreground")}
      >
        −
      </button>
      <input
        key={flash}
        type="text"
        inputMode="numeric"
        pattern="[0-9]*"
        autoComplete="off"
        enterKeyHint="done"
        maxLength={3}
        aria-label={`Jumlah ${label}`}
        value={draft ?? String(value)}
        disabled={disabled}
        onChange={(e) => typed(e.target.value)}
        onFocus={(e) => e.target.select()}
        onBlur={() => setDraft(null)}
        className={cn(
          "h-12 w-14 rounded-xl border bg-background text-center text-xl font-bold tabular-nums focus-visible:outline-2 focus-visible:outline-primary",
          flash > 0 && "kwh-flash",
          value > 0 && "border-primary",
        )}
      />
      <button
        type="button"
        aria-label={`Tambah ${label}`}
        onClick={inc}
        disabled={disabled || value >= max}
        className={cn(btn, "bg-primary text-primary-foreground")}
      >
        +
      </button>
    </div>
  );
}
