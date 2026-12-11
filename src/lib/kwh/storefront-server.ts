import { createClient } from "@supabase/supabase-js";
import { cacheLife } from "next/cache";
import type { Storefront } from "./types";

/**
 * The event + menu, fetched on the server so the first HTML already contains the menu
 * (the phone does not have to download JavaScript and THEN ask for it).
 * Cached for a few seconds: the page refreshes itself in the browser right after loading,
 * so this is only the starting picture. Any failure returns null and the browser fetches it.
 */
export async function getStorefrontCached(): Promise<Storefront | null> {
  "use cache";
  cacheLife({ stale: 30, revalidate: 20, expire: 600 });

  const url = process.env.NEXT_PUBLIC_SUPABASE_URL;
  const key = process.env.NEXT_PUBLIC_SUPABASE_PUBLISHABLE_KEY;
  if (!url || !key) return null;
  try {
    const supabase = createClient(url, key, { auth: { persistSession: false, autoRefreshToken: false } });
    const { data, error } = await supabase.rpc("get_storefront");
    if (error || !data) return null;
    const sf = data as Storefront;
    return { event: sf.event ?? null, menu: Array.isArray(sf.menu) ? sf.menu : [] };
  } catch {
    return null;
  }
}
