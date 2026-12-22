-- Read-only integrity audit for inventory warehouse isolation.
-- Safe to run repeatedly. This file performs SELECT statements only.
-- Run with an operator role that can inspect all business rows; ordinary
-- authenticated sessions may see only rows permitted by RLS.

WITH checks AS (
  SELECT
    'inventory_business_warehouse_mismatch'::text AS check_name,
    count(*)::bigint AS issue_count
  FROM public.inventory i
  JOIN public.warehouses w ON w.id = i.warehouse_id
  WHERE i.business_id <> w.business_id

  UNION ALL
  SELECT
    'inventory_business_product_mismatch',
    count(*)::bigint
  FROM public.inventory i
  JOIN public.products p ON p.id = i.product_id
  WHERE i.business_id <> p.business_id

  UNION ALL
  SELECT
    'inventory_negative_quantity',
    count(*)::bigint
  FROM public.inventory
  WHERE quantity < 0

  UNION ALL
  SELECT
    'inventory_negative_average_cost',
    count(*)::bigint
  FROM public.inventory
  WHERE average_cost < 0

  UNION ALL
  SELECT
    'duplicate_product_warehouse_balance',
    count(*)::bigint
  FROM (
    SELECT product_id, warehouse_id
    FROM public.inventory
    GROUP BY product_id, warehouse_id
    HAVING count(*) > 1
  ) duplicates

  UNION ALL
  SELECT
    'warehouse_branch_business_mismatch',
    count(*)::bigint
  FROM public.warehouses w
  JOIN public.branches b ON b.id = w.branch_id
  WHERE b.business_id <> w.business_id
)
SELECT check_name, issue_count
FROM checks
ORDER BY check_name;
