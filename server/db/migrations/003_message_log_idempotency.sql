-- Migration 003: Idempotency + consistency guards for message_log.
-- Safe to re-run.

-- 1) Allow transitional rows for claim-and-send flows if needed in future.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'message_log_status_check'
  ) THEN
    ALTER TABLE message_log DROP CONSTRAINT message_log_status_check;
  END IF;
END $$;

ALTER TABLE message_log
  ADD CONSTRAINT message_log_status_check
  CHECK (status IN ('sent', 'failed', 'skipped', 'processing'));

-- 2) Enforce message_type/step_number consistency.
DO $$
BEGIN
  IF EXISTS (
    SELECT 1
    FROM pg_constraint
    WHERE conname = 'message_log_step_consistency_check'
  ) THEN
    ALTER TABLE message_log DROP CONSTRAINT message_log_step_consistency_check;
  END IF;
END $$;

ALTER TABLE message_log
  ADD CONSTRAINT message_log_step_consistency_check
  CHECK (
    (message_type = 'welcome' AND step_number IS NULL)
    OR
    (message_type = 'followup' AND step_number IS NOT NULL AND step_number > 0)
  );

-- 3) Deduplicate historical rows before adding uniqueness constraints.
-- Keep the earliest row for each duplicate key and remove the rest.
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
FROM removed_followups;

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
FROM removed_welcomes;

-- 4) Add idempotency indexes.
CREATE UNIQUE INDEX IF NOT EXISTS uq_message_log_followup_once
  ON message_log (connect_card_id, step_number)
  WHERE message_type = 'followup' AND step_number IS NOT NULL;

CREATE UNIQUE INDEX IF NOT EXISTS uq_message_log_welcome_once
  ON message_log (connect_card_id)
  WHERE message_type = 'welcome';
