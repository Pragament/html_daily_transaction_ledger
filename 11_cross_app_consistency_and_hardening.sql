-- =============================================================================
-- PRAGAMENT LEDGER & TEACHER DIARY: CROSS-APP CONSISTENCY & HARDENING
-- Migration: 11_cross_app_consistency_and_hardening.sql
-- =============================================================================
--
-- PURPOSE:
--   1. Deactivate duplicate "Faculty Expenses" parent/subcategory tree in
--      public.faculty_expense_categories and enforce uniqueness on active rows.
--   2. Seed default Ledger income/expense rows in public.categories (matching
--      DEFAULT_CATEGORIES in app.js) and set school_id default so fee assignments
--      and payments can reference valid fee_category_id rows.
--   3. Align public.user_profiles with Ledger (add auth_user_id, default
--      profession = 'Staff') and backfill active Ledger users from public.users.
--   4. Align public.slow_learner_entries with shared schema (add school_id,
--      index student_uuid).
--   5. Protect public.migration_audit_log with a strict Ledger-admin SELECT RLS
--      policy.
--   6. Pin search_path on notify_principals & set_updated_at, and revoke
--      anon/PUBLIC execute privileges on SECURITY DEFINER functions.
-- =============================================================================

BEGIN;

-- ---------------------------------------------------------------------------
-- 1. Deactivate duplicate public.faculty_expense_categories & prevent dupes
-- ---------------------------------------------------------------------------

ALTER TABLE public.faculty_expense_categories DISABLE TRIGGER trg_set_faculty_category_context;

UPDATE public.faculty_expense_categories
SET is_active = false, updated_at = now()
WHERE (id = '57d20317-b377-400e-9146-492a2134eba6'::uuid
   OR parent_id = '57d20317-b377-400e-9146-492a2134eba6'::uuid)
  AND NOT EXISTS (
    SELECT 1 FROM public.faculty_expense_payments p WHERE p.expense_category_id = faculty_expense_categories.id
  );

ALTER TABLE public.faculty_expense_categories ENABLE TRIGGER trg_set_faculty_category_context;

CREATE UNIQUE INDEX IF NOT EXISTS uq_faculty_expense_categories_active_name
  ON public.faculty_expense_categories (
    school_id,
    COALESCE(parent_id, '00000000-0000-0000-0000-000000000000'::uuid),
    lower(btrim(name))
  )
  WHERE is_active = true;

-- ---------------------------------------------------------------------------
-- 2. Seed DEFAULT_CATEGORIES in public.categories (if missing)
-- ---------------------------------------------------------------------------

ALTER TABLE public.categories
  ALTER COLUMN school_id SET DEFAULT public.ledger_school_id();

ALTER TABLE public.categories DISABLE TRIGGER trg_categories_ledger_context;

INSERT INTO public.categories (id, name, parent_id, type, frequency, school_id)
VALUES
  (1,  'Fees',         NULL, 'all', 'Yearly', public.ledger_school_id()),
  (2,  'Registration', 1,    'all', 'Yearly', public.ledger_school_id()),
  (3,  'Tuition',      1,    'all', 'Yearly', public.ledger_school_id()),
  (4,  'Hostel',       1,    'all', 'Yearly', public.ledger_school_id()),
  (5,  'Transport',    1,    'all', 'Yearly', public.ledger_school_id()),
  (6,  'Exam',         1,    'all', 'Yearly', public.ledger_school_id()),
  (7,  'Operations',   NULL, 'all', 'Yearly', public.ledger_school_id()),
  (8,  'Bank Deposit', 7,    'all', 'Yearly', public.ledger_school_id()),
  (9,  'Refreshment',  7,    'all', 'Yearly', public.ledger_school_id()),
  (10, 'Stationary',   7,    'all', 'Yearly', public.ledger_school_id()),
  (11, 'Equipment',    NULL, 'all', 'Yearly', public.ledger_school_id()),
  (12, 'Event',        NULL, 'all', 'Yearly', public.ledger_school_id()),
  (13, 'Medical',      NULL, 'all', 'Yearly', public.ledger_school_id())
ON CONFLICT (id) DO NOTHING;

SELECT setval(
  pg_get_serial_sequence('public.categories', 'id'),
  GREATEST(COALESCE((SELECT MAX(id) FROM public.categories), 1), 13),
  true
);

ALTER TABLE public.categories ENABLE TRIGGER trg_categories_ledger_context;

-- ---------------------------------------------------------------------------
-- 3. Align public.user_profiles schema & backfill active Ledger users
-- ---------------------------------------------------------------------------

ALTER TABLE public.user_profiles
  ADD COLUMN IF NOT EXISTS auth_user_id uuid REFERENCES public.users(id) ON DELETE SET NULL;

ALTER TABLE public.user_profiles
  ALTER COLUMN profession SET DEFAULT 'Staff';

ALTER TABLE public.user_profiles
  ALTER COLUMN auth_user_id SET DEFAULT auth.uid();

INSERT INTO public.user_profiles (email, full_name, profession, auth_user_id)
SELECT
  u.email,
  COALESCE(NULLIF(btrim(u.name), ''), split_part(u.email, '@', 1)),
  initcap(a.app_role),
  u.id
FROM public.users u
JOIN public.app_access a
  ON a.user_id = u.id
 AND a.app_name = 'ledger'
 AND a.is_active = true
WHERE NULLIF(btrim(u.email), '') IS NOT NULL
ON CONFLICT (email) DO UPDATE SET
  auth_user_id = COALESCE(public.user_profiles.auth_user_id, EXCLUDED.auth_user_id),
  full_name = COALESCE(NULLIF(btrim(public.user_profiles.full_name), ''), EXCLUDED.full_name),
  profession = COALESCE(NULLIF(btrim(public.user_profiles.profession), ''), EXCLUDED.profession),
  updated_at = now();

-- ---------------------------------------------------------------------------
-- 4. Align public.slow_learner_entries (school_id + student_uuid index)
-- ---------------------------------------------------------------------------

ALTER TABLE public.slow_learner_entries
  ADD COLUMN IF NOT EXISTS school_id uuid REFERENCES public.schools(id);

UPDATE public.slow_learner_entries
SET school_id = public.ledger_school_id()
WHERE school_id IS NULL;

ALTER TABLE public.slow_learner_entries
  ALTER COLUMN school_id SET DEFAULT public.ledger_school_id(),
  ALTER COLUMN school_id SET NOT NULL;

CREATE INDEX IF NOT EXISTS idx_slow_learner_entries_school_student_uuid
  ON public.slow_learner_entries(school_id, student_uuid)
  WHERE student_uuid IS NOT NULL;

-- ---------------------------------------------------------------------------
-- 5. Protect migration_audit_log with strict Ledger-admin SELECT policy
-- ---------------------------------------------------------------------------

DO $$
BEGIN
  IF NOT EXISTS (
    SELECT 1 FROM pg_policies
    WHERE schemaname = 'public'
      AND tablename = 'migration_audit_log'
      AND policyname = 'ledger_migration_audit_log_select'
  ) THEN
    CREATE POLICY ledger_migration_audit_log_select
    ON public.migration_audit_log
    FOR SELECT TO authenticated
    USING (public.is_ledger_admin());
  END IF;
END $$;

-- ---------------------------------------------------------------------------
-- 6. Harden SECURITY DEFINER functions & search_path warnings
-- ---------------------------------------------------------------------------

CREATE OR REPLACE FUNCTION public.set_updated_at()
RETURNS TRIGGER
LANGUAGE plpgsql
SET search_path = public, pg_temp
AS $$
BEGIN
  NEW.updated_at = now();
  RETURN NEW;
END;
$$;

CREATE OR REPLACE FUNCTION public.notify_principals(
  p_type text,
  p_title text,
  p_message text,
  p_related_date date,
  p_related_entry_ids text[]
)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = public, pg_temp
AS $$
BEGIN
  IF auth.uid() IS NULL THEN
    RAISE EXCEPTION 'DIARY_AUTH_REQUIRED: authenticated user required.';
  END IF;

  IF NOT public.has_diary_access() THEN
    RAISE EXCEPTION 'DIARY_ACCESS_DENIED: active Diary access required.';
  END IF;

  INSERT INTO public.notifications (user_id, type, title, message, related_date, related_entry_ids)
  SELECT DISTINCT recipient_id, p_type, p_title, p_message, p_related_date, p_related_entry_ids
  FROM (
    SELECT a.user_id AS recipient_id
    FROM public.app_access a
    WHERE a.school_id = public.ledger_school_id()
      AND a.app_name IN ('diary', 'teacher', 'teacher_diary')
      AND a.app_role IN ('principal', 'admin', 'super_admin')
      AND a.is_active = true
    UNION
    SELECT u.id AS recipient_id
    FROM public.users u
    WHERE u.school_id = public.ledger_school_id()
      AND u.role IN ('principal', 'admin', 'super_admin')
  ) recipients;
END;
$$;

REVOKE ALL ON FUNCTION public.protect_ledger_activity_history() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.protect_user_profile_fields() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.rls_auto_enable() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_faculty_category_context() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_faculty_context() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.set_ledger_context() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.sync_fee_assignment_student_context() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.validate_faculty_payment_context() FROM PUBLIC, anon, authenticated;
REVOKE ALL ON FUNCTION public.handle_new_auth_user() FROM PUBLIC, anon, authenticated;

REVOKE ALL ON FUNCTION public.is_school_admin(uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_school_admin(uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.notify_principals(text, text, text, date, text[]) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.notify_principals(text, text, text, date, text[]) TO authenticated;

REVOKE ALL ON FUNCTION public.get_app_role(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_app_role(text, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.get_my_role() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.get_my_role() TO authenticated;

REVOKE ALL ON FUNCTION public.has_app_access(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_app_access(text, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.is_app_admin(text, uuid) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_app_admin(text, uuid) TO authenticated;

REVOKE ALL ON FUNCTION public.ledger_school_id() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.ledger_school_id() TO authenticated;

REVOKE ALL ON FUNCTION public.has_diary_access() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_diary_access() TO authenticated;

REVOKE ALL ON FUNCTION public.has_ledger_access() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.has_ledger_access() TO authenticated;

REVOKE ALL ON FUNCTION public.is_ledger_accountant() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_ledger_accountant() TO authenticated;

REVOKE ALL ON FUNCTION public.is_ledger_admin() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_ledger_admin() TO authenticated;

REVOKE ALL ON FUNCTION public.is_ledger_principal() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_ledger_principal() TO authenticated;

REVOKE ALL ON FUNCTION public.is_ledger_reader() FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.is_ledger_reader() TO authenticated;

REVOKE ALL ON FUNCTION public.record_student_fee_payment(uuid, text, integer, integer, text, date, numeric, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_student_fee_payment(uuid, text, integer, integer, text, date, numeric, text, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.record_faculty_expense(uuid, uuid, date, text, numeric, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.record_faculty_expense(uuid, uuid, date, text, numeric, text, text, text, text, text) TO authenticated;

REVOKE ALL ON FUNCTION public.pay_faculty_salary(uuid, uuid, date, text, numeric, text, text, text, text, text) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.pay_faculty_salary(uuid, uuid, date, text, numeric, text, text, text, text, text) TO authenticated;

COMMIT;
