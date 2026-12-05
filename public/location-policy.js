'use strict';

// Save-policy grid, used by the browser check-in loop and local server.
// The map draws quarters of these cells and skips empty quarters.
(() => {
  const CELL_DEGREES = 0.00125;
  const SAME_CELL_SAVE_MS = 60 * 60 * 1000;

  function gridCell(latitude, longitude) {
    const south = Math.floor(latitude / CELL_DEGREES) * CELL_DEGREES;
    const west = Math.floor(longitude / CELL_DEGREES) * CELL_DEGREES;
    return {
      south, west,
      north: south + CELL_DEGREES,
      east: west + CELL_DEGREES,
      key: `${south.toFixed(5)},${west.toFixed(5)}`,
    };
  }

  function shouldSaveAutomatic(current, previous, now = Date.now()) {
    if (!previous || !Number.isFinite(previous.latitude) || !Number.isFinite(previous.longitude)) return true;
    const savedAt = new Date(previous.savedAt).getTime();
    if (!Number.isFinite(savedAt)) return true;
    const cell = gridCell(current.latitude, current.longitude);
    const previousCell = gridCell(previous.latitude, previous.longitude);
    return cell.south !== previousCell.south || cell.west !== previousCell.west
      || now - savedAt >= SAME_CELL_SAVE_MS;
  }

  // Same-cell mode waits an hour, or the chosen interval when that is longer.
  // Leaving the saved cell ends that hold. The interval is then measured from
  // the last saved check-in, not from a same-cell skip.
  function checkDelay(now, interval, lastCheckedAt, lastSavedAt, leftPreviousCell = false) {
    if (leftPreviousCell) {
      if (!Number.isFinite(lastSavedAt)) return 0;
      return Math.max(0, interval - (now - lastSavedAt));
    }
    const gap = Math.max(interval, SAME_CELL_SAVE_MS);
    if (Number.isFinite(lastSavedAt)) return Math.max(0, gap - (now - lastSavedAt));
    if (!Number.isFinite(lastCheckedAt)) return 0;
    return Math.max(0, interval - (now - lastCheckedAt));
  }

  const policy = { CELL_DEGREES, SAME_CELL_SAVE_MS, gridCell, shouldSaveAutomatic, checkDelay };
  if (typeof module !== 'undefined' && module.exports) module.exports = policy;
  else globalThis.LocationCheckIns = policy;
})();
