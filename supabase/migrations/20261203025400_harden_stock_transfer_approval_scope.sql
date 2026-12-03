-- Harden stock transfer approval against tenant/branch mismatches and concurrent inventory races.
-- Preserve the existing approval roles (Owner/Admin/Manager); require access to both branches.
CREATE OR REPLACE FUNCTION public.approve_stock_transfer(p_transfer_id uuid)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $function$
DECLARE
  v_transfer public.stock_transfers%rowtype;
  v_item record;
  v_locked record;
  v_item_count bigint;
  v_source_quantity numeric(15,3);
  v_rows bigint;
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'Sesi login tidak valid';
  END IF;

  SELECT st.*
    INTO v_transfer
  FROM public.stock_transfers st
  WHERE st.id = p_transfer_id
  FOR UPDATE;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Dokumen transfer tidak ditemukan';
  END IF;

  IF NOT private.smartpos_has_business_role(
    v_transfer.business_id,
    ARRAY['owner','admin','manager']::text[]
  ) THEN
    RAISE EXCEPTION 'Hanya Owner/Admin/Manager yang dapat menyetujui transfer';
  END IF;

  IF NOT private.smartpos_can_access_branch(v_transfer.business_id, v_transfer.from_branch_id)
     OR NOT private.smartpos_can_access_branch(v_transfer.business_id, v_transfer.to_branch_id) THEN
    RAISE EXCEPTION 'Tidak memiliki akses ke kedua cabang';
  END IF;

  IF v_transfer.status <> 'draft' THEN
    RAISE EXCEPTION 'Transfer sudah diproses';
  END IF;

  IF v_transfer.from_warehouse_id = v_transfer.to_warehouse_id THEN
    RAISE EXCEPTION 'Gudang asal dan tujuan harus berbeda';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.branches b
    WHERE b.id = v_transfer.from_branch_id
      AND b.business_id = v_transfer.business_id
      AND b.is_active = true
  ) OR NOT EXISTS (
    SELECT 1
    FROM public.branches b
    WHERE b.id = v_transfer.to_branch_id
      AND b.business_id = v_transfer.business_id
      AND b.is_active = true
  ) THEN
    RAISE EXCEPTION 'Cabang transfer tidak valid atau tidak aktif';
  END IF;

  IF NOT EXISTS (
    SELECT 1
    FROM public.warehouses w
    WHERE w.id = v_transfer.from_warehouse_id
      AND w.business_id = v_transfer.business_id
      AND w.branch_id = v_transfer.from_branch_id
      AND w.is_active = true
  ) OR NOT EXISTS (
    SELECT 1
    FROM public.warehouses w
    WHERE w.id = v_transfer.to_warehouse_id
      AND w.business_id = v_transfer.business_id
      AND w.branch_id = v_transfer.to_branch_id
      AND w.is_active = true
  ) THEN
    RAISE EXCEPTION 'Gudang asal atau tujuan tidak sesuai dengan bisnis/cabang atau tidak aktif';
  END IF;

  SELECT count(*)
    INTO v_item_count
  FROM public.stock_transfer_items sti
  WHERE sti.transfer_id = v_transfer.id;

  IF v_item_count = 0 OR v_item_count <> v_transfer.total_lines THEN
    RAISE EXCEPTION 'Rincian transfer tidak konsisten; buat ulang draft sebelum persetujuan';
  END IF;

  IF EXISTS (
    SELECT 1
    FROM public.stock_transfer_items sti
    LEFT JOIN public.products p
      ON p.id = sti.product_id
    WHERE sti.transfer_id = v_transfer.id
      AND (
        sti.business_id <> v_transfer.business_id
        OR sti.quantity <= 0
        OR p.id IS NULL
        OR p.business_id <> v_transfer.business_id
        OR p.is_active IS DISTINCT FROM true
      )
  ) THEN
    RAISE EXCEPTION 'Produk atau jumlah pada rincian transfer tidak valid';
  END IF;

  -- Create only zero-balance destination rows. Source rows are deliberately
  -- not fabricated: a missing source balance must fail as insufficient stock.
  INSERT INTO public.inventory (business_id, product_id, warehouse_id, quantity, average_cost)
  SELECT v_transfer.business_id, sti.product_id, v_transfer.to_warehouse_id, 0, 0
  FROM public.stock_transfer_items sti
  WHERE sti.transfer_id = v_transfer.id
  ON CONFLICT (product_id, warehouse_id) DO NOTHING;

  -- Lock source and destination balances in one stable global order to reduce
  -- deadlocks when two transfers run in opposite directions concurrently.
  FOR v_locked IN
    SELECT inv.id
    FROM public.inventory inv
    JOIN public.stock_transfer_items sti
      ON sti.product_id = inv.product_id
     AND sti.transfer_id = v_transfer.id
    WHERE inv.business_id = v_transfer.business_id
      AND inv.warehouse_id IN (v_transfer.from_warehouse_id, v_transfer.to_warehouse_id)
    ORDER BY inv.warehouse_id, inv.product_id
    FOR UPDATE OF inv
  LOOP
    NULL;
  END LOOP;

  FOR v_item IN
    SELECT sti.product_id, sti.quantity
    FROM public.stock_transfer_items sti
    WHERE sti.transfer_id = v_transfer.id
    ORDER BY sti.product_id
  LOOP
    SELECT inv.quantity
      INTO v_source_quantity
    FROM public.inventory inv
    WHERE inv.business_id = v_transfer.business_id
      AND inv.product_id = v_item.product_id
      AND inv.warehouse_id = v_transfer.from_warehouse_id;

    IF NOT FOUND OR v_source_quantity < v_item.quantity THEN
      RAISE EXCEPTION 'Stok tidak cukup untuk salah satu barang. Transfer dibatalkan.';
    END IF;

    IF NOT EXISTS (
      SELECT 1
      FROM public.inventory inv
      WHERE inv.business_id = v_transfer.business_id
        AND inv.product_id = v_item.product_id
        AND inv.warehouse_id = v_transfer.from_warehouse_id
        AND inv.average_cost >= 0
    ) THEN
      RAISE EXCEPTION 'HPP gudang asal tidak valid';
    END IF;
  END LOOP;

  FOR v_item IN
    SELECT sti.product_id, sti.quantity
    FROM public.stock_transfer_items sti
    WHERE sti.transfer_id = v_transfer.id
    ORDER BY sti.product_id
  LOOP
    UPDATE public.inventory inv
    SET quantity = inv.quantity - v_item.quantity,
        updated_at = pg_catalog.now()
    WHERE inv.business_id = v_transfer.business_id
      AND inv.product_id = v_item.product_id
      AND inv.warehouse_id = v_transfer.from_warehouse_id
      AND inv.quantity >= v_item.quantity;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 1 THEN
      RAISE EXCEPTION 'Stok sumber berubah atau tidak cukup; transfer dibatalkan';
    END IF;

    UPDATE public.inventory inv
    SET quantity = inv.quantity + v_item.quantity,
        updated_at = pg_catalog.now()
    WHERE inv.business_id = v_transfer.business_id
      AND inv.product_id = v_item.product_id
      AND inv.warehouse_id = v_transfer.to_warehouse_id;

    GET DIAGNOSTICS v_rows = ROW_COUNT;
    IF v_rows <> 1 THEN
      RAISE EXCEPTION 'Saldo gudang tujuan tidak dapat diperbarui';
    END IF;

    -- The inventory cost trigger reads the source warehouse's moving average
    -- and applies it to the destination weighted average on transfer_in.
    INSERT INTO public.stock_movements (
      business_id, product_id, warehouse_id, movement_type,
      quantity_change, reference_type, reference_id, notes, created_by
    )
    VALUES
      (
        v_transfer.business_id, v_item.product_id, v_transfer.from_warehouse_id,
        'transfer_out', -v_item.quantity, 'stock_transfer', v_transfer.id,
        'Transfer keluar ke gudang tujuan', auth.uid()
      ),
      (
        v_transfer.business_id, v_item.product_id, v_transfer.to_warehouse_id,
        'transfer_in', v_item.quantity, 'stock_transfer', v_transfer.id,
        'Transfer masuk dari gudang asal', auth.uid()
      );
  END LOOP;

  UPDATE public.stock_transfers
  SET status = 'approved',
      approved_by = auth.uid(),
      approved_at = pg_catalog.now()
  WHERE id = v_transfer.id
    AND business_id = v_transfer.business_id
    AND status = 'draft';

  GET DIAGNOSTICS v_rows = ROW_COUNT;
  IF v_rows <> 1 THEN
    RAISE EXCEPTION 'Status transfer berubah; persetujuan dibatalkan';
  END IF;

  INSERT INTO public.audit_logs (
    business_id, user_id, action, table_name, record_id, details
  )
  VALUES (
    v_transfer.business_id, auth.uid(), 'stock_transfer_approved',
    'stock_transfers', v_transfer.id,
    pg_catalog.jsonb_build_object(
      'from_branch_id', v_transfer.from_branch_id,
      'to_branch_id', v_transfer.to_branch_id,
      'from_warehouse_id', v_transfer.from_warehouse_id,
      'to_warehouse_id', v_transfer.to_warehouse_id,
      'lines', v_transfer.total_lines
    )
  );
END;
$function$;

REVOKE ALL ON FUNCTION public.approve_stock_transfer(uuid) FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.approve_stock_transfer(uuid) TO authenticated;
