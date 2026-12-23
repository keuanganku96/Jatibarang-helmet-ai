-- Read-only preflight for the next stock-transfer workflow migration.
-- Run with an operator role that can inspect the full public schema.
-- This script performs SELECT statements only; it does not alter data or schema.

-- 1) Existing transfer population and status distribution.
SELECT
  'transfer_row_counts'::text AS check_name,
  jsonb_build_object(
    'headers', (SELECT count(*) FROM public.stock_transfers),
    'items', (SELECT count(*) FROM public.stock_transfer_items)
  ) AS result;

SELECT
  'transfer_status_distribution'::text AS check_name,
  coalesce(jsonb_object_agg(status, row_count), '{}'::jsonb) AS result
FROM (
  SELECT status, count(*) AS row_count
  FROM public.stock_transfers
  GROUP BY status
) s;

-- 2) Existing columns; useful before adding shipment/receipt metadata.
SELECT
  'stock_transfers_columns'::text AS check_name,
  coalesce(jsonb_agg(column_name ORDER BY ordinal_position), '[]'::jsonb) AS result
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'stock_transfers';

SELECT
  'stock_transfer_items_columns'::text AS check_name,
  coalesce(jsonb_agg(column_name ORDER BY ordinal_position), '[]'::jsonb) AS result
FROM information_schema.columns
WHERE table_schema = 'public' AND table_name = 'stock_transfer_items';

-- 3) RLS state for all four tables participating in the transfer lifecycle.
SELECT
  'transfer_related_rls'::text AS check_name,
  coalesce(jsonb_object_agg(c.relname, c.relrowsecurity ORDER BY c.relname), '{}'::jsonb) AS result
FROM pg_class c
JOIN pg_namespace n ON n.oid = c.relnamespace
WHERE n.nspname = 'public'
  AND c.relkind = 'r'
  AND c.relname IN ('stock_transfers', 'stock_transfer_items', 'inventory', 'stock_movements');

-- 4) Transfer RPC security metadata and effective execute grants.
SELECT
  'transfer_rpc_security'::text AS check_name,
  coalesce(
    jsonb_agg(
      jsonb_build_object(
        'signature', p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')',
        'security_definer', p.prosecdef,
        'config', p.proconfig,
        'anon_execute', has_function_privilege('anon', p.oid, 'EXECUTE'),
        'authenticated_execute', has_function_privilege('authenticated', p.oid, 'EXECUTE'),
        'service_role_execute', has_function_privilege('service_role', p.oid, 'EXECUTE')
      )
      ORDER BY p.proname
    ),
    '[]'::jsonb
  ) AS result
FROM pg_proc p
JOIN pg_namespace n ON n.oid = p.pronamespace
WHERE n.nspname = 'public'
  AND p.proname IN ('create_stock_transfer', 'approve_stock_transfer');

-- 5) Current status constraint definition; do not assume enum values from UI labels.
SELECT
  'transfer_status_constraints'::text AS check_name,
  coalesce(jsonb_agg(pg_get_constraintdef(con.oid) ORDER BY con.conname), '[]'::jsonb) AS result
FROM pg_constraint con
JOIN pg_class rel ON rel.oid = con.conrelid
JOIN pg_namespace n ON n.oid = rel.relnamespace
WHERE n.nspname = 'public'
  AND rel.relname = 'stock_transfers'
  AND con.contype = 'c'
  AND pg_get_constraintdef(con.oid) ILIKE '%status%';
