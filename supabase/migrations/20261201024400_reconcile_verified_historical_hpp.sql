-- Reconcile only historical paid sale items whose original HPP is provable.
-- Evidence required:
--   1) product row has never been updated since creation;
--   2) product.create audit records the exact branch, warehouse and opening qty;
--   3) the opening movement is at the product creation timestamp;
--   4) exactly one matching sale movement exists for the sale item;
--   5) no purchase/transfer/adjustment/return movement occurred between opening and sale.
-- The original checkout implementation stored products.cost_price on sale_items.
-- No stock, sale totals, payments, or product catalog values are changed.

BEGIN;
SET LOCAL statement_timeout = '30s';
SET LOCAL lock_timeout = '5s';

CREATE TEMP TABLE smartpos_hpp_reconciliation_candidates
ON COMMIT DROP
AS
SELECT
  si.id AS sale_item_id,
  si.business_id,
  si.sale_id,
  si.product_id,
  si.quantity,
  p.cost_price,
  p.created_at AS product_created_at,
  p.updated_at AS product_updated_at,
  s.created_at AS sale_at,
  w.id AS warehouse_id,
  opening.opening_movement_id,
  sale_move.sale_movement_id,
  creation.product_creation_audit_id,
  opening.opening_quantity
FROM public.sale_items si
JOIN public.sales s
  ON s.id = si.sale_id
 AND s.business_id = si.business_id
 AND s.status = 'paid'
JOIN public.products p
  ON p.id = si.product_id
 AND p.business_id = si.business_id
JOIN LATERAL (
  SELECT
    sm.warehouse_id,
    (array_agg(sm.id))[1] AS sale_movement_id
  FROM public.stock_movements sm
  WHERE sm.business_id = si.business_id
    AND sm.product_id = si.product_id
    AND sm.reference_type = 'sale'
    AND sm.reference_id = s.id
    AND sm.movement_type = 'sale'
    AND sm.quantity_change = -si.quantity
    AND sm.created_at = s.created_at
  GROUP BY sm.warehouse_id
  HAVING count(*) = 1
) sale_move ON true
JOIN public.warehouses w
  ON w.id = sale_move.warehouse_id
 AND w.business_id = si.business_id
 AND w.branch_id = s.branch_id
JOIN LATERAL (
  SELECT
    (array_agg(sm.id))[1] AS opening_movement_id,
    sum(sm.quantity_change) AS opening_quantity
  FROM public.stock_movements sm
  WHERE sm.business_id = si.business_id
    AND sm.product_id = si.product_id
    AND sm.warehouse_id = w.id
    AND sm.movement_type = 'opening'
    AND sm.reference_type = 'product'
    AND sm.created_at = p.created_at
  HAVING count(*) = 1
     AND sum(sm.quantity_change) > 0
) opening ON true
JOIN LATERAL (
  SELECT
    (array_agg(a.id))[1] AS product_creation_audit_id,
    (array_agg(a.details))[1] AS details
  FROM public.audit_logs a
  WHERE a.business_id = si.business_id
    AND a.table_name = 'products'
    AND a.record_id = p.id
    AND a.action = 'product.create'
    AND a.created_at = p.created_at
  HAVING count(*) = 1
) creation ON true
WHERE si.unit_cost IS NULL
  AND p.created_at <= s.created_at
  AND p.updated_at = p.created_at
  AND p.cost_price >= 0
  AND creation.details->>'warehouse_id' = w.id::text
  AND creation.details->>'branch_id' = s.branch_id::text
  AND nullif(creation.details->>'initial_quantity', '')::numeric = opening.opening_quantity
  AND NOT EXISTS (
    SELECT 1
    FROM public.audit_logs a
    WHERE a.business_id = si.business_id
      AND a.table_name = 'products'
      AND a.record_id = p.id
      AND a.action IN ('product_updated', 'product.update')
      AND a.created_at > p.created_at
      AND a.created_at <= s.created_at
  )
  AND NOT EXISTS (
    SELECT 1
    FROM public.stock_movements sm2
    WHERE sm2.business_id = si.business_id
      AND sm2.product_id = si.product_id
      AND sm2.warehouse_id = w.id
      AND sm2.created_at >= p.created_at
      AND sm2.created_at <= s.created_at
      AND sm2.id <> opening.opening_movement_id
      AND NOT (
        sm2.movement_type = 'sale'
        AND sm2.reference_type = 'sale'
      )
  );

DO $preflight$
DECLARE
  v_missing bigint;
  v_eligible bigint;
BEGIN
  SELECT count(*) INTO v_missing
  FROM public.sale_items si
  JOIN public.sales s ON s.id = si.sale_id
  WHERE s.status = 'paid'
    AND si.unit_cost IS NULL;

  SELECT count(*) INTO v_eligible
  FROM pg_temp.smartpos_hpp_reconciliation_candidates;

  IF v_missing <> v_eligible THEN
    RAISE EXCEPTION
      'HPP reconciliation aborted: % paid sale item(s) are missing HPP, but only % have complete provenance.',
      v_missing, v_eligible;
  END IF;
END;
$preflight$;

CREATE TEMP TABLE smartpos_hpp_repaired
ON COMMIT DROP
AS
WITH repaired AS (
  UPDATE public.sale_items si
  SET unit_cost = c.cost_price
  FROM pg_temp.smartpos_hpp_reconciliation_candidates c
  WHERE si.id = c.sale_item_id
    AND si.business_id = c.business_id
    AND si.unit_cost IS NULL
  RETURNING
    si.id AS sale_item_id,
    si.business_id,
    si.sale_id,
    si.product_id,
    si.unit_cost
)
SELECT
  r.*,
  c.product_created_at,
  c.product_updated_at,
  c.sale_at,
  c.warehouse_id,
  c.opening_movement_id,
  c.sale_movement_id,
  c.product_creation_audit_id,
  c.opening_quantity
FROM repaired r
JOIN pg_temp.smartpos_hpp_reconciliation_candidates c
  ON c.sale_item_id = r.sale_item_id;

INSERT INTO public.audit_logs (
  business_id,
  user_id,
  action,
  table_name,
  record_id,
  details
)
SELECT
  r.business_id,
  NULL,
  'sale_item.hpp_reconciled',
  'sale_items',
  r.sale_item_id,
  jsonb_build_object(
    'method', 'verified_opening_stock_reconstruction',
    'cost_source', 'products.cost_price_at_creation',
    'cost_price_at_sale', r.unit_cost,
    'product_created_at', r.product_created_at,
    'product_updated_at', r.product_updated_at,
    'sale_at', r.sale_at,
    'warehouse_id', r.warehouse_id,
    'opening_quantity', r.opening_quantity,
    'opening_movement_id', r.opening_movement_id,
    'sale_movement_id', r.sale_movement_id,
    'product_creation_audit_id', r.product_creation_audit_id,
    'sale_id', r.sale_id,
    'note', 'Original checkout snapshotted products.cost_price; product unchanged since creation and stock history contains only opening plus sales before this sale.'
  )
FROM pg_temp.smartpos_hpp_repaired r;

DO $verify$
DECLARE
  v_candidate_count bigint;
  v_repaired_count bigint;
  v_audit_count bigint;
  v_missing_after bigint;
BEGIN
  SELECT count(*) INTO v_candidate_count
  FROM pg_temp.smartpos_hpp_reconciliation_candidates;

  SELECT count(*) INTO v_repaired_count
  FROM pg_temp.smartpos_hpp_repaired;

  SELECT count(*) INTO v_audit_count
  FROM public.audit_logs a
  JOIN pg_temp.smartpos_hpp_repaired r
    ON r.sale_item_id = a.record_id
  WHERE a.table_name = 'sale_items'
    AND a.action = 'sale_item.hpp_reconciled'
    AND a.details->>'method' = 'verified_opening_stock_reconstruction'
    AND (a.details->>'cost_price_at_sale')::numeric = r.unit_cost;

  SELECT count(*) INTO v_missing_after
  FROM public.sale_items si
  JOIN public.sales s ON s.id = si.sale_id
  WHERE s.status = 'paid'
    AND si.unit_cost IS NULL;

  IF v_candidate_count <> v_repaired_count
     OR v_repaired_count <> v_audit_count
     OR v_missing_after <> 0 THEN
    RAISE EXCEPTION
      'HPP reconciliation verification failed (candidates %, repaired %, audit %, missing after %).',
      v_candidate_count, v_repaired_count, v_audit_count, v_missing_after;
  END IF;

  RAISE NOTICE 'Reconciled % historical paid sale item(s) with verified source evidence.',
    v_repaired_count;
END;
$verify$;

COMMIT;
