-- ============================================================================
-- Migration: Prevent 4MB GIN pending-list cleanup latency/CPU spikes
-- Caps gin_pending_list_limit to 128 KB so bulk writes never accumulate a
-- multi-megabyte pending list that freezes a transaction past 4s.
-- ============================================================================

ALTER INDEX IF EXISTS public.idx_attendees_student_email_trgm SET (gin_pending_list_limit = 128);
ALTER INDEX IF EXISTS public.idx_attendees_email_trgm SET (gin_pending_list_limit = 128);
ALTER INDEX IF EXISTS public.idx_users_email_trgm SET (gin_pending_list_limit = 128);
ALTER INDEX IF EXISTS public.idx_fines_summary_email_trgm SET (gin_pending_list_limit = 128);
ALTER INDEX IF EXISTS public.idx_event_ratings_email_trgm SET (gin_pending_list_limit = 128);
