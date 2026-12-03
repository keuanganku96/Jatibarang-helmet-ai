-- Regression tests for hardened stock-transfer approval.
-- Uses temporary branch/warehouse fixtures and rolls back every change.
BEGIN;
SET LOCAL statement_timeout='30s';
SET LOCAL lock_timeout='5s';
DO $test$
DECLARE
  v_business uuid; v_owner uuid; v_from_branch uuid; v_from_wh uuid;
  v_to_branch uuid; v_to_wh uuid; v_bad_branch uuid; v_bad_wh uuid;
  v_product uuid; v_before_qty numeric(15,3); v_before_cost numeric(14,2);
  v_after_qty numeric(15,3); v_dest_qty numeric(15,3); v_dest_cost numeric(14,2);
  v_transfer uuid; v_bad_transfer uuid; v_error text; v_movement_count bigint; v_audit_count bigint;
  v_qty numeric(14,3):=0.001;
BEGIN
  SELECT business_id,user_id INTO v_business,v_owner FROM public.business_members
  WHERE role='owner' AND is_active=true ORDER BY created_at LIMIT 1;
  IF v_business IS NULL THEN RAISE EXCEPTION 'Test requires active Owner membership'; END IF;
  SELECT b.id,w.id INTO v_from_branch,v_from_wh FROM public.branches b
  JOIN public.warehouses w ON w.branch_id=b.id AND w.business_id=b.business_id
  WHERE b.business_id=v_business AND b.is_active AND w.is_active ORDER BY b.created_at,w.created_at LIMIT 1;
  SELECT product_id,quantity,average_cost INTO v_product,v_before_qty,v_before_cost
  FROM public.inventory WHERE business_id=v_business AND warehouse_id=v_from_wh AND quantity>0
  ORDER BY product_id LIMIT 1;
  IF v_product IS NULL THEN RAISE EXCEPTION 'Test requires positive source stock'; END IF;
  IF v_before_qty < v_qty THEN v_qty:=v_before_qty; END IF;

  INSERT INTO public.branches(business_id,name) VALUES(v_business,'TEST-TRANSFER-'||substr(gen_random_uuid()::text,1,8)) RETURNING id INTO v_to_branch;
  INSERT INTO public.warehouses(business_id,branch_id,name) VALUES(v_business,v_to_branch,'TEST-WH-'||substr(gen_random_uuid()::text,1,8)) RETURNING id INTO v_to_wh;
  INSERT INTO public.branches(business_id,name) VALUES(v_business,'TEST-TRANSFER-BAD-'||substr(gen_random_uuid()::text,1,8)) RETURNING id INTO v_bad_branch;
  INSERT INTO public.warehouses(business_id,branch_id,name) VALUES(v_business,v_bad_branch,'TEST-WH-BAD-'||substr(gen_random_uuid()::text,1,8)) RETURNING id INTO v_bad_wh;

  PERFORM set_config('request.jwt.claim.sub',v_owner::text,true);
  PERFORM set_config('request.jwt.claims',jsonb_build_object('sub',v_owner,'role','authenticated')::text,true);

  v_transfer:=public.create_stock_transfer(v_from_wh,v_to_wh,jsonb_build_array(jsonb_build_object('product_id',v_product,'quantity',v_qty)),'Regression test transfer');
  PERFORM public.approve_stock_transfer(v_transfer);

  SELECT quantity INTO v_after_qty FROM public.inventory WHERE business_id=v_business AND product_id=v_product AND warehouse_id=v_from_wh;
  SELECT quantity,average_cost INTO v_dest_qty,v_dest_cost FROM public.inventory WHERE business_id=v_business AND product_id=v_product AND warehouse_id=v_to_wh;
  SELECT count(*) INTO v_movement_count FROM public.stock_movements WHERE business_id=v_business AND reference_type='stock_transfer' AND reference_id=v_transfer;
  SELECT count(*) INTO v_audit_count FROM public.audit_logs WHERE business_id=v_business AND table_name='stock_transfers' AND record_id=v_transfer AND action='stock_transfer_approved';
  IF v_after_qty IS DISTINCT FROM (v_before_qty-v_qty) OR v_dest_qty IS DISTINCT FROM v_qty OR v_dest_cost IS DISTINCT FROM v_before_cost OR v_movement_count<>2 OR v_audit_count<>1
     OR NOT EXISTS(SELECT 1 FROM public.stock_transfers WHERE id=v_transfer AND status='approved' AND approved_by=v_owner) THEN
    RAISE EXCEPTION 'Transfer stock/HPP/movement/audit verification failed';
  END IF;

  BEGIN
    PERFORM public.approve_stock_transfer(v_transfer);
    RAISE EXCEPTION 'TEST_ASSERTION: duplicate transfer approval unexpectedly succeeded';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
    IF v_error NOT LIKE 'Transfer sudah diproses%' THEN RAISE EXCEPTION 'Unexpected duplicate approval result: %',v_error; END IF;
  END;

  v_bad_transfer:=public.create_stock_transfer(v_from_wh,v_bad_wh,jsonb_build_array(jsonb_build_object('product_id',v_product,'quantity',v_qty)),'Invalid branch mapping test');
  UPDATE public.stock_transfers SET to_branch_id=v_to_branch WHERE id=v_bad_transfer;
  BEGIN
    PERFORM public.approve_stock_transfer(v_bad_transfer);
    RAISE EXCEPTION 'TEST_ASSERTION: mismatched destination branch unexpectedly approved';
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS v_error=MESSAGE_TEXT;
    IF v_error NOT LIKE 'Gudang asal atau tujuan tidak sesuai dengan bisnis/cabang%' THEN RAISE EXCEPTION 'Unexpected branch mismatch result: %',v_error; END IF;
  END;

  IF (SELECT quantity FROM public.inventory WHERE business_id=v_business AND product_id=v_product AND warehouse_id=v_from_wh) IS DISTINCT FROM v_after_qty
     OR EXISTS(SELECT 1 FROM public.inventory WHERE business_id=v_business AND product_id=v_product AND warehouse_id=v_bad_wh AND quantity<>0) THEN
    RAISE EXCEPTION 'Rejected transfer changed stock';
  END IF;

  IF has_function_privilege('anon','public.approve_stock_transfer(uuid)','EXECUTE')
     OR has_function_privilege('service_role','public.approve_stock_transfer(uuid)','EXECUTE')
     OR NOT has_function_privilege('authenticated','public.approve_stock_transfer(uuid)','EXECUTE') THEN
    RAISE EXCEPTION 'Transfer approval grants are not authenticated-only';
  END IF;
END;
$test$;
ROLLBACK;
