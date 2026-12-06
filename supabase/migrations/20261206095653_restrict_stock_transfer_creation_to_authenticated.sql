-- Restrict stock-transfer creation RPC to authenticated application sessions only.
-- The function already validates auth.uid() and access to both branches; this
-- migration removes the remaining service_role EXECUTE grant as defense in depth.
REVOKE ALL ON FUNCTION public.create_stock_transfer(uuid, uuid, jsonb, text)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.create_stock_transfer(uuid, uuid, jsonb, text)
  TO authenticated;

COMMENT ON FUNCTION public.create_stock_transfer(uuid, uuid, jsonb, text) IS
  'Authenticated-only transfer draft creation; validates session and access to both source and destination branches.';

-- Fail the migration if the resulting ACL is not exactly the intended client path.
DO $verify$
BEGIN
  IF has_function_privilege('anon', 'public.create_stock_transfer(uuid,uuid,jsonb,text)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.create_stock_transfer(uuid,uuid,jsonb,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.create_stock_transfer(uuid,uuid,jsonb,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'create_stock_transfer must be executable by authenticated only';
  END IF;
END;
$verify$;
