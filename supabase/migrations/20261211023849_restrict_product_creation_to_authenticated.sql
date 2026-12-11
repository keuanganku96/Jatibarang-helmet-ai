-- Product creation is invoked directly by the authenticated POS client.
-- Its SECURITY DEFINER implementation validates business role, branch, and warehouse ownership.
REVOKE ALL ON FUNCTION public.create_product_with_stock_discounted(
  uuid, uuid, uuid, text, text, text, text, text, numeric, numeric, numeric,
  numeric, text, numeric, integer, numeric, numeric, numeric, integer, text
) FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION public.create_product_with_stock_discounted(
  uuid, uuid, uuid, text, text, text, text, text, numeric, numeric, numeric,
  numeric, text, numeric, integer, numeric, numeric, numeric, integer, text
) TO authenticated;

DO $$
BEGIN
  IF has_function_privilege(
       'anon',
       'public.create_product_with_stock_discounted(uuid,uuid,uuid,text,text,text,text,text,numeric,numeric,numeric,numeric,text,numeric,integer,numeric,numeric,numeric,integer,text)',
       'EXECUTE'
     )
     OR has_function_privilege(
       'service_role',
       'public.create_product_with_stock_discounted(uuid,uuid,uuid,text,text,text,text,text,numeric,numeric,numeric,numeric,text,numeric,integer,numeric,numeric,numeric,integer,text)',
       'EXECUTE'
     )
     OR NOT has_function_privilege(
       'authenticated',
       'public.create_product_with_stock_discounted(uuid,uuid,uuid,text,text,text,text,text,numeric,numeric,numeric,numeric,text,numeric,integer,numeric,numeric,numeric,integer,text)',
       'EXECUTE'
     ) THEN
    RAISE EXCEPTION 'ACL create_product_with_stock_discounted tidak sesuai kebijakan';
  END IF;
END
$$;
