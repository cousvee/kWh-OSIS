import { KwhError } from "./errors";

const TIMEOUT_MS = 25000;

/**
 * Calls a Supabase server function (RPC) and converts every failure into a
 * KwhError with a stable code. The browser only ever uses the public
 * publishable key; all authority lives in the database functions.
 *
 * This talks to the REST endpoint directly with fetch. The app never uses Supabase
 * sign-in or realtime, so loading the full Supabase browser client (about 70 KB
 * compressed, 260 KB to parse) only made the page slower on weak phones.
 */
export async function callRpc<T>(fn: string, args?: Record<string, unknown>): Promise<T> {
  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  if (!url || !key) throw new KwhError("CONFIG");

  // New-style keys (sb_publishable_...) go in the apikey header only; old JWT-style
  // anon keys are also sent as a bearer token, exactly like the Supabase client does.
  const headers: Record<string, string> = { apikey: key, "Content-Type": "application/json" };
  if (key.startsWith("eyJ")) headers.Authorization = `Bearer ${key}`;

  const controller = new AbortController();
  const timer = setTimeout(() => controller.abort(), TIMEOUT_MS);
  let res: Response;
  try {
    res = await fetch(`${url.replace(/\/+$/, "")}/rest/v1/rpc/${encodeURIComponent(fn)}`, {
      method: "POST",
      headers,
      body: JSON.stringify(args ?? {}),
      signal: controller.signal,
    });
  } catch {
    throw new KwhError("NETWORK");
  } finally {
    clearTimeout(timer);
  }

  let body: unknown = null;
  try {
    body = await res.json();
  } catch {
    /* empty or non-JSON body */
  }
  if (res.ok) return body as T;

  const err = (body && typeof body === "object" ? body : {}) as { code?: string; message?: string; details?: string };
  // Our functions raise errors as: SQLSTATE P0001, message = "SOME_CODE".
  if (err.code === "P0001" && typeof err.message === "string" && /^[A-Z][A-Z_]+$/.test(err.message)) {
    throw new KwhError(err.message, err.details || undefined);
  }
  // No database error code at all means the request never reached the database (gateway, offline proxy...).
  if (!err.code) throw new KwhError("NETWORK");
  console.error("RPC error", fn, res.status, err);
  throw new KwhError("UNKNOWN");
}
