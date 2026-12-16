const cron = require("node-cron");
const pool = require("../db/pool");

// Re-use send helpers from messagingService
const { _sendSms, _sendEmail, _logMessage, _interpolate } = require("./messagingService");

/**
 * Finds all follow-up messages that are due today and have not been sent yet.
 *
 * Logic:
 *   - For each connect_card (visitor only, not opted out):
 *       - Load the follow-up schedule for the card's ministry account
 *         (or the system default if the account is on the free plan).
 *       - For each schedule step, check if today >= created_at + delay_days.
 *       - Skip if a message_log row already exists for this card + step.
 *       - Skip if card has no contact info for the required channel.
 */
async function processDueFollowUps() {
  const lockId = 4680021;
  const lockResult = await pool.query("SELECT pg_try_advisory_lock($1) AS locked", [lockId]);

  if (!lockResult.rows[0]?.locked) {
    console.log("[followup-cron] Another worker holds the scheduler lock. Skipping this run.");
    return;
  }

  try {
    console.log("[followup-cron] Running follow-up check...");

    const dueRows = await pool.query(`
    SELECT
      cc.id              AS connect_card_id,
      cc.first_name,
      cc.email,
      cc.phone,
      cc.created_at      AS card_created_at,
      cc.opted_out,
      cc.attendee_type,
      a.id               AS account_id,
      a.orgname          AS church_name,
      a.plan_id,
      fs.id              AS schedule_id,
      fs.step_number,
      fs.delay_days,
      fs.channel,
      fs.subject,
      fs.body,
      fs.is_default
    FROM connect_cards cc
    JOIN accounts a
      ON a.accountkey = cc.ministry_id
    JOIN followup_schedule fs
      ON (
        -- Premium/custom schedule: use account schedule rows.
        (
          fs.account_id = a.id
          AND EXISTS (
            SELECT 1
            FROM subscription_plans sp
            WHERE sp.id = a.plan_id
              AND sp.can_customize_schedule = true
          )
        )
        OR
        -- Free/non-custom schedule: use system default rows only.
        (
          fs.account_id IS NULL
          AND fs.is_default = true
          AND NOT EXISTS (
            SELECT 1
            FROM subscription_plans sp
            WHERE sp.id = a.plan_id
              AND sp.can_customize_schedule = true
          )
        )
      )
    LEFT JOIN message_log ml
      ON ml.connect_card_id = cc.id
     AND ml.step_number     = fs.step_number
     AND ml.message_type    = 'followup'
    WHERE
      cc.opted_out = false
      AND cc.attendee_type = 'visitor'
      AND ml.id IS NULL   -- not yet sent
      AND NOW() >= cc.created_at + (fs.delay_days || ' days')::interval
    ORDER BY cc.id, fs.step_number
  `);

    if (dueRows.rows.length === 0) {
      console.log("[followup-cron] No follow-ups due.");
      return;
    }

    console.log(`[followup-cron] ${dueRows.rows.length} follow-up(s) to process.`);

    for (const row of dueRows.rows) {
      const hasPhone = Boolean(row.phone && row.phone.trim());
      const hasEmail = Boolean(row.email && row.email.trim());

      // Determine actual channel to use — honour the schedule preference,
      // but fall back gracefully if the visitor doesn't have that contact type
      let channel = row.channel;
      let recipient = null;

      if (channel === "sms" && hasPhone) {
        recipient = row.phone.trim();
      } else if (channel === "email" && hasEmail) {
        recipient = row.email.trim();
      } else if (channel === "sms" && !hasPhone && hasEmail) {
        // Scheduled for SMS but only have email — fall back to email
        channel = "email";
        recipient = row.email.trim();
      } else {
        // No contact info available for this step — skip
        await _logMessage({
          connectCardId: row.connect_card_id,
          accountId: row.account_id,
          channel: row.channel,
          messageType: "followup",
          stepNumber: row.step_number,
          recipient: "(none)",
          status: "skipped",
          providerMsgId: null,
          errorText: "No contact info available for channel",
        });
        console.log(`[followup-cron] Skipped card=${row.connect_card_id} step=${row.step_number} — no contact info`);
        continue;
      }

      const unsubscribeUrl = `${process.env.APP_BASE_URL || "https://connectcards.live"}/unsubscribe/${row.connect_card_id}`;
      const vars = {
        first_name: row.first_name,
        church_name: row.church_name,
        unsubscribe_url: unsubscribeUrl,
      };

      const body = _interpolate(row.body, vars);
      const subject = row.subject ? _interpolate(row.subject, vars) : null;

      let providerMsgId = null;
      let status = "sent";
      let errorText = null;

      try {
        if (channel === "sms") {
          providerMsgId = await _sendSms({ to: recipient, body });
        } else {
          providerMsgId = await _sendEmail({ to: recipient, subject, body });
        }
        console.log(`[followup-cron] Sent step=${row.step_number} ${channel} to ${recipient} (card=${row.connect_card_id})`);
      } catch (err) {
        status = "failed";
        errorText = err.message;
        console.error(`[followup-cron] Failed step=${row.step_number} ${channel} to ${recipient}:`, err.message);
      }

      await _logMessage({
        connectCardId: row.connect_card_id,
        accountId: row.account_id,
        channel,
        messageType: "followup",
        stepNumber: row.step_number,
        recipient,
        status,
        providerMsgId,
        errorText,
      });
    }

    console.log("[followup-cron] Follow-up run complete.");
  } finally {
    await pool.query("SELECT pg_advisory_unlock($1)", [lockId]);
  }
}

/**
 * Start the cron job.
 * Runs once per day at 9:00 AM UTC.
 * Set FOLLOWUP_CRON_SCHEDULE env var to override (standard cron syntax).
 */
function startFollowUpScheduler() {
  const schedule = process.env.FOLLOWUP_CRON_SCHEDULE || "0 9 * * *";
  console.log(`[followup-cron] Scheduler started — will run on schedule: "${schedule}"`);

  cron.schedule(schedule, () => {
    processDueFollowUps().catch((err) => {
      console.error("[followup-cron] Unhandled error in processDueFollowUps:", err);
    });
  });
}

module.exports = { startFollowUpScheduler, processDueFollowUps };