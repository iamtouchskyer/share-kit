ALTER TABLE public.appstore_refunds ENABLE ROW LEVEL SECURITY;
REVOKE ALL ON TABLE public.appstore_refunds FROM PUBLIC;
REVOKE ALL ON FUNCTION public.appstore_settle_one_debt(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_settle_appstore_debt(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.appstore_debt_outstanding(uuid) FROM PUBLIC;
REVOKE ALL ON FUNCTION public.atomic_refund_appstore_credits(uuid, text, text, text, integer, text, text) FROM PUBLIC;

DO $permissions$
DECLARE
    role_name text;
    function_name text;
BEGIN
    FOREACH role_name IN ARRAY ARRAY['anon', 'authenticated', 'service_role'] LOOP
        IF NOT EXISTS (SELECT 1 FROM pg_roles WHERE rolname = role_name) THEN
            CONTINUE;
        END IF;
        EXECUTE format('REVOKE ALL ON TABLE public.appstore_refunds FROM %I', role_name);
        FOREACH function_name IN ARRAY ARRAY[
            'public.appstore_settle_one_debt(uuid)',
            'public.atomic_settle_appstore_debt(uuid)',
            'public.appstore_debt_outstanding(uuid)',
            'public.atomic_refund_appstore_credits(uuid,text,text,text,integer,text,text)'
        ] LOOP
            EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I', function_name, role_name);
            IF role_name = 'service_role' THEN
                EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', function_name);
            END IF;
        END LOOP;
    END LOOP;
    IF EXISTS (SELECT 1 FROM pg_roles WHERE rolname = 'service_role') THEN
        GRANT SELECT, INSERT, UPDATE, DELETE ON TABLE public.appstore_refunds TO service_role;
    END IF;
END;
$permissions$;
