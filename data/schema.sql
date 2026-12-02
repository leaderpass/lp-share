-- LP Link Hub — client-app DB (owns a projection of LPOS hub data).
-- LPOS is the source of truth and pushes rows here via POST /api/ingest on save.
-- This app never writes hub structure itself; it only reads (plus optional view_events).

PRAGMA journal_mode = WAL;

-- Finished videos, mirrored from LPOS assets. Only fields this app needs to play them.
CREATE TABLE IF NOT EXISTS assets (
  id             TEXT PRIMARY KEY,          -- LPOS assetId
  lpos_name      TEXT NOT NULL,             -- internal name (reference only; clients see hub_items.client_title)
  cf_stream_uid  TEXT NOT NULL,             -- Cloudflare Stream UID (what actually plays)
  duration_s     INTEGER NOT NULL DEFAULT 0,
  thumbnail_url  TEXT,                      -- Cloudflare frame thumbnail (per-video); null falls back to a gradient
  updated_at     TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Standalone containers. NOT derived from a client.
CREATE TABLE IF NOT EXISTS hubs (
  id           TEXT PRIMARY KEY,
  name         TEXT NOT NULL,
  owner_label  TEXT NOT NULL,               -- cosmetic: a client, a person, or "LeaderPass"
  owner_type   TEXT NOT NULL CHECK (owner_type IN ('client','person','leaderpass')),
  updated_at   TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Who can log in. Independent of owner and of contents.
CREATE TABLE IF NOT EXISTS hub_access_emails (
  hub_id  TEXT NOT NULL REFERENCES hubs(id) ON DELETE CASCADE,
  email   TEXT NOT NULL,                     -- store lowercased
  PRIMARY KEY (hub_id, email)
);
CREATE INDEX IF NOT EXISTS idx_access_email ON hub_access_emails(email);

-- Membership: an asset placed in a hub. client_title + share_token live HERE
-- (the same asset in two hubs can have a different title and a different link).
CREATE TABLE IF NOT EXISTS hub_items (
  hub_id        TEXT NOT NULL REFERENCES hubs(id) ON DELETE CASCADE,
  asset_id      TEXT NOT NULL REFERENCES assets(id),
  client_title  TEXT NOT NULL,
  share_token   TEXT NOT NULL UNIQUE,        -- public link: /v/{share_token}
  sort_order    INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (hub_id, asset_id)
);
CREATE INDEX IF NOT EXISTS idx_items_token ON hub_items(share_token);

-- Optional, future: per-link view analytics (no schema change needed to turn on).
CREATE TABLE IF NOT EXISTS view_events (
  id           INTEGER PRIMARY KEY AUTOINCREMENT,
  share_token  TEXT NOT NULL,
  viewed_at    TEXT NOT NULL DEFAULT (datetime('now')),
  referrer     TEXT
);

-- ═══════════════════════════════════════════════════════════════════════════
-- LP Share (see ../docs/share-app-spec.md §7). The Link Hub tables above stay
-- until cutover so the live app keeps working; they're dropped afterwards.
-- ═══════════════════════════════════════════════════════════════════════════

-- A share, as pushed by LPOS (full replace per share).
CREATE TABLE IF NOT EXISTS shares (
  id             TEXT PRIMARY KEY,           -- LPOS share id
  token          TEXT NOT NULL UNIQUE,       -- /s/{token}
  name           TEXT NOT NULL,
  audience       TEXT NOT NULL CHECK (audience IN ('link','email','staff')),
  caps           TEXT NOT NULL,              -- json ShareCaps
  revoked        INTEGER NOT NULL DEFAULT 0,
  legacy_hub_id  TEXT,                       -- converted Link Hub → /h/{id} redirects here
  updated_at     TEXT NOT NULL DEFAULT (datetime('now'))
);
CREATE INDEX IF NOT EXISTS idx_shares_legacy ON shares(legacy_hub_id);

CREATE TABLE IF NOT EXISTS share_emails (
  share_id  TEXT NOT NULL REFERENCES shares(id) ON DELETE CASCADE,
  email     TEXT NOT NULL,                   -- lowercased
  PRIMARY KEY (share_id, email)
);
CREATE INDEX IF NOT EXISTS idx_share_emails_email ON share_emails(email);

-- The videos in a share, fully resolved by LPOS (title, stream, downloads, transcript).
CREATE TABLE IF NOT EXISTS share_items (
  share_id       TEXT NOT NULL REFERENCES shares(id) ON DELETE CASCADE,
  asset_id       TEXT NOT NULL,
  video_token    TEXT NOT NULL UNIQUE,       -- /v/{video_token}
  position       INTEGER NOT NULL DEFAULT 0,
  title          TEXT NOT NULL,
  lpos_name      TEXT NOT NULL,
  section        TEXT,
  duration_s     REAL,
  hls_url        TEXT,
  thumbnail_url  TEXT,
  download       TEXT,                       -- json, null while Download is off
  transcript     TEXT,                       -- json cues, null while Transcript is off
  media_kind     TEXT NOT NULL DEFAULT 'video', -- 'video' | 'audio'
  audio_key      TEXT,                       -- audio: R2 key of the original the player streams
  PRIMARY KEY (share_id, asset_id)
);
CREATE INDEX IF NOT EXISTS idx_share_items_token ON share_items(video_token);

-- Comments. A thread belongs to the share it was started in (share_id), so two
-- clients shown the same video never see each other's comments. LPOS is the
-- source of truth: rows with lpos_id came from (or were acknowledged by) LPOS;
-- rows without one were made here and are waiting for LPOS to pull them.
CREATE TABLE IF NOT EXISTS comments (
  id           TEXT PRIMARY KEY,             -- this app's id
  share_id     TEXT NOT NULL,
  asset_id     TEXT NOT NULL,
  lpos_id      TEXT UNIQUE,
  parent_id    TEXT,                         -- this app's id of the thread root (null = top-level)
  author_name  TEXT NOT NULL,
  author_kind  TEXT NOT NULL CHECK (author_kind IN ('guest','email','staff','frameio')),
  guest_id     TEXT,
  email        TEXT,
  staff_uid    TEXT,
  text         TEXT NOT NULL,
  timestamp_s  REAL,
  duration_s   REAL,
  completed    INTEGER NOT NULL DEFAULT 0,
  internal     INTEGER NOT NULL DEFAULT 0,
  origin       TEXT NOT NULL CHECK (origin IN ('share','lpos')),
  created_at   TEXT NOT NULL,
  updated_at   TEXT NOT NULL,
  deleted_at   TEXT
);
CREATE INDEX IF NOT EXISTS idx_comments_thread ON comments(share_id, asset_id, created_at);

-- Changes made here, for LPOS to pull (GET /api/lpos/changes?since=seq).
CREATE TABLE IF NOT EXISTS comment_events (
  seq         INTEGER PRIMARY KEY AUTOINCREMENT,
  comment_id  TEXT NOT NULL,
  kind        TEXT NOT NULL CHECK (kind IN ('create','edit','delete','complete','uncomplete')),
  created_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Staff tickets already used (single use). Pruned after a day.
CREATE TABLE IF NOT EXISTS staff_tickets_used (
  jti      TEXT PRIMARY KEY,
  used_at  TEXT NOT NULL DEFAULT (datetime('now'))
);

-- Share activity for LPOS's Analytics panel and bell (see lib/activity.ts).
-- Staff are never recorded. viewer_kind: 'email' = signed in with an email
-- (viewer_id = the email); 'visitor' = anyone else, one per browser
-- (viewer_id = the share_guest cookie). Repeat events from the same viewer
-- within 30 min are folded into one, so 'open' rows read as visits.
CREATE TABLE IF NOT EXISTS share_activity (
  seq          INTEGER PRIMARY KEY AUTOINCREMENT,
  share_id     TEXT NOT NULL,
  kind         TEXT NOT NULL CHECK (kind IN ('open','video_open','download')),
  asset_id     TEXT,                         -- video_open / download
  file_kind    TEXT,                         -- download: original | web | srt | vtt | txt
  viewer_kind  TEXT NOT NULL CHECK (viewer_kind IN ('visitor','email')),
  viewer_id    TEXT NOT NULL,
  name         TEXT,                         -- the name they typed, when known
  first_visit  INTEGER NOT NULL DEFAULT 0,   -- 1 = this viewer's first open of this share
  created_at   TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_activity_share ON share_activity(share_id, seq);
CREATE INDEX IF NOT EXISTS idx_activity_viewer ON share_activity(share_id, viewer_id, kind);

-- Client Upload Links (spec §12). upload_links is a projection LPOS pushes
-- (full replace per link). uploads are made here: a row is created when a
-- browser starts a multipart upload and completed_at is set once R2 has the
-- whole file. lpos_status is the client-facing status LPOS last pushed
-- (received / added / gone; null = LPOS hasn't seen it yet).
CREATE TABLE IF NOT EXISTS upload_links (
  id            TEXT PRIMARY KEY,
  token         TEXT NOT NULL UNIQUE,
  active        INTEGER NOT NULL DEFAULT 1,
  project_name  TEXT NOT NULL DEFAULT '',
  client_name   TEXT NOT NULL DEFAULT '',
  welcome_name  TEXT,
  updated_at    TEXT NOT NULL DEFAULT (datetime('now'))
);

CREATE TABLE IF NOT EXISTS uploads (
  id             TEXT PRIMARY KEY,
  link_id        TEXT NOT NULL,
  key            TEXT NOT NULL,
  multipart_id   TEXT NOT NULL,
  file_name      TEXT NOT NULL,
  size           INTEGER NOT NULL,
  mime           TEXT NOT NULL,
  part_size      INTEGER NOT NULL,
  uploader_name  TEXT NOT NULL,
  guest_id       TEXT,
  lpos_status    TEXT,
  created_at     TEXT NOT NULL,
  completed_at   TEXT,
  removed_at     TEXT,
  file_gone      INTEGER NOT NULL DEFAULT 0   -- LPOS deleted the stored file (retention): no download
);
CREATE INDEX IF NOT EXISTS idx_uploads_link ON uploads(link_id, created_at);

-- Team files on a link (spec §12.6): files the team put there for the client
-- to download. LPOS's projection (full replace per link push); offered until
-- expires_at.
CREATE TABLE IF NOT EXISTS upload_team_files (
  id          TEXT PRIMARY KEY,
  link_id     TEXT NOT NULL,
  key         TEXT NOT NULL,
  file_name   TEXT NOT NULL,
  size        INTEGER NOT NULL,
  mime        TEXT NOT NULL,
  added_at    TEXT NOT NULL,
  expires_at  TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_upload_team_files_link ON upload_team_files(link_id);

-- Which browser (share_guest) has downloaded which team file: drives "New".
CREATE TABLE IF NOT EXISTS upload_file_seen (
  file_id   TEXT NOT NULL,
  guest_id  TEXT NOT NULL,
  seen_at   TEXT NOT NULL,
  PRIMARY KEY (file_id, guest_id)
);

-- Team-file downloads for LPOS to pull (GET /api/lpos/downloads/changes?since=seq).
CREATE TABLE IF NOT EXISTS download_events (
  seq         INTEGER PRIMARY KEY AUTOINCREMENT,
  link_id     TEXT NOT NULL,
  file_id     TEXT NOT NULL,
  name        TEXT NOT NULL,
  guest_id    TEXT,
  created_at  TEXT NOT NULL
);

-- Upload changes for LPOS to pull (GET /api/lpos/uploads/changes?since=seq).
CREATE TABLE IF NOT EXISTS upload_events (
  seq         INTEGER PRIMARY KEY AUTOINCREMENT,
  upload_id   TEXT NOT NULL,
  kind        TEXT NOT NULL CHECK (kind IN ('uploaded','removed')),
  created_at  TEXT NOT NULL
);
