import { CustomerOrder } from "@/components/customer/customer-order";
import { getStorefrontCached } from "@/lib/kwh/storefront-server";

export default async function Home() {
  const initial = await getStorefrontCached();
  return <CustomerOrder initial={initial} />;
}
