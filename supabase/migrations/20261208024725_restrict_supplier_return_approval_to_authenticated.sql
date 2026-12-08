-- Supplier-return approval is invoked directly by the authenticated application.
-- Remove the unnecessary service_role grant; the RPC enforces auth.uid(),
-- Owner/Admin role, business, branch, purchase, supplier, warehouse and stock scope.
REVOKE ALL ON FUNCTION public.approve_supplier_return(uuid)
  FROM PUBLIC, anon, service_role;
GRANT EXECUTE ON FUNCTION public.approve_supplier_return(uuid)
  TO authenticated;

COMMENT ON FUNCTION public.approve_supplier_return(uuid) IS
  'Authenticated-only supplier-return approval. Validates Owner/Admin authorization and tenant, branch, purchase, supplier, warehouse and stock scope before atomic stock mutation.';

DO $verify$
BEGIN
  IF has_function_privilege('anon', 'public.approve_supplier_return(uuid)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.approve_supplier_return(uuid)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.approve_supplier_return(uuid)', 'EXECUTE') THEN
    RAISE EXCEPTION 'approve_supplier_return must be executable by authenticated only';
  END IF;
END;
$verify$;
