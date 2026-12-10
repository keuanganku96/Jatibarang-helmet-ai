-- Attendance is a user-session operation: the RPC records only auth.uid()'s own attendance.
-- Its SECURITY DEFINER body validates the active branch and private.smartpos_can_access_branch().
REVOKE ALL ON FUNCTION public.record_staff_attendance(uuid, text, text)
FROM PUBLIC, anon, service_role;

GRANT EXECUTE ON FUNCTION public.record_staff_attendance(uuid, text, text)
TO authenticated;

DO $$
BEGIN
  IF has_function_privilege('anon', 'public.record_staff_attendance(uuid,text,text)', 'EXECUTE')
     OR has_function_privilege('service_role', 'public.record_staff_attendance(uuid,text,text)', 'EXECUTE')
     OR NOT has_function_privilege('authenticated', 'public.record_staff_attendance(uuid,text,text)', 'EXECUTE') THEN
    RAISE EXCEPTION 'ACL record_staff_attendance tidak sesuai kebijakan';
  END IF;
END
$$;
