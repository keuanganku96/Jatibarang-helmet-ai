-- Restrict the atomic checkout mutation to the authenticated application session.
-- The RPC is called directly by src/App.jsx using the signed-in Supabase client.
-- The function itself still validates auth.uid(), business role, branch, warehouse,
-- product ownership, and stock before writing the sale, payments, cash entries,
-- inventory quantities, stock movements, and audit log in one transaction.

REVOKE ALL ON FUNCTION
  public.checkout_sale_with_payments(uuid, uuid, uuid, uuid, jsonb, jsonb, date, text)
FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION
  public.checkout_sale_with_payments(uuid, uuid, uuid, uuid, jsonb, jsonb, date, text)
TO authenticated;

DO $$
BEGIN
  IF has_function_privilege(
       'anon',
       'public.checkout_sale_with_payments(uuid,uuid,uuid,uuid,jsonb,jsonb,date,text)',
       'EXECUTE'
     )
     OR has_function_privilege(
       'service_role',
       'public.checkout_sale_with_payments(uuid,uuid,uuid,uuid,jsonb,jsonb,date,text)',
       'EXECUTE'
     )
     OR NOT has_function_privilege(
       'authenticated',
       'public.checkout_sale_with_payments(uuid,uuid,uuid,uuid,jsonb,jsonb,date,text)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'ACL checkout_sale_with_payments tidak sesuai kebijakan';
  END IF;
END
$$;
