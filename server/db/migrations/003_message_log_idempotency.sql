-- Migration 003: Idempotency + consistency guards for message_log.
-- Safe to re-run.

DO $$
BEGIN
  IF to_regclass('public.message_log') IS NULL THEN
    RAISE NOTICE 'Skipping migration 003: table public.message_log does not exist. Run 002_messaging.sql first.';
  END IF;
END $$;

-- 1) Allow transitional rows for claim-and-send flows if needed in future.
ALTER TABLE IF EXISTS message_log DROP CONSTRAINT IF EXISTS message_log_status_check;

ALTER TABLE IF EXISTS message_log
  ADD CONSTRAINT message_log_status_check
  CHECK (status IN ('sent', 'failed', 'skipped', 'processing'));

-- 2) Enforce message_type/step_number consistency.
ALTER TABLE IF EXISTS message_log DROP CONSTRAINT IF EXISTS message_log_step_consistency_check;

ALTER TABLE IF EXISTS message_log
  ADD CONSTRAINT message_log_step_consistency_check
  CHECK (
    (message_type = 'welcome' AND step_number IS NULL)
    OR
    (message_type = 'followup' AND step_number IS NOT NULL AND step_number > 0)
  );

-- 3) Deduplicate historical rows before adding uniqueness constraints.
-- Keep the earliest row for each duplicate key and remove the rest.
DO $$
BEGIN
  IF to_regclass('public.message_log') IS NOT NULL THEN
    EXECUTE $sql$
      WITH ranked_followups AS (
        SELECT id,
               ROW_NUMBER() OVER (
                 PARTITION BY connect_card_id, step_number
                 ORDER BY id
               ) AS rn
        FROM message_log
        WHERE message_type = 'followup'
          AND step_number IS NOT NULL
      ),
      removed_followups AS (
        DELETE FROM message_log
        WHERE id IN (SELECT id FROM ranked_followups WHERE rn > 1)
        RETURNING id
      )
      SELECT COUNT(*) AS removed_followup_duplicates
      FROM removed_followups
    $sql$;

    EXECUTE $sql$
      WITH ranked_welcomes AS (
        SELECT id,
               ROW_NUMBER() OVER (
                 PARTITION BY connect_card_id
                 ORDER BY id
               ) AS rn
        FROM message_log
        WHERE message_type = 'welcome'
      ),
      removed_welcomes AS (
        DELETE FROM message_log
        WHERE id IN (SELECT id FROM ranked_welcomes WHERE rn > 1)
        RETURNING id
      )
      SELECT COUNT(*) AS removed_welcome_duplicates
      FROM removed_welcomes
    $sql$;
  END IF;
END $$;

-- 4) Add idempotency indexes.
DO $$
BEGIN
  IF to_regclass('public.message_log') IS NOT NULL THEN
    EXECUTE 'CREATE UNIQUE INDEX IF NOT EXISTS uq_message_log_followup_once
      ON message_log (connect_card_id, step_number)
      WHERE message_type = ''followup'' AND step_number IS NOT NULL';

    EXECUTE 'CREATE UNIQUE INDEX IF NOT EXISTS uq_message_log_welcome_once
      ON message_log (connect_card_id)
      WHERE message_type = ''welcome''';
  END IF;
END $$;
