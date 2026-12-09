-- Migration 002: Subscription plans, welcome messages, follow-up scheduling, and message logging.
-- Safe to re-run (fully idempotent — uses IF NOT EXISTS, DO blocks, and ON CONFLICT guards).
--
-- Context:
--   The mobile app entry page serves TWO purposes:
--     1. VISITOR  — first-time or returning guest fills out connect card (name + contact info).
--     2. MEMBER   — existing member scans to record attendance only (no contact collection).
--   Both flows write to connect_cards + attendance (already handled by migration 001).
--   This migration adds the messaging layer that fires ONLY when a visitor shares contact info.

-- ============================================================
-- 1. SUBSCRIPTION PLANS
-- ============================================================
CREATE TABLE IF NOT EXISTS subscription_plans (
    id                      serial PRIMARY KEY,
    name                    varchar(50)  NOT NULL UNIQUE,
    max_follow_up_steps     int          NOT NULL DEFAULT 2,
    can_customize_messages  boolean      NOT NULL DEFAULT false,
    can_customize_schedule  boolean      NOT NULL DEFAULT false,
    created_at              timestamp    NOT NULL DEFAULT NOW()
);

-- Seed default plans (idempotent)
INSERT INTO subscription_plans (name, max_follow_up_steps, can_customize_messages, can_customize_schedule)
VALUES
    ('free',     2,  false, false),
    ('standard', 5,  true,  false),
    ('premium',  10, true,  true)
ON CONFLICT (name) DO NOTHING;

-- ============================================================
-- 2. ADD plan_id TO accounts (idempotent)
-- ============================================================
DO $$ BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_name = 'accounts' AND column_name = 'plan_id'
    ) THEN
        ALTER TABLE accounts
            ADD COLUMN plan_id int NOT NULL DEFAULT 1
                REFERENCES subscription_plans(id) ON DELETE SET DEFAULT;
    END IF;
END $$;

-- ============================================================
-- 3. ADD opted_out + attendee_type TO connect_cards (idempotent)
--    opted_out required for CAN-SPAM / TCPA compliance.
--    attendee_type distinguishes visitor vs member on check-in.
-- ============================================================
DO $$ BEGIN
    IF NOT EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_name = 'connect_cards' AND column_name = 'opted_out'
    ) THEN
        ALTER TABLE connect_cards
            ADD COLUMN opted_out      boolean     NOT NULL DEFAULT false,
            ADD COLUMN opted_out_at   timestamp,
            ADD COLUMN attendee_type  varchar(10) NOT NULL DEFAULT 'visitor'
                CHECK (attendee_type IN ('visitor', 'member'));
    END IF;
END $$;

-- ============================================================
-- 4. WELCOME MESSAGES
--    account_id = NULL  → system default (free tier).
--    account_id = <id>  → church override (standard/premium).
--
--    Channel rule (enforced in app layer):
--      phone present  → SMS only
--      email only     → email only
--      member         → no welcome message
-- ============================================================
CREATE TABLE IF NOT EXISTS welcome_messages (
    id          serial PRIMARY KEY,
    account_id  int          REFERENCES accounts(id) ON DELETE CASCADE,
    channel     varchar(10)  NOT NULL CHECK (channel IN ('sms', 'email')),
    subject     varchar(255),
    body        text         NOT NULL,
    is_default  boolean      NOT NULL DEFAULT false,
    created_at  timestamp    NOT NULL DEFAULT NOW(),
    CONSTRAINT welcome_messages_account_channel_key UNIQUE (account_id, channel)
);

-- Seed system default SMS welcome
INSERT INTO welcome_messages (account_id, channel, subject, body, is_default)
SELECT NULL, 'sms', NULL,
    'Hi {{first_name}}, thanks for visiting {{church_name}} today! We''re so glad you joined us. Reply STOP to opt out.',
    true
WHERE NOT EXISTS (
    SELECT 1 FROM welcome_messages WHERE account_id IS NULL AND channel = 'sms' AND is_default = true
);

-- Seed system default email welcome
INSERT INTO welcome_messages (account_id, channel, subject, body, is_default)
SELECT NULL, 'email',
    'Thanks for visiting {{church_name}}!',
    'Hi {{first_name}},

We''re so grateful you joined us at {{church_name}} today. We hope you felt welcome and at home.

We''d love to stay connected — at your pace, only in ways that serve you.

Blessings,
The {{church_name}} Team

To unsubscribe from future emails: {{unsubscribe_url}}',
    true
WHERE NOT EXISTS (
    SELECT 1 FROM welcome_messages WHERE account_id IS NULL AND channel = 'email' AND is_default = true
);

-- ============================================================
-- 5. FOLLOW-UP SCHEDULE
--    account_id = NULL  → default schedule (free tier, 2 steps).
--    account_id = <id>  → church custom schedule (premium).
--    Members are excluded from follow-ups at the app layer.
-- ============================================================
CREATE TABLE IF NOT EXISTS followup_schedule (
    id           serial PRIMARY KEY,
    account_id   int          REFERENCES accounts(id) ON DELETE CASCADE,
    step_number  int          NOT NULL CHECK (step_number > 0),
    delay_days   int          NOT NULL CHECK (delay_days > 0),
    channel      varchar(10)  NOT NULL CHECK (channel IN ('sms', 'email')),
    subject      varchar(255),
    body         text         NOT NULL,
    is_default   boolean      NOT NULL DEFAULT false,
    created_at   timestamp    NOT NULL DEFAULT NOW(),
    CONSTRAINT followup_schedule_account_step_key UNIQUE (account_id, step_number)
);

-- Seed default step 1 (day 3, SMS)
INSERT INTO followup_schedule (account_id, step_number, delay_days, channel, subject, body, is_default)
SELECT NULL, 1, 3, 'sms', NULL,
    'Hi {{first_name}}, it was great meeting you at {{church_name}}! We''d love to see you again. Reply STOP to opt out.',
    true
WHERE NOT EXISTS (
    SELECT 1 FROM followup_schedule WHERE account_id IS NULL AND step_number = 1 AND is_default = true
);

-- Seed default step 2 (day 7, email)
INSERT INTO followup_schedule (account_id, step_number, delay_days, channel, subject, body, is_default)
SELECT NULL, 2, 7, 'email',
    'We''d love to see you again at {{church_name}}',
    'Hi {{first_name}},

It''s been a week since you visited us at {{church_name}} and you''ve been on our minds!

We''d love to have you back anytime. Feel free to reach out if you have any questions.

Blessings,
The {{church_name}} Team

To unsubscribe: {{unsubscribe_url}}',
    true
WHERE NOT EXISTS (
    SELECT 1 FROM followup_schedule WHERE account_id IS NULL AND step_number = 2 AND is_default = true
);

-- ============================================================
-- 6. MESSAGE LOG
--    Tracks every sent/failed/skipped message for auditing
--    and deduplication of follow-ups.
-- ============================================================
CREATE TABLE IF NOT EXISTS message_log (
    id               bigserial    PRIMARY KEY,
    connect_card_id  int          NOT NULL REFERENCES connect_cards(id) ON DELETE CASCADE,
    account_id       int          REFERENCES accounts(id) ON DELETE SET NULL,
    channel          varchar(10)  NOT NULL CHECK (channel IN ('sms', 'email')),
    message_type     varchar(20)  NOT NULL CHECK (message_type IN ('welcome', 'followup')),
    step_number      int,
    recipient        varchar(255) NOT NULL,
    sent_at          timestamp    NOT NULL DEFAULT NOW(),
    status           varchar(20)  NOT NULL DEFAULT 'sent'
                         CHECK (status IN ('sent', 'failed', 'skipped')),
    provider_msg_id  text,
    error_text       text
);

CREATE INDEX IF NOT EXISTS idx_message_log_connect_card ON message_log (connect_card_id);
CREATE INDEX IF NOT EXISTS idx_message_log_sent_at      ON message_log (sent_at);
CREATE INDEX IF NOT EXISTS idx_message_log_status       ON message_log (status);