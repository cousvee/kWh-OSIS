"use client";

import { cn } from "@/lib/utils";

interface StateSwitchProps {
  checked: boolean;
  onChange: (next: boolean) => void;
  /** Text shown while ON / OFF. Always names the CURRENT state, never the action. */
  onLabel: string;
  offLabel: string;
  /** Accessible name, e.g. "Ketersediaan Pop Ice". */
  label: string;
  /** OFF text colour: "bad" = red (HABIS, ditutup), "muted" = grey (disembunyikan). */
  offTone?: "bad" | "muted";
  disabled?: boolean;
  testId?: string;
}

/**
 * A real on/off switch: knob right + green = ON, knob left + grey = OFF.
 * The text next to it always says what the state IS (e.g. "Tersedia" / "Habis"),
 * so nobody has to guess what a tap will do.
 */
export function StateSwitch({ checked, onChange, onLabel, offLabel, label, offTone = "bad", disabled, testId }: StateSwitchProps) {
  return (
    <button
      type="button"
      role="switch"
      aria-checked={checked}
      aria-label={label}
      data-testid={testId}
      disabled={disabled}
      onClick={() => onChange(!checked)}
      className="inline-flex min-h-12 items-center gap-3 rounded-xl px-1 text-left disabled:opacity-60"
    >
      <span
        aria-hidden="true"
        className={cn("relative inline-block h-8 w-14 shrink-0 rounded-full transition-colors motion-reduce:transition-none", checked ? "bg-emerald-600" : "bg-muted-foreground/40")}
      >
        <span className={cn("absolute top-1 left-1 size-6 rounded-full bg-white shadow transition-transform motion-reduce:transition-none", checked && "translate-x-7")} />
      </span>
      <span className={cn("min-w-20 text-sm font-bold", checked ? "text-emerald-700" : offTone === "bad" ? "text-destructive" : "text-muted-foreground")}>
        {checked ? onLabel : offLabel}
      </span>
    </button>
  );
}
