-- Rollback-only integration test for per-warehouse moving weighted-average HPP.
-- Exercises opening stock, purchase, sale snapshot, customer return, supplier
-- return, cross-branch transfer, and positive stock adjustment.

BEGIN;

DO $test$
DECLARE
  v_business_id uuid;
  v_branch_a uuid;
  v_branch_b uuid;
  v_warehouse_a uuid;
  v_warehouse_b uuid;
  v_product_id uuid;
  v_catalog_cost numeric(14,2);
  v_purchase_id uuid;
  v_purchase_id_2 uuid;
  v_sale_id uuid;
  v_sale_id_b uuid;
  v_sale_item_cost numeric(14,2);
  v_return_id uuid;
  v_transfer_id uuid;
  v_avg_a numeric(14,2);
  v_avg_b numeric(14,2);
  v_expected numeric(14,2);
BEGIN
  SELECT p.business_id, b.id, p.id, p.cost_price
    INTO v_business_id, v_branch_a, v_product_id, v_catalog_cost
  FROM public.products p
  JOIN public.branches b
    ON b.business_id = p.business_id AND b.is_active = true
  JOIN public.warehouses w
    ON w.business_id = b.business_id AND w.branch_id = b.id AND w.is_active = true
  WHERE p.is_active = true AND p.cost_price > 0
  ORDER BY p.name LIMIT 1;

  IF NOT FOUND THEN
    RAISE EXCEPTION 'Produk dan cabang aktif dengan harga modal positif tidak ditemukan.';
  END IF;

  INSERT INTO public.branches (business_id, name, is_active)
  VALUES (
    v_business_id,
    'TEST HPP BRANCH ' || pg_catalog.substr(pg_catalog.gen_random_uuid()::text, 1, 8),
    true
  ) RETURNING id INTO v_branch_b;

  INSERT INTO public.warehouses (business_id, branch_id, name, is_active)
  VALUES (
    v_business_id, v_branch_a,
    'TEST HPP WAREHOUSE A ' || pg_catalog.substr(pg_catalog.gen_random_uuid()::text, 1, 8),
    true
  ) RETURNING id INTO v_warehouse_a;

  INSERT INTO public.warehouses (business_id, branch_id, name, is_active)
  VALUES (
    v_business_id, v_branch_b,
    'TEST HPP WAREHOUSE B ' || pg_catalog.substr(pg_catalog.gen_random_uuid()::text, 1, 8),
    true
  ) RETURNING id INTO v_warehouse_b;

  INSERT INTO public.inventory (business_id, product_id, warehouse_id, quantity, average_cost)
  VALUES (v_business_id, v_product_id, v_warehouse_a, 10, 0);

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_a, 'opening',
    10, 'product', 'Rollback test opening stock'
  );

  SELECT i.average_cost INTO v_avg_a
  FROM public.inventory i
  WHERE i.business_id = v_business_id
    AND i.product_id = v_product_id AND i.warehouse_id = v_warehouse_a;

  IF v_avg_a IS DISTINCT FROM v_catalog_cost THEN
    RAISE EXCEPTION 'Opening cost salah. Expected %, got %.', v_catalog_cost, v_avg_a;
  END IF;

  INSERT INTO public.purchase_orders (
    business_id, branch_id, warehouse_id, purchase_no, status, total
  ) VALUES (
    v_business_id, v_branch_a, v_warehouse_a,
    'TEST-PO-' || pg_catalog.gen_random_uuid()::text, 'received', 70000
  ) RETURNING id INTO v_purchase_id;

  INSERT INTO public.purchase_items (
    business_id, purchase_id, product_id, quantity, unit_cost, line_total
  ) VALUES (v_business_id, v_purchase_id, v_product_id, 10, 7000, 70000);

  UPDATE public.inventory SET quantity = quantity + 10
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_a;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_a, 'purchase',
    10, 'purchase', v_purchase_id, 'Rollback test first purchase'
  );

  v_expected := ROUND((10 * v_catalog_cost + 10 * 7000) / 20, 2);
  SELECT i.average_cost INTO v_avg_a
  FROM public.inventory i
  WHERE i.business_id = v_business_id AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_a;
  IF v_avg_a IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'Weighted average pembelian pertama salah. Expected %, got %.', v_expected, v_avg_a;
  END IF;

  INSERT INTO public.sales (
    business_id, branch_id, invoice_no, status, subtotal, discount, tax, total
  ) VALUES (
    v_business_id, v_branch_a,
    'TEST-SALE-' || pg_catalog.gen_random_uuid()::text,
    'paid', 20000, 0, 0, 20000
  ) RETURNING id INTO v_sale_id;

  INSERT INTO public.sale_items (
    business_id, sale_id, product_id, product_name,
    quantity, unit_price, unit_cost, discount, line_total
  )
  SELECT v_business_id, v_sale_id, p.id, p.name, 2, 10000, 999, 0, 20000
  FROM public.products p
  WHERE p.id = v_product_id AND p.business_id = v_business_id;

  UPDATE public.inventory SET quantity = quantity - 2
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_a;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_a, 'sale',
    -2, 'sale', v_sale_id, 'Rollback test sale'
  );

  SELECT si.unit_cost INTO v_sale_item_cost
  FROM public.sale_items si
  WHERE si.business_id = v_business_id AND si.sale_id = v_sale_id
    AND si.product_id = v_product_id;

  IF v_sale_item_cost IS DISTINCT FROM v_avg_a THEN
    RAISE EXCEPTION 'Snapshot HPP tidak memakai biaya gudang A. Expected %, got %.', v_avg_a, v_sale_item_cost;
  END IF;

  INSERT INTO public.purchase_orders (
    business_id, branch_id, warehouse_id, purchase_no, status, total
  ) VALUES (
    v_business_id, v_branch_a, v_warehouse_a,
    'TEST-PO-' || pg_catalog.gen_random_uuid()::text, 'received', 90000
  ) RETURNING id INTO v_purchase_id_2;

  INSERT INTO public.purchase_items (
    business_id, purchase_id, product_id, quantity, unit_cost, line_total
  ) VALUES (v_business_id, v_purchase_id_2, v_product_id, 10, 9000, 90000);

  UPDATE public.inventory SET quantity = quantity + 10
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_a;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_a, 'purchase',
    10, 'purchase', v_purchase_id_2, 'Rollback test second purchase'
  );

  v_expected := ROUND((18 * v_avg_a + 10 * 9000) / 28, 2);
  SELECT i.average_cost INTO v_avg_a
  FROM public.inventory i
  WHERE i.business_id = v_business_id AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_a;
  IF v_avg_a IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'Weighted average pembelian kedua salah. Expected %, got %.', v_expected, v_avg_a;
  END IF;

  INSERT INTO public.sale_returns (
    business_id, branch_id, sale_id, return_no, reason, refund_method, restock
  ) VALUES (
    v_business_id, v_branch_a, v_sale_id,
    'TEST-RET-' || pg_catalog.gen_random_uuid()::text,
    'Rollback test return', 'Tunai', true
  ) RETURNING id INTO v_return_id;

  UPDATE public.inventory SET quantity = quantity + 1
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_a;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_a, 'return',
    1, 'sale_return', v_return_id, 'Rollback test customer return'
  );

  v_expected := ROUND((28 * v_avg_a + v_sale_item_cost) / 29, 2);
  SELECT i.average_cost INTO v_avg_a
  FROM public.inventory i
  WHERE i.business_id = v_business_id AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_a;
  IF v_avg_a IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'HPP setelah retur pelanggan salah. Expected %, got %.', v_expected, v_avg_a;
  END IF;

  v_expected := v_avg_a;
  UPDATE public.inventory SET quantity = quantity - 1
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_a;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_a, 'return',
    -1, 'supplier_return', pg_catalog.gen_random_uuid(),
    'Rollback test supplier return'
  );

  SELECT i.average_cost INTO v_avg_a
  FROM public.inventory i
  WHERE i.business_id = v_business_id AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_a;
  IF v_avg_a IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'Retur supplier mengubah moving average. Expected %, got %.', v_expected, v_avg_a;
  END IF;

  INSERT INTO public.inventory (business_id, product_id, warehouse_id, quantity, average_cost)
  VALUES (v_business_id, v_product_id, v_warehouse_b, 5, 8000);

  INSERT INTO public.stock_transfers (
    business_id, from_branch_id, to_branch_id, from_warehouse_id,
    to_warehouse_id, transfer_no, status, total_lines
  ) VALUES (
    v_business_id, v_branch_a, v_branch_b, v_warehouse_a, v_warehouse_b,
    'TEST-TR-' || pg_catalog.gen_random_uuid()::text, 'approved', 1
  ) RETURNING id INTO v_transfer_id;

  UPDATE public.inventory SET quantity = quantity - 2
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_a;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_a, 'transfer_out',
    -2, 'stock_transfer', v_transfer_id, 'Rollback test transfer out'
  );

  UPDATE public.inventory SET quantity = quantity + 2
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_b;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_b, 'transfer_in',
    2, 'stock_transfer', v_transfer_id, 'Rollback test transfer in'
  );

  v_expected := ROUND((5 * 8000 + 2 * v_avg_a) / 7, 2);
  SELECT i.average_cost INTO v_avg_b
  FROM public.inventory i
  WHERE i.business_id = v_business_id AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_b;

  SELECT i.average_cost INTO v_expected
  FROM public.inventory i
  WHERE i.business_id = v_business_id AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_a;

  IF v_avg_b IS DISTINCT FROM ROUND((5 * 8000 + 2 * v_expected) / 7, 2)
     OR v_avg_b IS NOT DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'Transfer tidak menjaga HPP terpisah antar-gudang. Source %, destination %.', v_expected, v_avg_b;
  END IF;

  v_expected := v_avg_b;
  UPDATE public.inventory SET quantity = quantity + 2
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_b;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_b, 'adjustment',
    2, 'stock_opname', pg_catalog.gen_random_uuid(),
    'Rollback test positive stock adjustment'
  );

  SELECT i.average_cost INTO v_avg_b
  FROM public.inventory i
  WHERE i.business_id = v_business_id AND i.product_id = v_product_id
    AND i.warehouse_id = v_warehouse_b;
  IF v_avg_b IS DISTINCT FROM v_expected THEN
    RAISE EXCEPTION 'Penambahan stok opname mengubah HPP gudang.';
  END IF;

  INSERT INTO public.sales (
    business_id, branch_id, invoice_no, status, subtotal, discount, tax, total
  ) VALUES (
    v_business_id, v_branch_b,
    'TEST-SALE-' || pg_catalog.gen_random_uuid()::text,
    'paid', 10000, 0, 0, 10000
  ) RETURNING id INTO v_sale_id_b;

  INSERT INTO public.sale_items (
    business_id, sale_id, product_id, product_name,
    quantity, unit_price, unit_cost, discount, line_total
  )
  SELECT v_business_id, v_sale_id_b, p.id, p.name, 1, 10000, 999, 0, 10000
  FROM public.products p
  WHERE p.id = v_product_id AND p.business_id = v_business_id;

  UPDATE public.inventory SET quantity = quantity - 1
  WHERE business_id = v_business_id AND product_id = v_product_id
    AND warehouse_id = v_warehouse_b;

  INSERT INTO public.stock_movements (
    business_id, product_id, warehouse_id, movement_type,
    quantity_change, reference_type, reference_id, notes
  ) VALUES (
    v_business_id, v_product_id, v_warehouse_b, 'sale',
    -1, 'sale', v_sale_id_b, 'Rollback test sale from warehouse B'
  );

  SELECT si.unit_cost INTO v_sale_item_cost
  FROM public.sale_items si
  WHERE si.business_id = v_business_id AND si.sale_id = v_sale_id_b
    AND si.product_id = v_product_id;
  IF v_sale_item_cost IS DISTINCT FROM v_avg_b THEN
    RAISE EXCEPTION 'Snapshot HPP gudang B salah. Expected %, got %.', v_avg_b, v_sale_item_cost;
  END IF;

  RAISE NOTICE 'PASS: weighted average, sale snapshots, returns, transfers, stock opname, and warehouse cost isolation.';
END;
$test$;

ROLLBACK;
SELECT 'PASS: warehouse weighted-average HPP test rolled back cleanly.' AS result;