-- Regression tests for Owner-only stock-opname approval.
-- All fixtures and stock changes are rolled back at the end.

BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '5s';

DO $test$
DECLARE
  v_business_id uuid;
  v_owner_id uuid;
  v_branch_id uuid;
  v_warehouse_id uuid;
  v_product_id uuid;
  v_before_quantity numeric(15,3);
  v_before_average_cost numeric(14,2);
  v_opname_id uuid;
  v_invalid_opname_id uuid;
  v_test_branch_id uuid;
  v_test_warehouse_id uuid;
  v_error text;
  v_after_quantity numeric(15,3);
  v_after_average_cost numeric(14,2);
  v_movement_count bigint;
  v_audit_count bigint;
BEGIN
  SELECT bm.business_id, bm.user_id
    INTO v_business_id, v_owner_id
  FROM public.business_members bm
  WHERE bm.role = 'owner'
    AND bm.is_active = true
  ORDER BY bm.created_at
  LIMIT 1;

  IF v_business_id IS NULL OR v_owner_id IS NULL THEN
    RAISE EXCEPTION 'Test requires an active Owner membership';
  END IF;

  SELECT b.id, w.id
    INTO v_branch_id, v_warehouse_id
  FROM public.branches b
  JOIN public.warehouses w
    ON w.branch_id = b.id
   AND w.business_id = b.business_id
  WHERE b.business_id = v_business_id
    AND b.is_active = true
    AND w.is_active = true
  ORDER BY b.created_at, w.created_at
  LIMIT 1;

  IF v_branch_id IS NULL OR v_warehouse_id IS NULL THEN
    RAISE EXCEPTION 'Test requires an active branch and matching warehouse';
  END IF;

  SELECT i.product_id, i.quantity, i.average_cost
    INTO v_product_id, v_before_quantity, v_before_average_cost
  FROM public.inventory i
  JOIN public.products p
    ON p.id = i.product_id
   AND p.business_id = i.business_id
  WHERE i.business_id = v_business_id
    AND i.warehouse_id = v_warehouse_id
    AND i.quantity > 0
  ORDER BY p.name
  LIMIT 1;

  IF v_product_id IS NULL THEN
    RAISE EXCEPTION 'Test requires one positive inventory balance';
  END IF;

  INSERT INTO public.stock_opnames (
    business_id, branch_id, warehouse_id, opname_no, status,
    total_lines, total_difference, created_by
  )
  VALUES (
    v_business_id, v_branch_id, v_warehouse_id,
    'TEST-' || upper(replace(gen_random_uuid()::text, '-', '')),
    'draft', 1, 1, v_owner_id
  )
  RETURNING id INTO v_opname_id;

  INSERT INTO public.stock_opname_items (
    opname_id, business_id, product_id,
    system_quantity, counted_quantity, difference
  )
  VALUES (
    v_opname_id, v_business_id, v_product_id,
    v_before_quantity, v_before_quantity + 1, 1
  );

  PERFORM pg_catalog.set_config('request.jwt.claim.sub', v_owner_id::text, true);
  PERFORM pg_catalog.set_config(
    'request.jwt.claims',
    pg_catalog.jsonb_build_object('sub', v_owner_id, 'role', 'authenticated')::text,
    true
  );

  -- Admin must not approve a stock adjustment, even when assigned to the business.
  UPDATE public.business_members
  SET role = 'admin'
  WHERE business_id = v_business_id
    AND user_id = v_owner_id
    AND is_active = true;

  BEGIN
    PERFORM public.approve_stock_opname(v_opname_id);
    RAISE EXCEPTION 'TEST_ASSERTION: Admin unexpectedly approved stock opname';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
    IF v_error NOT LIKE 'Persetujuan stok opname hanya dapat dilakukan Owner%' THEN
      RAISE EXCEPTION 'Unexpected Admin approval result: %', v_error;
    END IF;
  END;

  SELECT i.quantity
    INTO v_after_quantity
  FROM public.inventory i
  WHERE i.business_id = v_business_id
    AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_id;

  IF v_after_quantity IS DISTINCT FROM v_before_quantity THEN
    RAISE EXCEPTION 'Admin denial changed inventory';
  END IF;

  UPDATE public.business_members
  SET role = 'owner'
  WHERE business_id = v_business_id
    AND user_id = v_owner_id
    AND is_active = true;

  -- Owner approval succeeds and writes one movement plus one audit event.
  PERFORM public.approve_stock_opname(v_opname_id);

  SELECT i.quantity, i.average_cost
    INTO v_after_quantity, v_after_average_cost
  FROM public.inventory i
  WHERE i.business_id = v_business_id
    AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_id;

  SELECT count(*) INTO v_movement_count
  FROM public.stock_movements sm
  WHERE sm.business_id = v_business_id
    AND sm.reference_type = 'stock_opname'
    AND sm.reference_id = v_opname_id;

  SELECT count(*) INTO v_audit_count
  FROM public.audit_logs a
  WHERE a.business_id = v_business_id
    AND a.table_name = 'stock_opnames'
    AND a.record_id = v_opname_id
    AND a.action = 'stock_opname_approved';

  IF v_after_quantity IS DISTINCT FROM (v_before_quantity + 1)
     OR v_after_average_cost IS DISTINCT FROM v_before_average_cost
     OR v_movement_count <> 1
     OR v_audit_count <> 1
     OR NOT EXISTS (
       SELECT 1 FROM public.stock_opnames o
       WHERE o.id = v_opname_id
         AND o.status = 'approved'
         AND o.approved_by = v_owner_id
     ) THEN
    RAISE EXCEPTION 'Owner approval verification failed';
  END IF;

  -- A second approval must be rejected and must not duplicate movements.
  BEGIN
    PERFORM public.approve_stock_opname(v_opname_id);
    RAISE EXCEPTION 'TEST_ASSERTION: duplicate approval unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
    IF v_error NOT LIKE 'Dokumen opname sudah diproses%' THEN
      RAISE EXCEPTION 'Unexpected duplicate approval result: %', v_error;
    END IF;
  END;

  -- A warehouse belonging to another branch in the same business is rejected.
  INSERT INTO public.branches (business_id, name)
  VALUES (v_business_id, 'TEST-OPNAME-' || upper(substr(gen_random_uuid()::text, 1, 8)))
  RETURNING id INTO v_test_branch_id;

  INSERT INTO public.warehouses (business_id, branch_id, name)
  VALUES (
    v_business_id, v_test_branch_id,
    'TEST-WAREHOUSE-' || upper(substr(gen_random_uuid()::text, 1, 8))
  )
  RETURNING id INTO v_test_warehouse_id;

  INSERT INTO public.stock_opnames (
    business_id, branch_id, warehouse_id, opname_no, status,
    total_lines, total_difference, created_by
  )
  VALUES (
    v_business_id, v_branch_id, v_test_warehouse_id,
    'TEST-INVALID-' || upper(replace(gen_random_uuid()::text, '-', '')),
    'draft', 0, 0, v_owner_id
  )
  RETURNING id INTO v_invalid_opname_id;

  BEGIN
    PERFORM public.approve_stock_opname(v_invalid_opname_id);
    RAISE EXCEPTION 'TEST_ASSERTION: mismatched branch/warehouse unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
    IF v_error NOT LIKE 'Gudang stok opname tidak sesuai dengan cabang atau bisnis%' THEN
      RAISE EXCEPTION 'Unexpected branch/warehouse validation result: %', v_error;
    END IF;
  END;

  -- Missing JWT identity must fail before any lookup or mutation.
  PERFORM pg_catalog.set_config('request.jwt.claim.sub', '', true);
  PERFORM pg_catalog.set_config('request.jwt.claims', '{}', true);

  BEGIN
    PERFORM public.approve_stock_opname(v_invalid_opname_id);
    RAISE EXCEPTION 'TEST_ASSERTION: unauthenticated approval unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error = MESSAGE_TEXT;
    IF v_error NOT LIKE 'Sesi login tidak valid%' THEN
      RAISE EXCEPTION 'Unexpected unauthenticated approval result: %', v_error;
    END IF;
  END;

  IF has_function_privilege('anon', 'public.approve_stock_opname(uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.approve_stock_opname(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.approve_stock_opname(uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.create_stock_opname(uuid,uuid,jsonb,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.create_stock_opname(uuid,uuid,jsonb,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'Stock-opname RPC execution grants are not authenticated-only';
  END IF;
END;
$test$;

ROLLBACK;
