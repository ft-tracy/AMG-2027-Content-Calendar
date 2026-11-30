ALTER TABLE public.tasks
  ADD COLUMN content_version integer NOT NULL DEFAULT 1;
ALTER TABLE public.tasks
  ADD CONSTRAINT tasks_content_version_positive CHECK (content_version > 0);

CREATE TABLE public.task_approvals (
  task_id uuid NOT NULL REFERENCES public.tasks(id) ON DELETE RESTRICT,
  content_version integer NOT NULL CHECK (content_version > 0),
  approver_id uuid NOT NULL,
  approval_role public.app_role NOT NULL CHECK (approval_role IN ('manager', 'director')),
  approved_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY (task_id, content_version, approver_id)
);
GRANT SELECT ON public.task_approvals TO authenticated;
GRANT ALL ON public.task_approvals TO service_role;
ALTER TABLE public.task_approvals ENABLE ROW LEVEL SECURITY;
CREATE POLICY "verified team reads task approvals"
  ON public.task_approvals FOR SELECT TO authenticated
  USING (public.is_team_member((select auth.uid())));
CREATE INDEX task_approvals_approver_idx
  ON public.task_approvals (approver_id, approved_at DESC);

CREATE OR REPLACE FUNCTION public.is_task_content_approver(_user_id uuid)
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = ''
AS $$
  SELECT public.is_company_google_user(_user_id)
     AND EXISTS (
       SELECT 1
       FROM public.user_roles AS r
       WHERE r.user_id = _user_id
         AND r.role IN ('manager', 'director')
     )
$$;
REVOKE ALL ON FUNCTION public.is_task_content_approver(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_task_content_approver(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.guard_task_approval()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  content_changed boolean := false;
  attachment_changed boolean := false;
  manager_approver uuid;
  director_approver uuid;
BEGIN
  NEW.updated_at := now();

  IF TG_OP = 'INSERT' THEN
    NEW.content_version := 1;
    NEW.approved_by := NULL;
    NEW.approved_at := NULL;
    IF NEW.status IN ('approved', 'published') THEN
      RAISE EXCEPTION 'A task requires a Marketing Manager and a separate Director approval before it can be approved or published';
    END IF;
    RETURN NEW;
  END IF;

  content_changed :=
       NEW.title IS DISTINCT FROM OLD.title
    OR NEW.description IS DISTINCT FROM OLD.description
    OR NEW.platforms IS DISTINCT FROM OLD.platforms
    OR NEW.content_type IS DISTINCT FROM OLD.content_type
    OR NEW.due_date IS DISTINCT FROM OLD.due_date
    OR NEW.caption IS DISTINCT FROM OLD.caption
    OR NEW.hashtags IS DISTINCT FROM OLD.hashtags;

  attachment_changed :=
       NOT content_changed
    AND NEW.content_version IS DISTINCT FROM OLD.content_version
    AND pg_catalog.pg_trigger_depth() > 1;

  IF content_changed OR attachment_changed THEN
    NEW.content_version := OLD.content_version + 1;
    IF OLD.status IN ('approved', 'published') THEN
      NEW.status := 'pending_review';
    END IF;
    NEW.approved_by := NULL;
    NEW.approved_at := NULL;
  ELSE
    NEW.content_version := OLD.content_version;
  END IF;

  IF NEW.status IS DISTINCT FROM OLD.status THEN
    IF NEW.status IN ('approved', 'published') THEN
      IF NOT public.is_task_content_approver(auth.uid()) THEN
        RAISE EXCEPTION 'Only a Marketing Manager or Director can change approval status';
      END IF;
      IF NEW.status = 'approved' AND OLD.status <> 'pending_review' THEN
        RAISE EXCEPTION 'Only a task awaiting review can become approved';
      END IF;
      IF NEW.status = 'published' AND OLD.status <> 'approved' THEN
        RAISE EXCEPTION 'Only an approved task can be marked published';
      END IF;
    ELSIF NEW.status = 'revisions' THEN
      IF NOT public.is_task_content_approver(auth.uid()) THEN
        RAISE EXCEPTION 'Only a Marketing Manager or Director can request revisions';
      END IF;
    ELSIF OLD.status IN ('approved', 'published')
       AND NOT content_changed AND NOT attachment_changed
       AND NOT public.is_task_content_approver(auth.uid()) THEN
      RAISE EXCEPTION 'Only a Marketing Manager or Director can reopen approved content';
    END IF;
  END IF;

  IF NEW.status IN ('approved', 'published') THEN
    SELECT a.approver_id INTO manager_approver
    FROM public.task_approvals AS a
    WHERE a.task_id = NEW.id
      AND a.content_version = NEW.content_version
      AND a.approval_role = 'manager'
    ORDER BY a.approved_at, a.approver_id
    LIMIT 1;

    IF manager_approver IS NOT NULL THEN
      SELECT a.approver_id INTO director_approver
      FROM public.task_approvals AS a
      WHERE a.task_id = NEW.id
        AND a.content_version = NEW.content_version
        AND a.approval_role = 'director'
        AND a.approver_id <> manager_approver
      ORDER BY a.approved_at, a.approver_id
      LIMIT 1;
    END IF;

    IF manager_approver IS NULL OR director_approver IS NULL THEN
      RAISE EXCEPTION 'A Marketing Manager and a separate Director must approve the current content version first';
    END IF;
  END IF;

  IF content_changed OR attachment_changed THEN
    NEW.approved_by := NULL;
    NEW.approved_at := NULL;
  ELSIF NEW.status = 'approved' AND NEW.status IS DISTINCT FROM OLD.status THEN
    NEW.approved_by := auth.uid();
    NEW.approved_at := now();
  ELSIF NEW.status IN ('revisions', 'pending_review', 'draft')
     AND OLD.status IN ('approved', 'published')
     AND NEW.status IS DISTINCT FROM OLD.status THEN
    NEW.approved_by := NULL;
    NEW.approved_at := NULL;
  ELSE
    NEW.approved_by := OLD.approved_by;
    NEW.approved_at := OLD.approved_at;
  END IF;

  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.bump_task_content_version_from_file()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    UPDATE public.tasks AS t
    SET content_version = t.content_version + 1,
        status = CASE WHEN t.status IN ('approved', 'published') THEN 'pending_review'::public.task_status ELSE t.status END,
        approved_by = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_by END,
        approved_at = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_at END,
        updated_at = now()
    WHERE t.id = NEW.task_id;
  ELSIF TG_OP = 'DELETE' THEN
    UPDATE public.tasks AS t
    SET content_version = t.content_version + 1,
        status = CASE WHEN t.status IN ('approved', 'published') THEN 'pending_review'::public.task_status ELSE t.status END,
        approved_by = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_by END,
        approved_at = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_at END,
        updated_at = now()
    WHERE t.id = OLD.task_id;
  ELSIF OLD.task_id = NEW.task_id THEN
    UPDATE public.tasks AS t
    SET content_version = t.content_version + 1,
        status = CASE WHEN t.status IN ('approved', 'published') THEN 'pending_review'::public.task_status ELSE t.status END,
        approved_by = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_by END,
        approved_at = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_at END,
        updated_at = now()
    WHERE t.id = NEW.task_id;
  ELSE
    UPDATE public.tasks AS t
    SET content_version = t.content_version + 1,
        status = CASE WHEN t.status IN ('approved', 'published') THEN 'pending_review'::public.task_status ELSE t.status END,
        approved_by = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_by END,
        approved_at = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_at END,
        updated_at = now()
    WHERE t.id = OLD.task_id;

    UPDATE public.tasks AS t
    SET content_version = t.content_version + 1,
        status = CASE WHEN t.status IN ('approved', 'published') THEN 'pending_review'::public.task_status ELSE t.status END,
        approved_by = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_by END,
        approved_at = CASE WHEN t.status IN ('approved', 'published') THEN NULL ELSE t.approved_at END,
        updated_at = now()
    WHERE t.id = NEW.task_id;
  END IF;
  RETURN NULL;
END;
$$;
CREATE TRIGGER task_files_content_version_after_change
  AFTER INSERT OR UPDATE OR DELETE ON public.task_files
  FOR EACH ROW EXECUTE FUNCTION public.bump_task_content_version_from_file();

CREATE OR REPLACE FUNCTION public.approve_task_content(
  _task_id uuid,
  _approval_role public.app_role
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
DECLARE
  actor_id uuid := auth.uid();
  current_version integer;
  current_status public.task_status;
  manager_approved boolean;
  director_approved boolean;
  fully_approved boolean;
BEGIN
  IF actor_id IS NULL OR NOT public.is_company_google_user(actor_id) THEN
    RAISE EXCEPTION 'A verified AMG Google account is required to approve content';
  END IF;
  IF _approval_role IS NULL OR _approval_role NOT IN ('manager', 'director') THEN
    RAISE EXCEPTION 'Only Marketing Manager and Director approvals are accepted';
  END IF;
  IF NOT public.has_role(actor_id, _approval_role) THEN
    RAISE EXCEPTION 'You do not hold the role you selected for this approval';
  END IF;

  SELECT t.content_version, t.status
    INTO current_version, current_status
  FROM public.tasks AS t
  WHERE t.id = _task_id
  FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'Task not found';
  END IF;
  IF current_status <> 'pending_review' THEN
    RAISE EXCEPTION 'Only tasks awaiting review can receive approvals';
  END IF;

  INSERT INTO public.task_approvals (task_id, content_version, approver_id, approval_role)
  VALUES (_task_id, current_version, actor_id, _approval_role)
  ON CONFLICT (task_id, content_version, approver_id) DO NOTHING;

  SELECT
    EXISTS (
      SELECT 1 FROM public.task_approvals AS a
      WHERE a.task_id = _task_id AND a.content_version = current_version AND a.approval_role = 'manager'
    ),
    EXISTS (
      SELECT 1
      FROM public.task_approvals AS m
      JOIN public.task_approvals AS d
        ON d.task_id = m.task_id
       AND d.content_version = m.content_version
       AND d.approval_role = 'director'
       AND d.approver_id <> m.approver_id
      WHERE m.task_id = _task_id
        AND m.content_version = current_version
        AND m.approval_role = 'manager'
    )
  INTO manager_approved, director_approved;

  fully_approved := manager_approved AND director_approved;
  IF fully_approved THEN
    UPDATE public.tasks AS t
    SET status = 'approved'
    WHERE t.id = _task_id
      AND t.content_version = current_version
      AND t.status = 'pending_review';
  END IF;

  SELECT t.status INTO current_status
  FROM public.tasks AS t
  WHERE t.id = _task_id;

  RETURN jsonb_build_object(
    'content_version', current_version,
    'manager_approved', manager_approved,
    'director_approved', director_approved,
    'approved', fully_approved,
    'status', current_status
  );
END;
$$;
REVOKE ALL ON FUNCTION public.approve_task_content(uuid, public.app_role) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.approve_task_content(uuid, public.app_role) TO authenticated, service_role;
REVOKE ALL ON FUNCTION public.bump_task_content_version_from_file() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.guard_task_approval() FROM PUBLIC, anon, authenticated;