-- ============================================================================
-- Migration: Harden search_path on all remaining public functions
-- Ensures zero mutable search_path warnings across Supabase Security Advisors
-- ============================================================================

ALTER FUNCTION public.trg_fines_on_user_insert()
  SET search_path = public;

ALTER FUNCTION public.record_attendance_scan_legacy_uuid(
  p_event_id uuid,
  p_scanned_email text,
  p_scanned_name text,
  p_phone text,
  p_dept text,
  p_program text,
  p_year text,
  p_field_to_set text,
  p_scanner_email text,
  p_is_admin_scan boolean
) SET search_path = public;

ALTER FUNCTION public.trg_attendees_stmt_update_fn()
  SET search_path = public;

ALTER FUNCTION public.trg_attendees_stmt_insert_fn()
  SET search_path = public;

ALTER FUNCTION public.trg_attendees_stmt_delete_fn()
  SET search_path = public;

ALTER FUNCTION public.trg_fines_on_attendee_change()
  SET search_path = public;

ALTER FUNCTION public.test_fn()
  SET search_path = public;
