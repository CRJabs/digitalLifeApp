-- ============================================================================
-- Migration: Database CPU, RAM, Disk-Sort & Realtime Optimization
-- Target project: fsczvbsfhuenrzwxtgyq
-- Fixes root causes identified in pg_stat_statements & pg_stat_user_tables:
--   1. Missing index on public.users(created_at DESC) causing 70k+ temp disk
--      sort blocks & 349s total execution time.
--   2. Missing indexes on logs(created_at DESC), feedback(created_at DESC),
--      events(date), fines_notice(is_active).
--   3. 68M+ Seq Scan tuple reads from case-insensitive `.ilike()` queries on
--      attendees, users, student_fines_summary, and event_ratings -> solved via
--      pg_trgm GIN indexes.
--   4. Excessive Supabase Realtime WAL evaluation across 9 tables -> trim
--      low-priority/admin-only tables from supabase_realtime publication.
-- ============================================================================

-- 1. Enable pg_trgm in extensions schema for fast ILIKE index scans
CREATE EXTENSION IF NOT EXISTS pg_trgm SCHEMA extensions;

-- 2. Missing B-tree indexes for common ORDER BY / WHERE clauses
CREATE INDEX IF NOT EXISTS idx_users_created_at
  ON public.users (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_logs_created_at
  ON public.logs (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_feedback_created_at
  ON public.feedback (created_at DESC);

CREATE INDEX IF NOT EXISTS idx_events_date
  ON public.events (date);

CREATE INDEX IF NOT EXISTS idx_fines_notice_active
  ON public.fines_notice (is_active)
  WHERE is_active = true;

-- 3. Trigram GIN indexes so ILIKE email lookups never fall back to Seq Scans
CREATE INDEX IF NOT EXISTS idx_attendees_student_email_trgm
  ON public.attendees USING gin (student_email extensions.gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_attendees_email_trgm
  ON public.attendees USING gin (email extensions.gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_users_email_trgm
  ON public.users USING gin (email extensions.gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_fines_summary_email_trgm
  ON public.student_fines_summary USING gin (student_email extensions.gin_trgm_ops);

CREATE INDEX IF NOT EXISTS idx_event_ratings_email_trgm
  ON public.event_ratings USING gin (student_email extensions.gin_trgm_ops);

-- 4. Trim high-churn / low-benefit tables from supabase_realtime publication
-- Keep only: attendees, events, fines_notice, carousel_items
DO $$
DECLARE
  tbl text;
BEGIN
  FOREACH tbl IN ARRAY ARRAY['account_types', 'web_accounts', 'authorized_devices', 'users', 'event_ratings']
  LOOP
    IF EXISTS (
      SELECT 1
      FROM pg_publication_tables
      WHERE pubname = 'supabase_realtime'
        AND schemaname = 'public'
        AND tablename = tbl
    ) THEN
      EXECUTE format('ALTER PUBLICATION supabase_realtime DROP TABLE public.%I', tbl);
    END IF;
  END LOOP;
END $$;

-- 5. Refresh planner statistics after adding indexes
ANALYZE public.users;
ANALYZE public.attendees;
ANALYZE public.student_fines_summary;
ANALYZE public.event_ratings;
ANALYZE public.events;
ANALYZE public.logs;
ANALYZE public.feedback;
ANALYZE public.fines_notice;
