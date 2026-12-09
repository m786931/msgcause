const twilio = require("twilio");
const postmark = require("postmark");
const pool = require("../db/pool");

const twilioClient = process.env.TWILIO_ACCOUNT_SID && process.env.TWILIO_AUTH_TOKEN
  ? twilio(process.env.TWILIO_ACCOUNT_SID, process.env.TWILIO_AUTH_TOKEN)
  : null;

const postmarkClient = process.env.POSTMARK_API_TOKEN
  ? new postmark.ServerClient(process.env.POSTMARK_API_TOKEN)
  : null;

function interpolate(template, vars) {
  return template.replace(/\{\{(\w+)\}\}/g, (_, key) => vars[key] || "");
}

async function getWelcomeMessage(accountId, channel) {
  // Try church-specific message first, fall back to system default
  const result = await pool.query(
    `SELECT body, subject FROM welcome_messages
     WHERE channel = $1
       AND (account_id = $2 OR (account_id IS NULL AND is_default = true))
     ORDER BY account_id NULLS LAST
     LIMIT 1`,
    [channel, accountId]
  );
  return result.rows[0] || null;
}

async function logMessage({ connectCardId, accountId, channel, messageType, stepNumber, recipient, status, providerMsgId, errorText }) {
  await pool.query(
    `INSERT INTO message_log
       (connect_card_id, account_id, channel, message_type, step_number, recipient, status, provider_msg_id, error_text)
     VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9)`,
    [connectCardId, accountId, channel, messageType, stepNumber || null, recipient, status, providerMsgId || null, errorText || null]
  );
}

async function sendSms({ to, body }) {
  if (!twilioClient) throw new Error("Twilio is not configured (missing TWILIO_ACCOUNT_SID or TWILIO_AUTH_TOKEN)");
  const message = await twilioClient.messages.create({
    body,
    from: process.env.TWILIO_PHONE_NUMBER,
    to,
  });
  return message.sid;
}

async function sendEmail({ to, subject, body }) {
  if (!postmarkClient) throw new Error("Postmark is not configured (missing POSTMARK_API_TOKEN)");
  const result = await postmarkClient.sendEmail({
    From: process.env.POSTMARK_FROM_EMAIL,
    To: to,
    Subject: subject,
    TextBody: body,
  });
  return result.MessageID;
}

/**
 * Send a welcome message to a visitor after connect card submission.
 * - Phone present  → SMS only
 * - Email only     → email only
 * - Neither        → no message sent
 * - attendee_type = 'member' → no message sent
 */
async function sendWelcomeMessage({ connectCardId, accountId, firstName, churchName, phone, email, attendeeType }) {
  // Members never receive a welcome message
  if (attendeeType === "member") return { skipped: true, reason: "member" };

  const hasPhone = Boolean(phone && phone.trim());
  const hasEmail = Boolean(email && email.trim());

  if (!hasPhone && !hasEmail) return { skipped: true, reason: "no_contact_info" };

  const channel = hasPhone ? "sms" : "email";
  const recipient = hasPhone ? phone.trim() : email.trim();

  const unsubscribeUrl = `${process.env.APP_BASE_URL || "https://connectcards.live"}/unsubscribe/${connectCardId}`;
  const vars = { first_name: firstName, church_name: churchName, unsubscribe_url: unsubscribeUrl };

  const template = await getWelcomeMessage(accountId, channel);
  if (!template) {
    console.warn(`[messaging] No welcome message template found for channel=${channel} accountId=${accountId}`);
    return { skipped: true, reason: "no_template" };
  }

  const body = interpolate(template.body, vars);
  const subject = template.subject ? interpolate(template.subject, vars) : null;

  let providerMsgId = null;
  let status = "sent";
  let errorText = null;

  try {
    if (channel === "sms") {
      providerMsgId = await sendSms({ to: recipient, body });
    } else {
      providerMsgId = await sendEmail({ to: recipient, subject, body });
    }
    console.log(`[messaging] Welcome ${channel} sent to ${recipient} (card=${connectCardId})`);
  } catch (err) {
    status = "failed";
    errorText = err.message;
    console.error(`[messaging] Failed to send welcome ${channel} to ${recipient}:`, err.message);
  }

  await logMessage({
    connectCardId,
    accountId,
    channel,
    messageType: "welcome",
    stepNumber: null,
    recipient,
    status,
    providerMsgId,
    errorText,
  });

  return { channel, recipient, status, providerMsgId };
}

module.exports = {
  sendWelcomeMessage,
  // Internal helpers exported for use by followUpScheduler
  _sendSms: sendSms,
  _sendEmail: sendEmail,
  _logMessage: logMessage,
  _interpolate: interpolate,
};