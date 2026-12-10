-- Migration: 20261210000000_fix_errors_and_scale_optimization.sql
-- Fixes:
--   1. duplicate key value violates unique constraint "student_fines_summary_student_email_key"
--   2. function gen_salt(unknown) does not exist
-- Optimizations:
--   - Replace row-level fines triggers on users & attendees with set-based statement-level triggers
--   - Add set-based recalculate_fines_for_emails(text[]) engine
--   - Fix blank-name join hazard in recalculate_all_student_fines()
--   - Optimize record_attendance_scan() to short-circuit duplicates before querying event_ratings
--   - Add sync_event_attendee_points(uuid) & mark_student_complied(text) RPCs for batch admin ops
--   - Drop duplicate index, consolidate redundant RLS policies, set explicit search_path & security_invoker

-- ============================================================================
-- 1. Clean up existing orphaned/conflicting rows in student_fines_summary
-- ============================================================================
DELETE FROM public.student_fines_summary s
WHERE NOT EXISTS (
  SELECT 1 FROM public.users u WHERE u.uid = s.student_uid
)
OR EXISTS (
  SELECT 1 FROM public.users u
  WHERE lower(u.email) = lower(s.student_email)
    AND u.uid <> s.student_uid
);

-- ============================================================================
-- 2. Fix Error (2): gen_salt(unknown) in reset_password_by_email & sync trigger
-- ============================================================================
CREATE OR REPLACE FUNCTION public.reset_password_by_email(user_email text, new_password text)
RETURNS boolean
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'auth'
AS $function$
DECLARE
  v_clean_email text := lower(trim(user_email));
  v_count integer;
BEGIN
  IF v_clean_email IS NULL OR v_clean_email = '' OR new_password IS NULL OR length(new_password) < 6 THEN
    RETURN false;
  END IF;

  SELECT count(*) INTO v_count
  FROM public.users
  WHERE lower(email) = v_clean_email;

  IF v_count = 0 THEN
    RETURN false;
  END IF;

  -- Skip duplicate bcrypt hashing in on_public_user_password_updated trigger
  PERFORM set_config('app.skip_auth_password_sync', 'true', true);

  UPDATE public.users
  SET password = new_password
  WHERE lower(email) = v_clean_email;

  UPDATE auth.users
  SET encrypted_password = extensions.crypt(new_password, extensions.gen_salt('bf')),
      updated_at = now()
  WHERE lower(email) = v_clean_email;

  PERFORM set_config('app.skip_auth_password_sync', 'false', true);

  RETURN true;
EXCEPTION
  WHEN OTHERS THEN
    PERFORM set_config('app.skip_auth_password_sync', 'false', true);
    RAISE;
END;
$function$;

CREATE OR REPLACE FUNCTION public.sync_user_password_to_auth()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public', 'extensions', 'auth'
AS $function$
BEGIN
  IF current_setting('app.skip_auth_password_sync', true) = 'true' THEN
    RETURN NEW;
  END IF;

  IF NEW.password IS NOT NULL AND (OLD.password IS DISTINCT FROM NEW.password) THEN
    UPDATE auth.users
    SET encrypted_password = extensions.crypt(NEW.password, extensions.gen_salt('bf')),
        updated_at = now()
    WHERE id::text = NEW.uid
       OR (NEW.email IS NOT NULL AND lower(email) = lower(NEW.email));
  END IF;

  RETURN NEW;
END;
$function$;

-- ============================================================================
-- 3. Fix Error (1) & Bulk Trigger Bottleneck: Set-based fines recalculation
-- ============================================================================
CREATE OR REPLACE FUNCTION public.recalculate_fines_for_emails(target_emails text[])
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_clean_emails text[];
BEGIN
  IF target_emails IS NULL THEN
    RETURN;
  END IF;

  SELECT ARRAY_AGG(DISTINCT lower(trim(e)))
  INTO v_clean_emails
  FROM unnest(target_emails) AS e
  WHERE e IS NOT NULL AND trim(e) <> '';

  IF v_clean_emails IS NULL OR array_length(v_clean_emails, 1) IS NULL THEN
    RETURN;
  END IF;

  -- Remove any summary rows for target emails whose student_uid no longer matches public.users
  DELETE FROM public.student_fines_summary s
  WHERE lower(s.student_email) = ANY(v_clean_emails)
    AND NOT EXISTS (
      SELECT 1 FROM public.users u
      WHERE u.uid = s.student_uid
        AND lower(u.email) = lower(s.student_email)
    );

  -- Fast set-based recalculation: compute base fine once, only join attendees for rated events
  WITH target_list AS (
    SELECT unnest(v_clean_emails) AS email
  ),
  matched_users AS (
    SELECT DISTINCT ON (lower(u.email))
      u.uid,
      lower(u.email) AS email,
      COALESCE(u.name, '') AS name
    FROM target_list t
    JOIN public.users u ON lower(u.email) = t.email
    ORDER BY lower(u.email), u.created_at DESC NULLS LAST, u.id DESC
  ),
  active_events AS (
    SELECT
      id,
      COALESCE("morningIn", false) AS req_mi,
      COALESCE("morningOut", false) AS req_mo,
      COALESCE("afternoonIn", false) AS req_ai,
      COALESCE("afternoonOut", false) AS req_ao,
      COALESCE("providePoints", false) AS provide_points,
      COALESCE("pointsAwarded", 0) AS points_awarded,
      ((CASE WHEN COALESCE("morningIn", false) THEN 50 ELSE 0 END) +
       (CASE WHEN COALESCE("morningOut", false) THEN 50 ELSE 0 END) +
       (CASE WHEN COALESCE("afternoonIn", false) THEN 50 ELSE 0 END) +
       (CASE WHEN COALESCE("afternoonOut", false) THEN 50 ELSE 0 END)) AS max_fine
    FROM public.events
    WHERE ("isCompulsory" = true OR "isCompulsory" IS NULL)
      AND ("isVoid" = false OR "isVoid" IS NULL)
  ),
  base_totals AS (
    SELECT COALESCE(SUM(max_fine), 0) AS total_base_fine FROM active_events
  ),
  rated_lookup AS (
    SELECT DISTINCT r.event_id, lower(r.student_email) AS email
    FROM target_list t
    JOIN public.event_ratings r ON lower(r.student_email) = t.email
    JOIN active_events ae ON ae.id = r.event_id
    WHERE r.student_email IS NOT NULL AND r.student_email <> ''
    UNION
    SELECT DISTINCT r.event_id, mu.email
    FROM matched_users mu
    JOIN public.event_ratings r ON mu.name <> '' AND lower(r.student_name) = lower(mu.name)
    JOIN active_events ae ON ae.id = r.event_id
    WHERE (r.student_email IS NULL OR r.student_email = '')
      AND r.student_name IS NOT NULL
      AND trim(r.student_name) <> ''
  ),
  student_credits AS (
    SELECT
      r.email,
      SUM(
        (CASE WHEN ae.req_mi AND COALESCE(a."morningIn", false) THEN 50 ELSE 0 END) +
        (CASE WHEN ae.req_mo AND COALESCE(a."morningOut", false) THEN 50 ELSE 0 END) +
        (CASE WHEN ae.req_ai AND COALESCE(a."afternoonIn", false) THEN 50 ELSE 0 END) +
        (CASE WHEN ae.req_ao AND COALESCE(a."afternoonOut", false) THEN 50 ELSE 0 END)
      ) AS fine_reduction,
      SUM(
        CASE
          WHEN ae.provide_points AND a.id IS NOT NULL AND (
            (NOT ae.req_mi OR COALESCE(a."morningIn", false)) AND
            (NOT ae.req_mo OR COALESCE(a."morningOut", false)) AND
            (NOT ae.req_ai OR COALESCE(a."afternoonIn", false)) AND
            (NOT ae.req_ao OR COALESCE(a."afternoonOut", false)) AND
            (ae.req_mi OR ae.req_mo OR ae.req_ai OR ae.req_ao)
          ) THEN ae.points_awarded
          ELSE 0
        END
      ) AS total_points
    FROM rated_lookup r
    JOIN active_events ae ON ae.id = r.event_id
    JOIN public.attendees a
      ON a."eventId" = r.event_id
     AND lower(a.student_email) = r.email
    GROUP BY r.email
  )
  INSERT INTO public.student_fines_summary (
    student_uid, student_email, student_name, accumulated_dues, hours_rendered, total_points, last_updated
  )
  SELECT
    u.uid,
    u.email,
    u.name,
    GREATEST(bt.total_base_fine - COALESCE(sc.fine_reduction, 0), 0) AS accumulated_dues,
    0 AS hours_rendered,
    COALESCE(sc.total_points, 0) AS total_points,
    now()
  FROM matched_users u
  CROSS JOIN base_totals bt
  LEFT JOIN student_credits sc ON sc.email = u.email
  ON CONFLICT (student_uid) DO UPDATE SET
    student_name = EXCLUDED.student_name,
    student_email = EXCLUDED.student_email,
    accumulated_dues = EXCLUDED.accumulated_dues,
    hours_rendered = 0,
    total_points = EXCLUDED.total_points,
    last_updated = now()
  WHERE student_fines_summary.student_name IS DISTINCT FROM EXCLUDED.student_name
     OR student_fines_summary.student_email IS DISTINCT FROM EXCLUDED.student_email
     OR student_fines_summary.accumulated_dues IS DISTINCT FROM EXCLUDED.accumulated_dues
     OR student_fines_summary.hours_rendered IS DISTINCT FROM 0
     OR student_fines_summary.total_points IS DISTINCT FROM EXCLUDED.total_points;
END;
$function$;

CREATE OR REPLACE FUNCTION public.recalculate_student_fines(target_student_email text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  IF target_student_email IS NULL OR trim(target_student_email) = '' THEN
    RETURN;
  END IF;
  PERFORM public.recalculate_fines_for_emails(ARRAY[target_student_email]);
END;
$function$;

CREATE OR REPLACE FUNCTION public.recalculate_all_student_fines()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
BEGIN
  -- Prune any orphaned or email-mismatched rows first so student_email unique constraint never collides
  DELETE FROM public.student_fines_summary s
  WHERE NOT EXISTS (
    SELECT 1 FROM public.users u WHERE u.uid = s.student_uid
  )
  OR EXISTS (
    SELECT 1 FROM public.users u
    WHERE lower(u.email) = lower(s.student_email)
      AND u.uid <> s.student_uid
  );

  WITH dedup_users AS (
    SELECT DISTINCT ON (lower(u.email))
      u.uid,
      lower(u.email) AS email,
      COALESCE(u.name, '') AS name
    FROM public.users u
    WHERE u.email IS NOT NULL AND trim(u.email) <> ''
    ORDER BY lower(u.email), u.created_at DESC NULLS LAST, u.id DESC
  ),
  active_events AS (
    SELECT
      id,
      COALESCE("morningIn", false) AS req_mi,
      COALESCE("morningOut", false) AS req_mo,
      COALESCE("afternoonIn", false) AS req_ai,
      COALESCE("afternoonOut", false) AS req_ao,
      COALESCE("providePoints", false) AS provide_points,
      COALESCE("pointsAwarded", 0) AS points_awarded,
      ((CASE WHEN COALESCE("morningIn", false) THEN 50 ELSE 0 END) +
       (CASE WHEN COALESCE("morningOut", false) THEN 50 ELSE 0 END) +
       (CASE WHEN COALESCE("afternoonIn", false) THEN 50 ELSE 0 END) +
       (CASE WHEN COALESCE("afternoonOut", false) THEN 50 ELSE 0 END)) AS max_fine
    FROM public.events
    WHERE ("isCompulsory" = true OR "isCompulsory" IS NULL)
      AND ("isVoid" = false OR "isVoid" IS NULL)
  ),
  base_totals AS (
    SELECT COALESCE(SUM(max_fine), 0) AS total_base_fine FROM active_events
  ),
  rated_lookup AS (
    SELECT DISTINCT r.event_id, lower(r.student_email) AS email
    FROM public.event_ratings r
    JOIN active_events ae ON ae.id = r.event_id
    WHERE r.student_email IS NOT NULL AND r.student_email <> ''
    UNION
    SELECT DISTINCT r.event_id, u.email
    FROM public.event_ratings r
    JOIN active_events ae ON ae.id = r.event_id
    JOIN dedup_users u ON u.name <> '' AND lower(u.name) = lower(r.student_name)
    WHERE (r.student_email IS NULL OR r.student_email = '')
      AND r.student_name IS NOT NULL
      AND trim(r.student_name) <> ''
  ),
  student_credits AS (
    SELECT
      r.email,
      SUM(
        (CASE WHEN ae.req_mi AND COALESCE(a."morningIn", false) THEN 50 ELSE 0 END) +
        (CASE WHEN ae.req_mo AND COALESCE(a."morningOut", false) THEN 50 ELSE 0 END) +
        (CASE WHEN ae.req_ai AND COALESCE(a."afternoonIn", false) THEN 50 ELSE 0 END) +
        (CASE WHEN ae.req_ao AND COALESCE(a."afternoonOut", false) THEN 50 ELSE 0 END)
      ) AS fine_reduction,
      SUM(
        CASE
          WHEN ae.provide_points AND a.id IS NOT NULL AND (
            (NOT ae.req_mi OR COALESCE(a."morningIn", false)) AND
            (NOT ae.req_mo OR COALESCE(a."morningOut", false)) AND
            (NOT ae.req_ai OR COALESCE(a."afternoonIn", false)) AND
            (NOT ae.req_ao OR COALESCE(a."afternoonOut", false)) AND
            (ae.req_mi OR ae.req_mo OR ae.req_ai OR ae.req_ao)
          ) THEN ae.points_awarded
          ELSE 0
        END
      ) AS total_points
    FROM rated_lookup r
    JOIN active_events ae ON ae.id = r.event_id
    JOIN public.attendees a
      ON a."eventId" = r.event_id
     AND lower(a.student_email) = r.email
    GROUP BY r.email
  )
  INSERT INTO public.student_fines_summary (
    student_uid, student_email, student_name, accumulated_dues, hours_rendered, total_points, last_updated
  )
  SELECT
    u.uid AS student_uid,
    u.email AS student_email,
    u.name AS student_name,
    GREATEST(bt.total_base_fine - COALESCE(sc.fine_reduction, 0), 0) AS accumulated_dues,
    0 AS hours_rendered,
    COALESCE(sc.total_points, 0) AS total_points,
    now() AS last_updated
  FROM dedup_users u
  CROSS JOIN base_totals bt
  LEFT JOIN student_credits sc ON sc.email = u.email
  ON CONFLICT (student_uid) DO UPDATE SET
    student_name = EXCLUDED.student_name,
    student_email = EXCLUDED.student_email,
    accumulated_dues = EXCLUDED.accumulated_dues,
    hours_rendered = EXCLUDED.hours_rendered,
    total_points = EXCLUDED.total_points,
    last_updated = now()
  WHERE student_fines_summary.student_name IS DISTINCT FROM EXCLUDED.student_name
     OR student_fines_summary.student_email IS DISTINCT FROM EXCLUDED.student_email
     OR student_fines_summary.accumulated_dues IS DISTINCT FROM EXCLUDED.accumulated_dues
     OR student_fines_summary.hours_rendered IS DISTINCT FROM EXCLUDED.hours_rendered
     OR student_fines_summary.total_points IS DISTINCT FROM EXCLUDED.total_points;
END;
$function$;

-- ============================================================================
-- 4. Statement-level triggers for users & attendees (eliminates row-by-row storms)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.trg_users_stmt_fines_fn()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_emails text[];
BEGIN
  IF pg_trigger_depth() > 1 THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'DELETE' THEN
    DELETE FROM public.student_fines_summary s
    USING old_table o
    WHERE s.student_uid = o.uid
       OR lower(s.student_email) = lower(o.email);
    RETURN NULL;
  ELSIF TG_OP = 'INSERT' THEN
    SELECT ARRAY_AGG(DISTINCT lower(trim(email)))
    INTO v_emails
    FROM new_table
    WHERE email IS NOT NULL AND trim(email) <> '';

    IF v_emails IS NOT NULL THEN
      PERFORM public.recalculate_fines_for_emails(v_emails);
    END IF;
    RETURN NULL;
  ELSIF TG_OP = 'UPDATE' THEN
    -- Only recalculate for rows where email or name actually changed
    DELETE FROM public.student_fines_summary s
    USING old_table o
    JOIN new_table n ON n.uid = o.uid
    WHERE s.student_uid = o.uid
      AND lower(COALESCE(n.email, '')) <> lower(COALESCE(o.email, ''));

    SELECT ARRAY_AGG(DISTINCT lower(trim(n.email)))
    INTO v_emails
    FROM new_table n
    JOIN old_table o ON o.uid = n.uid
    WHERE n.email IS NOT NULL AND trim(n.email) <> ''
      AND (
        lower(COALESCE(n.email, '')) <> lower(COALESCE(o.email, ''))
        OR COALESCE(n.name, '') <> COALESCE(o.name, '')
      );

    IF v_emails IS NOT NULL THEN
      PERFORM public.recalculate_fines_for_emails(v_emails);
    END IF;
    RETURN NULL;
  END IF;

  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS trg_users_insert_fines ON public.users;
DROP TRIGGER IF EXISTS trg_users_stmt_insert_fines ON public.users;
DROP TRIGGER IF EXISTS trg_users_stmt_update_fines ON public.users;
DROP TRIGGER IF EXISTS trg_users_stmt_delete_fines ON public.users;

CREATE TRIGGER trg_users_stmt_insert_fines
AFTER INSERT ON public.users
REFERENCING NEW TABLE AS new_table
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_users_stmt_fines_fn();

CREATE TRIGGER trg_users_stmt_update_fines
AFTER UPDATE ON public.users
REFERENCING OLD TABLE AS old_table NEW TABLE AS new_table
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_users_stmt_fines_fn();

CREATE TRIGGER trg_users_stmt_delete_fines
AFTER DELETE ON public.users
REFERENCING OLD TABLE AS old_table
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_users_stmt_fines_fn();

CREATE OR REPLACE FUNCTION public.trg_attendees_stmt_fines_fn()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_emails text[];
BEGIN
  IF current_setting('app.skip_attendee_fines_trigger', true) = 'true' THEN
    RETURN NULL;
  END IF;

  IF pg_trigger_depth() > 1 THEN
    RETURN NULL;
  END IF;

  IF TG_OP = 'INSERT' THEN
    SELECT ARRAY_AGG(DISTINCT lower(trim(COALESCE(student_email, email))))
    INTO v_emails
    FROM new_table
    WHERE COALESCE(student_email, email) IS NOT NULL
      AND trim(COALESCE(student_email, email)) <> '';
  ELSIF TG_OP = 'DELETE' THEN
    SELECT ARRAY_AGG(DISTINCT lower(trim(COALESCE(student_email, email))))
    INTO v_emails
    FROM old_table
    WHERE COALESCE(student_email, email) IS NOT NULL
      AND trim(COALESCE(student_email, email)) <> '';
  ELSE
    SELECT ARRAY_AGG(DISTINCT e)
    INTO v_emails
    FROM (
      SELECT lower(trim(COALESCE(student_email, email))) AS e
      FROM new_table
      WHERE COALESCE(student_email, email) IS NOT NULL
      UNION
      SELECT lower(trim(COALESCE(student_email, email))) AS e
      FROM old_table
      WHERE COALESCE(student_email, email) IS NOT NULL
    ) t
    WHERE e <> '';
  END IF;

  IF v_emails IS NOT NULL AND array_length(v_emails, 1) > 0 THEN
    PERFORM public.recalculate_fines_for_emails(v_emails);
  END IF;

  RETURN NULL;
END;
$function$;

DROP TRIGGER IF EXISTS trg_attendees_update_fines ON public.attendees;
DROP TRIGGER IF EXISTS trg_attendees_stmt_insert_fines ON public.attendees;
DROP TRIGGER IF EXISTS trg_attendees_stmt_update_fines ON public.attendees;
DROP TRIGGER IF EXISTS trg_attendees_stmt_delete_fines ON public.attendees;

CREATE TRIGGER trg_attendees_stmt_insert_fines
AFTER INSERT ON public.attendees
REFERENCING NEW TABLE AS new_table
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_attendees_stmt_fines_fn();

CREATE TRIGGER trg_attendees_stmt_update_fines
AFTER UPDATE ON public.attendees
REFERENCING OLD TABLE AS old_table NEW TABLE AS new_table
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_attendees_stmt_fines_fn();

CREATE TRIGGER trg_attendees_stmt_delete_fines
AFTER DELETE ON public.attendees
REFERENCING OLD TABLE AS old_table
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_attendees_stmt_fines_fn();

-- Scope events UPDATE trigger to fine/point-relevant columns only
DROP TRIGGER IF EXISTS trg_events_update_fines ON public.events;
DROP TRIGGER IF EXISTS trg_events_insert_delete_fines ON public.events;

CREATE TRIGGER trg_events_insert_delete_fines
AFTER INSERT OR DELETE ON public.events
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_fines_on_event_change();

CREATE TRIGGER trg_events_update_fines
AFTER UPDATE OF "isCompulsory", "isVoid", "morningIn", "morningOut", "afternoonIn", "afternoonOut", "providePoints", "pointsAwarded" ON public.events
FOR EACH STATEMENT
EXECUTE FUNCTION public.trg_fines_on_event_change();

-- ============================================================================
-- 5. Optimize record_attendance_scan (short-circuit duplicate before rating query)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.record_attendance_scan(
  p_event_id text,
  p_scanned_email text,
  p_scanned_name text,
  p_field_to_set text,
  p_is_admin_scan boolean DEFAULT false,
  p_scanner_email text DEFAULT NULL::text,
  p_phone text DEFAULT ''::text,
  p_dept text DEFAULT ''::text,
  p_program text DEFAULT ''::text,
  p_year text DEFAULT ''::text
)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
    v_event RECORD;
    v_attendee RECORD;
    v_clean_email TEXT := lower(trim(p_scanned_email));
    v_clean_scanner TEXT := CASE WHEN p_scanner_email IS NOT NULL THEN lower(trim(p_scanner_email)) ELSE NULL END;
    v_time_field TEXT := p_field_to_set || 'Time';
    v_manual_field TEXT := p_field_to_set || 'Manual';
    v_by_field TEXT := p_field_to_set || 'By';
    v_points_to_award INTEGER := 0;
    v_is_rated BOOLEAN := false;
    v_result JSONB;
BEGIN
    -- 1. Validate field name before any DB query
    IF p_field_to_set NOT IN ('morningIn', 'morningOut', 'afternoonIn', 'afternoonOut') THEN
        RETURN jsonb_build_object('success', false, 'status', 'error', 'error', 'Invalid field_to_set');
    END IF;

    -- 2. Validate event existence
    SELECT id, "providePoints", "pointsAwarded"
      INTO v_event
      FROM public.events
     WHERE id = p_event_id::uuid;

    IF v_event.id IS NULL THEN
        RETURN jsonb_build_object('success', false, 'status', 'error', 'error', 'Event not found');
    END IF;

    -- 3. Lock attendee row if exists to prevent race conditions
    SELECT * INTO v_attendee
      FROM public.attendees
     WHERE "eventId" = v_event.id
       AND (lower(student_email) = v_clean_email OR lower(email) = v_clean_email)
     FOR UPDATE;

    -- 4. Short-circuit duplicate scan BEFORE querying event_ratings
    IF v_attendee.id IS NOT NULL THEN
        IF (p_field_to_set = 'morningIn' AND COALESCE(v_attendee."morningIn", false) = true) OR
           (p_field_to_set = 'morningOut' AND COALESCE(v_attendee."morningOut", false) = true) OR
           (p_field_to_set = 'afternoonIn' AND COALESCE(v_attendee."afternoonIn", false) = true) OR
           (p_field_to_set = 'afternoonOut' AND COALESCE(v_attendee."afternoonOut", false) = true) THEN
            RETURN jsonb_build_object('success', false, 'status', 'duplicate', 'name', v_attendee.name);
        END IF;
    END IF;

    -- 5. Only query event_ratings if this event awards points
    IF COALESCE(v_event."providePoints", false) THEN
        SELECT EXISTS (
            SELECT 1 FROM public.event_ratings
             WHERE event_id = v_event.id
               AND (
                 lower(student_email) = v_clean_email
                 OR (v_attendee.name IS NOT NULL AND v_attendee.name <> '' AND lower(student_name) = lower(v_attendee.name))
                 OR (p_scanned_name IS NOT NULL AND p_scanned_name <> '' AND lower(student_name) = lower(p_scanned_name))
               )
               AND feedback_text IS NOT NULL AND feedback_text <> ''
        ) INTO v_is_rated;

        IF v_is_rated THEN
            v_points_to_award := COALESCE(v_event."pointsAwarded", 0);
        END IF;
    END IF;

    IF v_attendee.id IS NOT NULL THEN
        EXECUTE format(
            'UPDATE public.attendees SET
                %I = true,
                %I = now(),
                %I = $1,
                %I = $2,
                scanned_by_accounts = CASE
                    WHEN $2 IS NOT NULL AND NOT ($2 = ANY(COALESCE(scanned_by_accounts, ARRAY[]::text[])))
                    THEN array_append(COALESCE(scanned_by_accounts, ARRAY[]::text[]), $2)
                    ELSE COALESCE(scanned_by_accounts, ARRAY[]::text[])
                END,
                "pointsEarned" = $3
             WHERE id = $4 RETURNING to_jsonb(attendees.*)',
            p_field_to_set, v_time_field, v_manual_field, v_by_field
        ) USING p_is_admin_scan, v_clean_scanner, v_points_to_award, v_attendee.id INTO v_result;

        RETURN jsonb_build_object('success', true, 'status', 'updated', 'attendee', v_result);
    ELSE
        EXECUTE format(
            'INSERT INTO public.attendees (
                name, email, student_email, "phoneNumber", department, program, "yearLevel", "eventId",
                %I, %I, %I, %I, scanned_by_accounts, "pointsEarned"
            ) VALUES (
                $1, $2, $2, $3, $4, $5, $6, $7,
                true, now(), $8, $9,
                CASE WHEN $9 IS NOT NULL THEN ARRAY[$9]::text[] ELSE ARRAY[]::text[] END,
                $10
            ) RETURNING to_jsonb(attendees.*)',
            p_field_to_set, v_time_field, v_manual_field, v_by_field
        ) USING
            p_scanned_name, v_clean_email, p_phone, p_dept, p_program, p_year, v_event.id,
            p_is_admin_scan, v_clean_scanner, v_points_to_award
        INTO v_result;

        RETURN jsonb_build_object('success', true, 'status', 'created', 'attendee', v_result);
    END IF;
EXCEPTION
    WHEN unique_violation THEN
        SELECT * INTO v_attendee
          FROM public.attendees
         WHERE "eventId" = p_event_id::uuid
           AND (lower(student_email) = v_clean_email OR lower(email) = v_clean_email)
         FOR UPDATE;

        IF v_attendee.id IS NOT NULL THEN
            IF (p_field_to_set = 'morningIn' AND COALESCE(v_attendee."morningIn", false) = true) OR
               (p_field_to_set = 'morningOut' AND COALESCE(v_attendee."morningOut", false) = true) OR
               (p_field_to_set = 'afternoonIn' AND COALESCE(v_attendee."afternoonIn", false) = true) OR
               (p_field_to_set = 'afternoonOut' AND COALESCE(v_attendee."afternoonOut", false) = true) THEN
                RETURN jsonb_build_object('success', false, 'status', 'duplicate', 'name', v_attendee.name);
            END IF;

            EXECUTE format(
                'UPDATE public.attendees SET
                    %I = true,
                    %I = now(),
                    %I = $1,
                    %I = $2,
                    scanned_by_accounts = CASE
                        WHEN $2 IS NOT NULL AND NOT ($2 = ANY(COALESCE(scanned_by_accounts, ARRAY[]::text[])))
                        THEN array_append(COALESCE(scanned_by_accounts, ARRAY[]::text[]), $2)
                        ELSE COALESCE(scanned_by_accounts, ARRAY[]::text[])
                    END,
                    "pointsEarned" = $3
                 WHERE id = $4 RETURNING to_jsonb(attendees.*)',
                p_field_to_set, v_time_field, v_manual_field, v_by_field
            ) USING p_is_admin_scan, v_clean_scanner, v_points_to_award, v_attendee.id INTO v_result;

            RETURN jsonb_build_object('success', true, 'status', 'updated', 'attendee', v_result);
        END IF;

        RETURN jsonb_build_object('success', false, 'status', 'error', 'error', 'Concurrent collision');
END;
$function$;

-- ============================================================================
-- 6. Batch Admin RPCs (replaces 5,000-request browser loops)
-- ============================================================================
CREATE OR REPLACE FUNCTION public.sync_event_attendee_points(p_event_id uuid)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_event RECORD;
  v_updated integer := 0;
BEGIN
  SELECT id, "providePoints", "pointsAwarded"
  INTO v_event
  FROM public.events
  WHERE id = p_event_id;

  IF v_event.id IS NULL THEN
    RETURN 0;
  END IF;

  PERFORM set_config('app.skip_attendee_fines_trigger', 'true', true);

  IF COALESCE(v_event."providePoints", false) THEN
    UPDATE public.attendees a
    SET "pointsEarned" = COALESCE(v_event."pointsAwarded", 0) * (
      (CASE WHEN COALESCE(a."morningIn", false) THEN 1 ELSE 0 END) +
      (CASE WHEN COALESCE(a."morningOut", false) THEN 1 ELSE 0 END) +
      (CASE WHEN COALESCE(a."afternoonIn", false) THEN 1 ELSE 0 END) +
      (CASE WHEN COALESCE(a."afternoonOut", false) THEN 1 ELSE 0 END)
    )
    WHERE a."eventId" = p_event_id;
  ELSE
    UPDATE public.attendees
    SET "pointsEarned" = 0
    WHERE "eventId" = p_event_id
      AND COALESCE("pointsEarned", 0) <> 0;
  END IF;

  GET DIAGNOSTICS v_updated = ROW_COUNT;

  PERFORM set_config('app.skip_attendee_fines_trigger', 'false', true);
  PERFORM public.recalculate_all_student_fines();

  RETURN v_updated;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.sync_event_attendee_points(uuid) TO authenticated, service_role;

CREATE OR REPLACE FUNCTION public.mark_student_complied(p_student_email text)
RETURNS integer
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'public'
AS $function$
DECLARE
  v_clean_email text := lower(trim(p_student_email));
  v_user RECORD;
  v_affected integer := 0;
BEGIN
  IF v_clean_email IS NULL OR v_clean_email = '' THEN
    RETURN 0;
  END IF;

  SELECT uid, name, phone, department, program, year_level
  INTO v_user
  FROM public.users
  WHERE lower(email) = v_clean_email
  LIMIT 1;

  PERFORM set_config('app.skip_attendee_fines_trigger', 'true', true);

  INSERT INTO public.attendees (
    name, email, student_email, "phoneNumber", department, program, "yearLevel", "eventId",
    "morningIn", "morningOut", "afternoonIn", "afternoonOut", "pointsEarned"
  )
  SELECT
    COALESCE(NULLIF(v_user.name, ''), split_part(v_clean_email, '@', 1)),
    v_clean_email,
    v_clean_email,
    COALESCE(v_user.phone, ''),
    COALESCE(v_user.department, ''),
    COALESCE(v_user.program, ''),
    COALESCE(v_user.year_level, ''),
    e.id,
    CASE WHEN e.duration IN ('morning', 'whole day') OR COALESCE(e."morningIn", false) THEN true ELSE false END,
    CASE WHEN e.duration IN ('morning', 'whole day') OR COALESCE(e."morningOut", false) THEN true ELSE false END,
    CASE WHEN e.duration IN ('afternoon', 'whole day') OR COALESCE(e."afternoonIn", false) THEN true ELSE false END,
    CASE WHEN e.duration IN ('afternoon', 'whole day') OR COALESCE(e."afternoonOut", false) THEN true ELSE false END,
    CASE WHEN COALESCE(e."providePoints", false) THEN
      COALESCE(e."pointsAwarded", 0) * (
        (CASE WHEN e.duration IN ('morning', 'whole day') OR COALESCE(e."morningIn", false) THEN 1 ELSE 0 END) +
        (CASE WHEN e.duration IN ('morning', 'whole day') OR COALESCE(e."morningOut", false) THEN 1 ELSE 0 END) +
        (CASE WHEN e.duration IN ('afternoon', 'whole day') OR COALESCE(e."afternoonIn", false) THEN 1 ELSE 0 END) +
        (CASE WHEN e.duration IN ('afternoon', 'whole day') OR COALESCE(e."afternoonOut", false) THEN 1 ELSE 0 END)
      )
    ELSE 0 END
  FROM public.events e
  WHERE COALESCE(e."isVoid", false) = false
  ON CONFLICT (student_email, "eventId") DO UPDATE SET
    "morningIn" = attendees."morningIn" OR EXCLUDED."morningIn",
    "morningOut" = attendees."morningOut" OR EXCLUDED."morningOut",
    "afternoonIn" = attendees."afternoonIn" OR EXCLUDED."afternoonIn",
    "afternoonOut" = attendees."afternoonOut" OR EXCLUDED."afternoonOut",
    "pointsEarned" = GREATEST(COALESCE(attendees."pointsEarned", 0), EXCLUDED."pointsEarned");

  GET DIAGNOSTICS v_affected = ROW_COUNT;

  PERFORM set_config('app.skip_attendee_fines_trigger', 'false', true);
  PERFORM public.recalculate_student_fines(v_clean_email);

  RETURN v_affected;
END;
$function$;

GRANT EXECUTE ON FUNCTION public.mark_student_complied(text) TO authenticated, service_role;

-- ============================================================================
-- 7. Index cleanup, search_path hardening, security_invoker & RLS cleanup
-- ============================================================================
DROP INDEX IF EXISTS public.idx_attendees_email;
CREATE INDEX IF NOT EXISTS idx_events_compulsory_active
  ON public.events (id)
  WHERE ("isCompulsory" = true OR "isCompulsory" IS NULL)
    AND ("isVoid" = false OR "isVoid" IS NULL);

-- Security invoker on views
ALTER VIEW public.student_fines_view SET (security_invoker = true);
ALTER VIEW public.admin_event_ratings SET (security_invoker = true);

-- Set deterministic search_path on existing functions
ALTER FUNCTION public.clean_old_logs() SET search_path TO 'public';
ALTER FUNCTION public.delete_auth_user() SET search_path TO 'public', 'auth';
ALTER FUNCTION public.delete_auth_web_user() SET search_path TO 'public', 'auth';
ALTER FUNCTION public.handle_delete_user() SET search_path TO 'public';
ALTER FUNCTION public.trg_fines_on_event_change() SET search_path TO 'public';
ALTER FUNCTION public.trg_fines_on_rating_change() SET search_path TO 'public';
ALTER FUNCTION public.void_event(uuid, text) SET search_path TO 'public';
ALTER FUNCTION public.undo_void_event(uuid, text) SET search_path TO 'public';
ALTER FUNCTION public.check_auth_rate_limit(text) SET search_path TO 'public';
ALTER FUNCTION public.record_auth_attempt(text, boolean) SET search_path TO 'public';

-- Consolidate redundant permissive RLS policies flagged by Supabase Advisors
DROP POLICY IF EXISTS "Allow read student_fines_summary" ON public.student_fines_summary;
DROP POLICY IF EXISTS "Allow authenticated access" ON public.users;
DROP POLICY IF EXISTS "Allow insert/update/delete for authenticated users" ON public.event_ratings;
DROP POLICY IF EXISTS "Allow read for all users" ON public.event_ratings;
DROP POLICY IF EXISTS "Allow read for authenticated users" ON public.event_ratings;
DROP POLICY IF EXISTS "fines_notice_read" ON public.fines_notice;
DROP POLICY IF EXISTS "fines_notice_write" ON public.fines_notice;
DROP POLICY IF EXISTS "Admins can do everything on logs" ON public.logs;
DROP POLICY IF EXISTS "Allow write access to authenticated users" ON public.system_settings;
DROP POLICY IF EXISTS "Allow authenticated insert system_settings" ON public.system_settings;
DROP POLICY IF EXISTS "Allow authenticated update system_settings" ON public.system_settings;
DROP POLICY IF EXISTS "Allow authenticated delete system_settings" ON public.system_settings;
CREATE POLICY "Allow authenticated insert system_settings" ON public.system_settings FOR INSERT TO authenticated WITH CHECK (true);
CREATE POLICY "Allow authenticated update system_settings" ON public.system_settings FOR UPDATE TO authenticated USING (true) WITH CHECK (true);
CREATE POLICY "Allow authenticated delete system_settings" ON public.system_settings FOR DELETE TO authenticated USING (true);

-- Ensure clean single policy on logs for all operations if needed
DROP POLICY IF EXISTS "Allow all on logs" ON public.logs;
CREATE POLICY "Allow all on logs" ON public.logs FOR ALL TO public USING (true) WITH CHECK (true);
DROP POLICY IF EXISTS "Allow anonymous inserts to logs" ON public.logs;
DROP POLICY IF EXISTS "Allow anonymous reads of logs" ON public.logs;

-- Re-sync summary table cleanly now
SELECT public.recalculate_all_student_fines();