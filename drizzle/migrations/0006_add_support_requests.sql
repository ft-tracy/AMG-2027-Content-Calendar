CREATE TABLE public.support_requests (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  created_by uuid NOT NULL DEFAULT auth.uid(),
  category text NOT NULL CHECK (category IN ('feedback', 'issue')),
  subject text NOT NULL,
  details text NOT NULL,
  status text NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'in_progress', 'resolved')),
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);
GRANT SELECT, INSERT, UPDATE ON public.support_requests TO authenticated;
GRANT SELECT, INSERT, UPDATE ON public.support_requests TO service_role;
REVOKE DELETE ON public.support_requests FROM PUBLIC, anon, authenticated, service_role;
ALTER TABLE public.support_requests ENABLE ROW LEVEL SECURITY;
CREATE POLICY "verified users read own reports and admins read all"
  ON public.support_requests
  FOR SELECT
  TO authenticated
  USING (
    (
      created_by = (select auth.uid())
      AND (select public.is_team_member((select auth.uid())))
    )
    OR (select public.has_role((select auth.uid()), 'admin'::public.app_role))
  );
CREATE POLICY "verified users submit own reports"
  ON public.support_requests
  FOR INSERT
  TO authenticated
  WITH CHECK (
    created_by = (select auth.uid())
    AND (select public.is_team_member((select auth.uid())))
  );
CREATE POLICY "admins update all reports"
  ON public.support_requests
  FOR UPDATE
  TO authenticated
  USING ((select public.has_role((select auth.uid()), 'admin'::public.app_role)))
  WITH CHECK ((select public.has_role((select auth.uid()), 'admin'::public.app_role)));
CREATE INDEX support_requests_created_by_created_at_idx
  ON public.support_requests (created_by, created_at DESC);
CREATE OR REPLACE FUNCTION public.set_support_request_updated_at()
RETURNS trigger
LANGUAGE plpgsql
SET search_path = ''
AS $$
BEGIN
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;
REVOKE ALL ON FUNCTION public.set_support_request_updated_at() FROM PUBLIC, anon, authenticated;
CREATE TRIGGER support_requests_set_updated_at
  BEFORE UPDATE ON public.support_requests
  FOR EACH ROW
  EXECUTE FUNCTION public.set_support_request_updated_at();