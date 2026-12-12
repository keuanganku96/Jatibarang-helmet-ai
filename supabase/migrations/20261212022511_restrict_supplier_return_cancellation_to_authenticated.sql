-- Supplier-return cancellation is called directly by the authenticated POS client.
-- The SECURITY DEFINER function validates auth.uid(), owner/admin role, business and branch.
REVOKE ALL ON FUNCTION public.cancel_supplier_return(uuid, text)
FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION public.cancel_supplier_return(uuid, text)
TO authenticated;

DO $$
BEGIN
  IF has_function_privilege('anon', 'public.cancel_supplier_return(uuid,text)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.cancel_supplier_return(uuid,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.cancel_supplier_return(uuid,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ACL cancel_supplier_return tidak sesuai kebijakan';
  END IF;
END
$$;
