-- Rollback-only integration test for purchase branch/warehouse isolation.
-- Creates a temporary second branch and warehouse, receives one product there,
-- proves the source warehouse is unchanged, and rejects mismatched branch/warehouse pairs.
-- All inserted rows and stock mutations are rolled back.

BEGIN;

DO $test$
DECLARE
  v_business_id uuid;
  v_user_id uuid;
  v_branch_a uuid;
  v_warehouse_a uuid;
  v_branch_b uuid := pg_catalog.gen_random_uuid();
  v_warehouse_b uuid := pg_catalog.gen_random_uuid();
  v_product_id uuid;
  v_purchase_id uuid;
  v_key uuid := 'b0d46b68-9ad4-44d1-9c4a-6c8dce7fbdf1';
  v_bad_key_a uuid := 'c1e57c79-ae5f-45e2-8d5b-7d9def80c0a2';
  v_bad_key_b uuid := 'd2f68d8a-bf60-46f3-9e6c-8e0ef091d1b3';
  v_items jsonb;
  v_stock_a_before numeric;
  v_stock_a_after numeric;
  v_stock_b_after numeric;
  v_movement_count bigint;
  v_purchase_branch uuid;
  v_purchase_warehouse uuid;
BEGIN
  SELECT b.id, bm.user_id, br.id, w.id, p.id
    INTO v_business_id, v_user_id, v_branch_a, v_warehouse_a, v_product_id
  FROM public.businesses b
  JOIN public.business_members bm
    ON bm.business_id=b.id
   AND bm.is_active=true
   AND bm.role IN ('owner','admin')
  JOIN public.branches br
    ON br.business_id=b.id AND br.is_active=true
  JOIN public.warehouses w
    ON w.business_id=b.id AND w.branch_id=br.id AND w.is_active=true
  JOIN public.products p
    ON p.business_id=b.id AND p.is_active=true
  JOIN public.inventory i
    ON i.business_id=b.id AND i.product_id=p.id AND i.warehouse_id=w.id
  ORDER BY b.created_at DESC, p.created_at
  LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Tidak ditemukan bisnis, Owner/Admin aktif, cabang, gudang, produk, dan saldo inventory untuk uji isolasi.';
  END IF;

  PERFORM pg_catalog.set_config('request.jwt.claim.sub', v_user_id::text, true);
  PERFORM pg_catalog.set_config(
    'request.jwt.claims',
    pg_catalog.jsonb_build_object('sub', v_user_id, 'role', 'authenticated')::text,
    true
  );
  PERFORM pg_catalog.set_config('request.jwt.claim.role', 'authenticated', true);

  IF auth.uid() IS DISTINCT FROM v_user_id THEN
    RAISE EXCEPTION 'JWT test context tidak terbaca oleh auth.uid().';
  END IF;

  INSERT INTO public.branches(id, business_id, name, is_active)
  VALUES (
    v_branch_b, v_business_id,
    'TEST BRANCH ISOLATION ' || pg_catalog.substr(v_branch_b::text, 1, 8),
    true
  );

  INSERT INTO public.warehouses(id, business_id, branch_id, name, is_active)
  VALUES (
    v_warehouse_b, v_business_id, v_branch_b,
    'TEST WAREHOUSE ISOLATION ' || pg_catalog.substr(v_warehouse_b::text, 1, 8),
    true
  );

  IF NOT private.smartpos_can_access_branch(v_business_id, v_branch_b) THEN
    RAISE EXCEPTION 'Owner/Admin test user seharusnya dapat mengakses cabang uji.';
  END IF;

  SELECT i.quantity INTO v_stock_a_before
  FROM public.inventory i
  WHERE i.business_id=v_business_id
    AND i.product_id=v_product_id
    AND i.warehouse_id=v_warehouse_a;

  v_items := pg_catalog.jsonb_build_array(
    pg_catalog.jsonb_build_object(
      'product_id', v_product_id,
      'quantity', 2,
      'unit_cost', 1000
    )
  );

  SELECT r.purchase_id INTO v_purchase_id
  FROM public.receive_purchase(
    v_business_id, v_branch_b, v_warehouse_b, NULL,
    v_items, 'Rollback test: branch/warehouse isolation',
    NULL, NULL, 0, 'Tunai', NULL, v_key
  ) r;

  SELECT i.quantity INTO v_stock_a_after
  FROM public.inventory i
  WHERE i.business_id=v_business_id
    AND i.product_id=v_product_id
    AND i.warehouse_id=v_warehouse_a;

  SELECT coalesce(i.quantity,0) INTO v_stock_b_after
  FROM (SELECT 1) seed
  LEFT JOIN public.inventory i
    ON i.business_id=v_business_id
   AND i.product_id=v_product_id
   AND i.warehouse_id=v_warehouse_b;

  SELECT po.branch_id, po.warehouse_id
    INTO v_purchase_branch, v_purchase_warehouse
  FROM public.purchase_orders po
  WHERE po.id=v_purchase_id AND po.business_id=v_business_id;

  SELECT count(*) INTO v_movement_count
  FROM public.stock_movements sm
  WHERE sm.business_id=v_business_id
    AND sm.reference_type='purchase'
    AND sm.reference_id=v_purchase_id
    AND sm.warehouse_id=v_warehouse_b
    AND sm.quantity_change=2;

  IF v_purchase_id IS NULL
     OR v_purchase_branch IS DISTINCT FROM v_branch_b
     OR v_purchase_warehouse IS DISTINCT FROM v_warehouse_b
     OR v_stock_a_after IS DISTINCT FROM v_stock_a_before
     OR v_stock_b_after IS DISTINCT FROM 2
     OR v_movement_count<>1 THEN
    RAISE EXCEPTION 'Penerimaan tidak terisolasi pada gudang/cabang tujuan.';
  END IF;

  BEGIN
    PERFORM * FROM public.receive_purchase(
      v_business_id, v_branch_a, v_warehouse_b, NULL,
      v_items, 'Rollback test: mismatched warehouse',
      NULL, NULL, 0, 'Tunai', NULL, v_bad_key_a
    );
    RAISE EXCEPTION 'TEST_FAILED_BRANCH_A_ACCEPTED_WAREHOUSE_B';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM='TEST_FAILED_BRANCH_A_ACCEPTED_WAREHOUSE_B' THEN RAISE; END IF;
    IF position('Gudang penerimaan tidak valid.' IN SQLERRM)=0 THEN RAISE; END IF;
  END;

  BEGIN
    PERFORM * FROM public.receive_purchase(
      v_business_id, v_branch_b, v_warehouse_a, NULL,
      v_items, 'Rollback test: mismatched warehouse',
      NULL, NULL, 0, 'Tunai', NULL, v_bad_key_b
    );
    RAISE EXCEPTION 'TEST_FAILED_BRANCH_B_ACCEPTED_WAREHOUSE_A';
  EXCEPTION WHEN OTHERS THEN
    IF SQLERRM='TEST_FAILED_BRANCH_B_ACCEPTED_WAREHOUSE_A' THEN RAISE; END IF;
    IF position('Gudang penerimaan tidak valid.' IN SQLERRM)=0 THEN RAISE; END IF;
  END;

  IF EXISTS (
    SELECT 1 FROM public.purchase_orders
    WHERE business_id=v_business_id
      AND idempotency_key IN (v_bad_key_a, v_bad_key_b)
  ) THEN
    RAISE EXCEPTION 'Permintaan dengan pasangan branch/warehouse yang salah sempat membuat pembelian.';
  END IF;

  SELECT i.quantity INTO v_stock_a_after
  FROM public.inventory i
  WHERE i.business_id=v_business_id
    AND i.product_id=v_product_id
    AND i.warehouse_id=v_warehouse_a;

  IF v_stock_a_after IS DISTINCT FROM v_stock_a_before THEN
    RAISE EXCEPTION 'Penolakan pasangan gudang yang salah mengubah stok gudang asal.';
  END IF;

  RAISE NOTICE 'PASS: pembelian hanya menambah stok gudang tujuan; gudang lain tetap; dua pasangan cabang/gudang yang tidak cocok ditolak tanpa mutasi.';
END;
$test$;

ROLLBACK;
SELECT 'PASS: branch/warehouse isolation test rolled back cleanly.' AS result;
