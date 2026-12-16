const envName = (process.env.NODE_ENV || 'development').toLowerCase();
const isRailway = Boolean(process.env.RAILWAY_ENVIRONMENT || process.env.RAILWAY_PROJECT_ID || process.env.RAILWAY_SERVICE_ID);

if (!isRailway) {
  require('dotenv').config({ path: `.env.${envName}` });
  console.log(`[boot-worker] Loading worker (env=${envName}) from .env.${envName}`);
} else {
  console.log(`[boot-worker] Loading worker (env=${envName}) from Railway variables`);
}

process.on('uncaughtException', (err) => {
  console.error('[fatal-worker] uncaughtException:', err);
});

process.on('unhandledRejection', (reason) => {
  console.error('[fatal-worker] unhandledRejection:', reason);
});

const { startFollowUpScheduler, processDueFollowUps } = require('./services/followUpScheduler');

const schedulerEnabled = (process.env.FOLLOWUP_SCHEDULER_ENABLED || 'true').toLowerCase() === 'true';

if (!schedulerEnabled) {
  console.log('[followup-cron] FOLLOWUP_SCHEDULER_ENABLED is false. Worker exiting.');
  process.exit(0);
}

console.log('[boot-worker] Starting follow-up scheduler worker...');

const runOnBoot = (process.env.FOLLOWUP_RUN_ON_BOOT || 'true').toLowerCase() === 'true';
if (runOnBoot) {
  processDueFollowUps().catch((err) => {
    console.error('[followup-cron] Initial run failed:', err);
  });
}

startFollowUpScheduler();
