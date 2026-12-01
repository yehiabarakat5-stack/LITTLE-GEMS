-- REVIEW ONLY — do not apply until approved.
-- Daycare packages: allow status = 'cancelled' after the purchase invoice is
-- voided/cancelled. Keeps the existing no-delete trigger. Blocks day consumption
-- on cancelled packages (covers AE RPCs and LG direct days_used updates).

-- 1) Status check + audit columns
ALTER TABLE public.daycare_packages
  DROP CONSTRAINT IF EXISTS daycare_packages_status_check;

ALTER TABLE public.daycare_packages
  ADD CONSTRAINT daycare_packages_status_check
  CHECK (status IN ('active', 'frozen', 'cancelled'));

ALTER TABLE public.daycare_packages
  ADD COLUMN IF NOT EXISTS cancelled_at timestamptz,
  ADD COLUMN IF NOT EXISTS cancelled_by uuid,
  ADD COLUMN IF NOT EXISTS cancel_reason text;

COMMENT ON COLUMN public.daycare_packages.status IS
  'active = in use; frozen = paused until unfrozen; cancelled = purchase invoice voided, never usable for check-in';

-- 2) Tighten shared days_used helper (was: only blocked frozen)
CREATE OR REPLACE FUNCTION public._daycare_adjust_package_days_used(
  p_package_id uuid,
  p_delta integer
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $function$
DECLARE
  v_pkg public.daycare_packages%ROWTYPE;
BEGIN
  IF p_package_id IS NULL OR p_delta = 0 THEN
    RETURN;
  END IF;

  SELECT * INTO v_pkg
  FROM public.daycare_packages
  WHERE id = p_package_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Daycare package % not found', p_package_id
      USING ERRCODE = 'P0002';
  END IF;

  IF p_delta > 0 AND coalesce(v_pkg.status, 'active') <> 'active' THEN
    RAISE EXCEPTION 'This daycare package is % and cannot be used for new days.', v_pkg.status
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.daycare_packages
    SET days_used = GREATEST(0, coalesce(days_used, 0) + p_delta)
  WHERE id = p_package_id;
END;
$function$;

REVOKE ALL ON FUNCTION public._daycare_adjust_package_days_used(uuid, integer)
  FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public._daycare_adjust_package_days_used(uuid, integer)
  TO service_role;

-- 3) Belt-and-braces: any days_used bump on a cancelled row fails
CREATE OR REPLACE FUNCTION public.prevent_cancelled_daycare_package_use()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
  IF NEW.status = 'cancelled'
     AND coalesce(NEW.days_used, 0) > coalesce(OLD.days_used, 0) THEN
    RAISE EXCEPTION 'This daycare package is cancelled and cannot be used'
      USING ERRCODE = '22023';
  END IF;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS daycare_packages_block_cancelled_use ON public.daycare_packages;
CREATE TRIGGER daycare_packages_block_cancelled_use
  BEFORE UPDATE OF days_used ON public.daycare_packages
  FOR EACH ROW
  EXECUTE FUNCTION public.prevent_cancelled_daycare_package_use();

-- 4) Cancel RPC — admin/management only, reason required, purchase invoice must be void
CREATE OR REPLACE FUNCTION public.cancel_daycare_package(
  p_package_id uuid,
  p_reason text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
DECLARE
  v_pkg public.daycare_packages%ROWTYPE;
  v_has_purchase boolean;
  v_has_live boolean;
BEGIN
  IF NOT public.is_staff() THEN
    RAISE EXCEPTION 'Staff access required' USING ERRCODE = '42501';
  END IF;

  IF coalesce(public.current_staff_role(), '') NOT IN ('admin', 'management') THEN
    RAISE EXCEPTION 'Only admin or management can cancel a package'
      USING ERRCODE = '42501';
  END IF;

  IF nullif(btrim(p_reason), '') IS NULL THEN
    RAISE EXCEPTION 'A cancellation reason is required' USING ERRCODE = '22023';
  END IF;

  SELECT * INTO v_pkg
  FROM public.daycare_packages
  WHERE id = p_package_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Package not found' USING ERRCODE = 'P0002';
  END IF;

  IF v_pkg.status = 'cancelled' THEN
    RETURN jsonb_build_object('ok', true, 'already', true, 'package_id', v_pkg.id);
  END IF;

  -- Purchase invoice: service_id is this package, or another package in the same
  -- purchase (purchase_group_id, else same owner + purchase_date + package_type).
  WITH siblings AS (
    SELECT p.id
    FROM public.daycare_packages p
    WHERE p.id = v_pkg.id
       OR (
         v_pkg.purchase_group_id IS NOT NULL
         AND p.purchase_group_id = v_pkg.purchase_group_id
       )
       OR (
         v_pkg.purchase_group_id IS NULL
         AND p.owner_id = v_pkg.owner_id
         AND p.purchase_date IS NOT DISTINCT FROM v_pkg.purchase_date
         AND p.package_type_id IS NOT DISTINCT FROM v_pkg.package_type_id
       )
  ),
  purchase_invoices AS (
    SELECT i.id, i.status, i.voided_at
    FROM public.invoices i
    WHERE i.service_type = 'daycare'
      AND i.service_id IN (SELECT id FROM siblings)
  )
  SELECT
    EXISTS (SELECT 1 FROM purchase_invoices),
    EXISTS (
      SELECT 1 FROM purchase_invoices pi
      WHERE pi.voided_at IS NULL
        AND coalesce(pi.status, '') NOT IN ('voided', 'cancelled')
    )
  INTO v_has_purchase, v_has_live;

  IF NOT v_has_purchase THEN
    RAISE EXCEPTION 'No purchase invoice found for this package'
      USING ERRCODE = '22023';
  END IF;

  IF v_has_live THEN
    RAISE EXCEPTION 'Void or cancel the purchase invoice first'
      USING ERRCODE = '22023';
  END IF;

  UPDATE public.daycare_packages
  SET
    status = 'cancelled',
    cancelled_at = now(),
    cancelled_by = auth.uid(),
    cancel_reason = btrim(p_reason)
  WHERE id = v_pkg.id;

  RETURN jsonb_build_object('ok', true, 'package_id', v_pkg.id);
END;
$$;

REVOKE ALL ON FUNCTION public.cancel_daycare_package(uuid, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.cancel_daycare_package(uuid, text) TO authenticated;

NOTIFY pgrst, 'reload schema';
