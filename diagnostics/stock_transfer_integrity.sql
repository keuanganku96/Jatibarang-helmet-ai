-- Read-only integrity audit for stock transfers.
-- Safe to run repeatedly. This file performs SELECT statements only.
-- Run in the Supabase SQL editor with an operator role that can inspect all
-- business rows; ordinary authenticated sessions may see only their RLS scope.

WITH transfer_lines AS (
  SELECT
    st.id,
    st.business_id,
    st.status,
    st.total_lines,
    st.from_branch_id,
    st.to_branch_id,
    st.from_warehouse_id,
    st.to_warehouse_id,
    st.approved_by,
    st.approved_at,
    count(sti.id) AS actual_lines,
    count(*) FILTER (
      WHERE sti.business_id <> st.business_id OR sti.quantity <= 0
    ) AS invalid_items
  FROM public.stock_transfers st
  LEFT JOIN public.stock_transfer_items sti ON sti.transfer_id = st.id
  GROUP BY st.id
),
checks AS (
  SELECT 'item_count_mismatch' AS check_name, count(*)::bigint AS issue_count
  FROM transfer_lines
  WHERE actual_lines <> total_lines

  UNION ALL
  SELECT 'invalid_item_business_or_quantity', count(*)::bigint
  FROM transfer_lines
  WHERE invalid_items > 0

  UNION ALL
  SELECT 'same_source_and_destination_warehouse', count(*)::bigint
  FROM transfer_lines
  WHERE from_warehouse_id = to_warehouse_id

  UNION ALL
  SELECT 'approved_without_approval_audit_fields', count(*)::bigint
  FROM transfer_lines
  WHERE status = 'approved'
    AND (approved_by IS NULL OR approved_at IS NULL)

  UNION ALL
  SELECT 'draft_with_approval_audit_fields', count(*)::bigint
  FROM transfer_lines
  WHERE status = 'draft'
    AND (approved_by IS NOT NULL OR approved_at IS NOT NULL)

  UNION ALL
  SELECT 'branch_warehouse_relationship_mismatch', count(*)::bigint
  FROM transfer_lines tl
  WHERE NOT EXISTS (
    SELECT 1 FROM public.warehouses w
    WHERE w.id = tl.from_warehouse_id
      AND w.business_id = tl.business_id
      AND w.branch_id = tl.from_branch_id
  )
  OR NOT EXISTS (
    SELECT 1 FROM public.warehouses w
    WHERE w.id = tl.to_warehouse_id
      AND w.business_id = tl.business_id
      AND w.branch_id = tl.to_branch_id
  )

  UNION ALL
  SELECT 'approved_transfer_movement_count_mismatch', count(*)::bigint
  FROM transfer_lines tl
  WHERE tl.status = 'approved'
    AND (
      SELECT count(*)
      FROM public.stock_movements sm
      WHERE sm.reference_type = 'stock_transfer'
        AND sm.reference_id = tl.id
    ) <> tl.actual_lines * 2
)
SELECT check_name, issue_count
FROM checks
ORDER BY check_name;
