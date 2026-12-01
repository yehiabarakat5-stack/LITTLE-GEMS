/** Minimal package status helpers for Little Gems (shared DB with AE). */

export type DaycarePackageStatus = "active" | "frozen" | "cancelled";

type DaycarePackageLike = {
  status?: string | null;
  days_used?: number | null;
  total_days?: number | null;
  expiry_date?: string | null;
};

export function getDaycarePackageStatus(pkg: DaycarePackageLike): DaycarePackageStatus {
  if (pkg.status === "cancelled") return "cancelled";
  if (pkg.status === "frozen") return "frozen";
  return "active";
}

export function isDaycarePackageCancelled(pkg: DaycarePackageLike): boolean {
  return getDaycarePackageStatus(pkg) === "cancelled";
}

export function isDaycarePackageFrozen(pkg: DaycarePackageLike): boolean {
  return getDaycarePackageStatus(pkg) === "frozen";
}

export function isDaycarePackageUsable(
  pkg: DaycarePackageLike,
  today: string,
): boolean {
  if ((pkg.status ?? "active") !== "active") return false;
  if ((pkg.days_used ?? 0) >= (pkg.total_days ?? 0)) return false;
  if (pkg.expiry_date && pkg.expiry_date < today) return false;
  return true;
}
