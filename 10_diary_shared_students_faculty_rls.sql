-- =============================================================================
-- PRAGAMENT SHARED SCHOOL DIRECTORY ACCESS: DIARY READ-ONLY STUDENTS & FACULTY
-- Migration: 10_diary_shared_students_faculty_rls.sql
-- =============================================================================
-- Allows authenticated, active Teacher Diary users (app_name = 'diary') in the
-- same school to READ public.students and public.faculty so Teacher Diary
-- retrieves the exact same student & faculty records as School Ledger.
-- Does NOT grant write access or access to financial tables.
-- =============================================================================

BEGIN;

CREATE OR REPLACE FUNCTION public.has_diary_access()
RETURNS boolean
LANGUAGE sql
STABLE
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
  SELECT (
    auth.uid() IS NOT NULL
    AND EXISTS (
      SELECT 1
      FROM public.app_access a
      WHERE a.user_id = auth.uid()
        AND a.app_name IN ('diary', 'teacher', 'teacher_diary')
        AND a.is_active = true
        AND a.school_id = public.ledger_school_id()
    )
  );
$$;

REVOKE EXECUTE ON FUNCTION public.has_diary_access() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_diary_access() TO authenticated;

-- Read-only SELECT on students for both Ledger & Diary active school members
DROP POLICY IF EXISTS ledger_students_select ON public.students;
CREATE POLICY ledger_students_select
ON public.students
FOR SELECT TO authenticated
USING (
  (public.has_ledger_access() OR public.has_diary_access())
  AND school_id = public.ledger_school_id()
);

-- Read-only SELECT on faculty for both Ledger & Diary active school members
DROP POLICY IF EXISTS faculty_select ON public.faculty;
CREATE POLICY faculty_select
ON public.faculty
FOR SELECT TO authenticated
USING (
  (public.has_ledger_access() OR public.has_diary_access())
  AND school_id = public.ledger_school_id()
);

COMMIT;
