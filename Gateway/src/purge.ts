import { IDLE_SECONDS, PURGE_COUNTERS_PER_BATCH, PURGE_COUNTERS_PER_RUN, PURGE_DEVICES_PER_RUN, utcDay } from "./limits";

export interface PurgeResult {
  devices: number;
  counters: number;
  /** Ended counters may be left: the run stopped at the most it deletes. */
  more: boolean;
}

/**
 * The daily clean-up. It deletes devices whose token Apple no longer accepts (`dead`),
 * devices that were not registered, updated or pushed to for 180 days (a phone that
 * uninstalled the app without unregistering, a registration nobody ever used), all with
 * their secrets, and counters whose window has ended.
 *
 * "Pushed to" is the day on the device's row that every push writes with its count. The day
 * of the device's last management write is beside it, so pairing a helper also counts as use.
 *
 * Counters go first, in batches until none that has ended is left: PRIVACY.md promises them
 * gone within a day. Both parts are bounded, so one run can't spend the day's budget for rows
 * written on a backlog. The bound on counters is above what one day can make, so only a
 * backlog from failed runs meets it, and the next runs take the rest.
 */
export async function purge(db: D1Database, now: number): Promise<PurgeResult> {
  let counters = 0;
  let more = true;
  while (more && counters < PURGE_COUNTERS_PER_RUN) {
    const batch = Math.min(PURGE_COUNTERS_PER_BATCH, PURGE_COUNTERS_PER_RUN - counters);
    const { meta } = await db
      .prepare("DELETE FROM counters WHERE key IN (SELECT key FROM counters WHERE expires_at <= ?1 LIMIT ?2)")
      .bind(now, batch)
      .run();
    counters += meta.changes;
    more = meta.changes === batch;
  }

  const cutoff = now - IDLE_SECONDS;
  const devices = await db
    .prepare(
      `DELETE FROM devices WHERE device_id IN (
         SELECT device_id FROM devices
         WHERE dead <> 0 OR (updated_at < ?1 AND push_day < ?2 AND manage_day < ?2)
         LIMIT ?3)
       RETURNING device_id`,
    )
    .bind(cutoff, utcDay(cutoff), PURGE_DEVICES_PER_RUN)
    .all();
  // The returned rows are counted, not `changes`, which also counts the secrets the foreign
  // key deleted with each device.
  return { devices: devices.results.length, counters, more };
}
