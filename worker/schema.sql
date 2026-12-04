-- Launch-alert signups. One row per email; source says which form it came from.
CREATE TABLE IF NOT EXISTS waitlist (
  email      TEXT PRIMARY KEY,
  source     TEXT,
  created_at TEXT NOT NULL DEFAULT (datetime('now'))
);
