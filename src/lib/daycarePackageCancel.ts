import { supabase } from "@/integrations/supabase/client";

type PackagePurchaseLink = {
  id: string;
  owner_id: string;
  purchase_date: string | null;
  package_type_id: string | null;
  purchase_group_id?: string | null;
};

function samePurchaseGroup(a: PackagePurchaseLink, b: PackagePurchaseLink): boolean {
  if (a.id === b.id) return true;
  if (a.purchase_group_id && a.purchase_group_id === b.purchase_group_id) return true;
  if (a.purchase_group_id || b.purchase_group_id) return false;
  return (
    a.owner_id === b.owner_id &&
    a.purchase_date === b.purchase_date &&
    a.package_type_id === b.package_type_id
  );
}

/** Package ids whose purchase invoice is voided/cancelled (no live purchase invoice left). */
export async function packageIdsEligibleToCancel(
  packages: PackagePurchaseLink[],
): Promise<Set<string>> {
  if (!packages.length) return new Set();
  const ids = packages.map((p) => p.id);
  const { data, error } = await supabase
    .from("invoices")
    .select("service_id, status, voided_at")
    .eq("service_type", "daycare")
    .in("service_id", ids);
  if (error) throw error;

  const invoices = (data ?? []) as {
    service_id: string | null;
    status: string | null;
    voided_at: string | null;
  }[];

  const eligible = new Set<string>();
  for (const pkg of packages) {
    const siblings = packages.filter((p) => samePurchaseGroup(pkg, p));
    const siblingIds = new Set(siblings.map((p) => p.id));
    const groupInvoices = invoices.filter(
      (inv) => inv.service_id && siblingIds.has(inv.service_id),
    );
    if (!groupInvoices.length) continue;
    const hasLive = groupInvoices.some(
      (inv) =>
        !inv.voided_at && inv.status !== "voided" && inv.status !== "cancelled",
    );
    const hasVoided = groupInvoices.some(
      (inv) =>
        !!inv.voided_at || inv.status === "voided" || inv.status === "cancelled",
    );
    if (hasVoided && !hasLive) {
      for (const id of siblingIds) eligible.add(id);
    }
  }
  return eligible;
}
