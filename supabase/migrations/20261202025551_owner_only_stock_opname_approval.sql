-- Stock opname approval is an Owner-only control per SMART POS JATIBARANG PRD.
-- Revalidate tenant/branch/warehouse and immutable snapshot data before any stock mutation.
-- Ensure missing inventory rows are materialized and locked before snapshot comparison.

CREATE OR REPLACE FUNCTION public.approve_stock_opname(p_opname_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_op public.stock_opnames%rowtype;
  v_item record;
  v_current numeric(15,3);
  v_item_count bigint;
  v_total_difference numeric(14,2);
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Sesi login tidak valid';
  END IF;

  SELECT *
    INTO v_op
  FROM public.stock_opnames
  WHERE id = p_opname_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Dokumen stok opname tidak ditemukan';
  END IF;

  IF NOT private.smartpos_has_business_role(v_op.business_id, ARRAY['owner']::text[]) THEN
    RAISE EXCEPTION 'Persetujuan stok opname hanya dapat dilakukan Owner';
  END IF;

  IF NOT private.smartpos_can_access_branch(v_op.business_id, v_op.branch_id) THEN
    RAISE EXCEPTION 'Tidak memiliki akses ke cabang ini';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.branches b
    WHERE b.id = v_op.branch_id
      AND b.business_id = v_op.business_id
      AND b.is_active = true
  ) THEN
    RAISE EXCEPTION 'Cabang stok opname tidak valid atau tidak aktif';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.warehouses w
    WHERE w.id = v_op.warehouse_id
      AND w.business_id = v_op.business_id
      AND w.branch_id = v_op.branch_id
      AND w.is_active = true
  ) THEN
    RAISE EXCEPTION 'Gudang stok opname tidak sesuai dengan cabang atau bisnis';
  END IF;

  IF v_op.status <> 'draft' THEN
    RAISE EXCEPTION 'Dokumen opname sudah diproses';
  END IF;

  SELECT
    count(*),
    round(coalesce(sum(abs(i.difference)), 0), 2)
  INTO v_item_count, v_total_difference
  FROM public.stock_opname_items i
  WHERE i.opname_id = v_op.id;

  IF v_item_count = 0
     OR v_item_count <> v_op.total_lines
     OR v_total_difference IS DISTINCT FROM v_op.total_difference THEN
    RAISE EXCEPTION 'Rincian stok opname tidak konsisten; buat ulang draft sebelum persetujuan';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.stock_opname_items i
    LEFT JOIN public.products p
      ON p.id = i.product_id
    WHERE i.opname_id = v_op.id
      AND (
        i.business_id <> v_op.business_id
        OR p.id IS NULL
        OR p.business_id <> v_op.business_id
        OR i.difference IS DISTINCT FROM (i.counted_quantity - i.system_quantity)
      )
  ) THEN
    RAISE EXCEPTION 'Produk atau rincian stok opname tidak sesuai dengan bisnis';
  END IF;

  -- Lock inventory rows in a stable order. Insert a zero balance only when
  -- no row exists, so concurrent stock operations cannot bypass the snapshot
  -- comparison through an absent-row race.
  FOR v_item IN
    SELECT i.product_id, i.system_quantity
    FROM public.stock_opname_items i
    WHERE i.opname_id = v_op.id
    ORDER BY i.product_id
  LOOP
    INSERT INTO public.inventory (
      business_id,
      product_id,
      warehouse_id,
      quantity
    )
    VALUES (
      v_op.business_id,
      v_item.product_id,
      v_op.warehouse_id,
      0
    )
    ON CONFLICT (product_id, warehouse_id) DO NOTHING;

    SELECT i.quantity
      INTO v_current
    FROM public.inventory i
    WHERE i.business_id = v_op.business_id
      AND i.product_id = v_item.product_id
      AND i.warehouse_id = v_op.warehouse_id
    FOR UPDATE;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Saldo inventory produk tidak ditemukan pada gudang opname';
    END IF;

    IF v_current IS DISTINCT FROM v_item.system_quantity THEN
      RAISE EXCEPTION 'Stok produk berubah setelah opname dibuat. Batalkan draft dan lakukan hitung ulang sebelum menyetujui.';
    END IF;
  END LOOP;

  FOR v_item IN
    SELECT i.product_id, i.counted_quantity, i.difference
    FROM public.stock_opname_items i
    WHERE i.opname_id = v_op.id
    ORDER BY i.product_id
  LOOP
    UPDATE public.inventory
    SET quantity = v_item.counted_quantity,
        updated_at = pg_catalog.now()
    WHERE business_id = v_op.business_id
      AND product_id = v_item.product_id
      AND warehouse_id = v_op.warehouse_id;

    IF NOT FOUND THEN
      RAISE EXCEPTION 'Saldo inventory gagal diperbarui';
    END IF;

    IF v_item.difference <> 0 THEN
      INSERT INTO public.stock_movements (
        business_id,
        product_id,
        warehouse_id,
        movement_type,
        quantity_change,
        reference_type,
        reference_id,
        notes,
        created_by
      )
      VALUES (
        v_op.business_id,
        v_item.product_id,
        v_op.warehouse_id,
        'adjustment',
        v_item.difference,
        'stock_opname',
        v_op.id,
        'Penyesuaian hasil stok opname',
        auth.uid()
      );
    END IF;
  END LOOP;

  UPDATE public.stock_opnames
  SET status = 'approved',
      approved_by = auth.uid(),
      approved_at = pg_catalog.now()
  WHERE id = v_op.id
    AND status = 'draft';

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Status stok opname berubah sebelum persetujuan selesai';
  END IF;

  INSERT INTO public.audit_logs (
    business_id,
    user_id,
    action,
    table_name,
    record_id,
    details
  )
  VALUES (
    v_op.business_id,
    auth.uid(),
    'stock_opname_approved',
    'stock_opnames',
    v_op.id,
    pg_catalog.jsonb_build_object(
      'branch_id', v_op.branch_id,
      'warehouse_id', v_op.warehouse_id,
      'total_lines', v_op.total_lines,
      'total_difference', v_op.total_difference,
      'approval_role', 'owner'
    )
  );
END;
$function$;

-- Stock-opname RPCs are callable by authenticated clients only.
-- service_role is deliberately not an application execution path.
REVOKE ALL ON FUNCTION public.create_stock_opname(uuid, uuid, jsonb, text)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_stock_opname(uuid, uuid, jsonb, text)
  TO authenticated;

REVOKE ALL ON FUNCTION public.approve_stock_opname(uuid)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.approve_stock_opname(uuid)
  TO authenticated;

COMMENT ON FUNCTION public.approve_stock_opname(uuid) IS
  'Owner-only, branch/warehouse-scoped, snapshot-checked atomic stock-opname approval.';
