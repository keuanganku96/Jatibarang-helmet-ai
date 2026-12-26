-- Read-only security baseline for the exposed public schema.
-- Run with an operator role that can inspect grants and function metadata.
-- No data or schema is modified by this diagnostic.

WITH public_tables AS (
  SELECT c.oid, c.relname, c.relrowsecurity
  FROM pg_catalog.pg_class c
  JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
  WHERE n.nspname = 'public'
    AND c.relkind IN ('r', 'p')
),
public_functions AS (
  SELECT p.oid, p.proname, p.prosecdef, p.proconfig
  FROM pg_catalog.pg_proc p
  JOIN pg_catalog.pg_namespace n ON n.oid = p.pronamespace
  WHERE n.nspname = 'public'
    AND p.prokind = 'f'
)
SELECT
  'public_api_security_baseline'::text AS check_name,
  pg_catalog.jsonb_build_object(
    'public_table_count',
      (SELECT count(*) FROM public_tables),
    'tables_without_rls',
      (SELECT coalesce(pg_catalog.jsonb_agg(relname ORDER BY relname), '[]'::jsonb)
       FROM public_tables WHERE NOT relrowsecurity),
    'tables_readable_by_anon',
      (SELECT coalesce(pg_catalog.jsonb_agg(relname ORDER BY relname), '[]'::jsonb)
       FROM public_tables WHERE has_table_privilege('anon', oid, 'SELECT')),
    'tables_writable_by_anon',
      (SELECT coalesce(pg_catalog.jsonb_agg(relname ORDER BY relname), '[]'::jsonb)
       FROM public_tables
       WHERE has_table_privilege('anon', oid, 'INSERT')
          OR has_table_privilege('anon', oid, 'UPDATE')
          OR has_table_privilege('anon', oid, 'DELETE')),
    'security_definer_callable_by_anon',
      (SELECT coalesce(pg_catalog.jsonb_agg(proname ORDER BY proname), '[]'::jsonb)
       FROM public_functions
       WHERE prosecdef AND has_function_privilege('anon', oid, 'EXECUTE')),
    'security_definer_without_pinned_search_path',
      (SELECT coalesce(pg_catalog.jsonb_agg(proname ORDER BY proname), '[]'::jsonb)
       FROM public_functions f
       WHERE f.prosecdef
         AND NOT EXISTS (
           SELECT 1
           FROM unnest(coalesce(f.proconfig, ARRAY[]::text[])) AS setting
           WHERE setting IN ('search_path=""', 'search_path=pg_catalog')
         ))
  ) AS result;
