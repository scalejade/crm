-- ═════════════════════════════════════════════════════════════════════════════
-- 004 · Outreach readiness (incremental upgrade)
--
-- Run after 003-cold-follow-ups.sql. A clean install only needs setup.sql, which contains the same
-- statements; tests/schema.test.mjs checks that both paths end in the same schema.
--
-- Additive and safe to re-run, in one transaction. It adds seven tables, twelve nullable columns, the
-- triggers that check them, and updates two functions. No existing record is changed.
--
-- What is different the moment it has run: unsolicited email no longer leaves through the ordinary
-- mailbox, and the outreach route is off. Answers to buyers and running business go on as before.
-- Re-running 001, 002 or 003 afterwards restores their older functions: run this file again after them.
-- Order, dry run and rollback: docs/rollout-2027.md.
-- ═════════════════════════════════════════════════════════════════════════════
BEGIN;

-- ─────────────────────────────────────────
-- Existing function, updated
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.on_approval_change()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE v_deal UUID; v_lead UUID;
BEGIN
  IF NEW.draft_id IS NOT NULL THEN
    SELECT deal_id, lead_id INTO v_deal, v_lead FROM crm.sales_drafts WHERE id = NEW.draft_id;
  ELSE
    SELECT deal_id INTO v_deal FROM crm.proposals WHERE id = NEW.proposal_id;
  END IF;
  PERFORM crm.emit(CASE WHEN TG_OP = 'INSERT' THEN 'approval.requested' ELSE 'approval.decided' END,
                   v_deal, v_lead, NULL,
                   jsonb_build_object('approval_id', NEW.id, 'draft_id', NEW.draft_id, 'proposal_id', NEW.proposal_id,
                                      'revision', NEW.revision, 'status', NEW.status, 'decided_by', NEW.decided_by,
                                      -- What the approver wants changed, so nobody has to ask again.
                                      'comment', left(NEW.comment, 2000)),
                   NULL);
  RETURN NEW;
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 10 · Outreach readiness (sending stays off until the approver launches it)
--
--   10.1 Routes, evidence, markets, contact sources, switches
--   10.2 What kind of email this is: prospecting or correspondence
--   10.3 Readiness: what is missing for each stage
--   10.4 The gate on approvals and sends
--   10.5 Operations used by /api/v1/outreach
--   10.6 The legacy bulk mailer
--   10.7 The review queue, first drafts, the weekly numbers
--   10.8 Access
--
-- A route is one way out: a provider, a mailbox and the addresses allowed on it. Unsolicited email
-- may only use a prospecting route. No route ever replaces another. Nothing here is configured or
-- marked as checked by this script, and no test result switches anything on.
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────
-- 10.1 · Records
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.outreach_routes (
  key             TEXT PRIMARY KEY CHECK (key ~ '^[a-z][a-z0-9_-]{1,30}$'),
  purpose         TEXT NOT NULL CHECK (purpose IN ('correspondence', 'prospecting')),
  provider        TEXT,
  mailbox         TEXT CHECK (mailbox = lower(mailbox)),          -- where answers arrive and are read
  -- off: nothing. controlled_test: only to our own test inboxes. live: real prospects.
  mode            TEXT NOT NULL DEFAULT 'off' CHECK (mode IN ('off', 'controlled_test', 'live')),
  test_recipients TEXT[] NOT NULL DEFAULT '{}',
  daily_limit     INTEGER NOT NULL DEFAULT 10 CHECK (daily_limit BETWEEN 1 AND 500),
  min_gap_minutes INTEGER NOT NULL DEFAULT 10 CHECK (min_gap_minutes BETWEEN 0 AND 240),
  approval_days   INTEGER NOT NULL DEFAULT 7 CHECK (approval_days BETWEEN 1 AND 30),
  paused_at       TIMESTAMPTZ,
  paused_by       TEXT,
  pause_reason    TEXT,
  launched_by     TEXT,
  launched_at     TIMESTAMPTZ,
  version         INTEGER NOT NULL DEFAULT 1,                      -- changes with provider, mailbox or addresses
  updated_by      TEXT,
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  -- Hostinger's mailbox is for correspondence. Its terms do not cover unsolicited email.
  CONSTRAINT outreach_routes_no_hostinger CHECK (purpose <> 'prospecting' OR coalesce(provider, '') !~* 'hostinger')
);
INSERT INTO crm.outreach_routes (key, purpose, mode) VALUES ('correspondence', 'correspondence', 'live'), ('outreach', 'prospecting', 'off')
ON CONFLICT DO NOTHING;

CREATE TABLE IF NOT EXISTS crm.outreach_senders (
  address   TEXT PRIMARY KEY CHECK (address = lower(address) AND address ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$'),
  route_key TEXT NOT NULL REFERENCES crm.outreach_routes(key) ON DELETE CASCADE,
  owner     TEXT NOT NULL REFERENCES crm.team_members(key),
  reply_to  TEXT NOT NULL CHECK (reply_to = lower(reply_to) AND reply_to ~ '^[^\s@]+@[^\s@]+\.[^\s@]+$'),
  UNIQUE (route_key, owner)
);

-- What a person looked up, with where and when. Evidence belongs to one version of the route and expires.
CREATE TABLE IF NOT EXISTS crm.outreach_checks (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  route_key     TEXT NOT NULL REFERENCES crm.outreach_routes(key) ON DELETE CASCADE,
  route_version INTEGER NOT NULL,
  key           TEXT NOT NULL CHECK (key IN ('provider_terms', 'sender_identity', 'spf', 'dkim', 'dmarc', 'auth_received',
                                             'reply_test', 'bounce_test', 'optout_test', 'lark_approval')),
  status        TEXT NOT NULL CHECK (status IN ('pass', 'fail')),
  basis         TEXT NOT NULL CHECK (basis IN ('document', 'dns', 'received_message', 'observed', 'simulated')),
  evidence      TEXT NOT NULL CHECK (length(trim(evidence)) >= 10),
  source_url    TEXT CHECK (source_url ~ '^https?://'),
  checked_at    TIMESTAMPTZ NOT NULL,
  expires_at    TIMESTAMPTZ NOT NULL,
  recorded_by   TEXT NOT NULL REFERENCES crm.team_members(key),
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS outreach_checks_latest_idx ON crm.outreach_checks (route_key, key, checked_at DESC, created_at DESC);

-- What the agent service last saw in each mailbox. Counts and codes only.
CREATE TABLE IF NOT EXISTS crm.outreach_health (
  route_key       TEXT PRIMARY KEY REFERENCES crm.outreach_routes(key) ON DELETE CASCADE,
  last_ok_at      TIMESTAMPTZ,                             -- the inbox was read to its end
  last_error_at   TIMESTAMPTZ,
  error_code      TEXT CHECK (length(error_code) <= 60),
  unsettled       INTEGER NOT NULL DEFAULT 0,              -- sends without a recorded outcome
  oldest_unprocessed_at TIMESTAMPTZ,
  reported_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- The rules of a country as somebody reviewed them. No row, or no review, means nobody is written to.
CREATE TABLE IF NOT EXISTS crm.outreach_markets (
  country             TEXT PRIMARY KEY CHECK (country ~ '^[A-Z]{2}$'),
  status              TEXT NOT NULL DEFAULT 'unreviewed' CHECK (status IN ('unreviewed', 'allowed', 'blocked')),
  requires_permission BOOLEAN NOT NULL DEFAULT true,       -- write only to people with recorded permission
  conditions          TEXT,                                -- what the reviewer concluded
  sources             TEXT[] NOT NULL DEFAULT '{}',
  reviewed_by         TEXT REFERENCES crm.team_members(key),
  reviewed_at         TIMESTAMPTZ,
  expires_at          TIMESTAMPTZ,
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (status = 'unreviewed' OR (reviewed_by IS NOT NULL AND reviewed_at IS NOT NULL AND conditions IS NOT NULL)),
  CHECK (status <> 'allowed' OR (expires_at IS NOT NULL AND cardinality(sources) > 0))
);
INSERT INTO crm.outreach_markets (country, sources) VALUES
  ('ID', '{https://peraturan.bpk.go.id/Details/229798/uu-no-27-tahun-2022}'),
  ('SG', '{https://sso.agc.gov.sg/Act/SCA2007,https://www.pdpc.gov.sg}'),
  ('MY', '{https://www.pdp.gov.my,https://www.mcmc.gov.my}')
ON CONFLICT DO NOTHING;

-- Where an address came from. A public address is a source, not a permission.
CREATE TABLE IF NOT EXISTS crm.outreach_contacts (
  contact_id  UUID PRIMARY KEY,                            -- no foreign key: merges delete rows
  address     TEXT NOT NULL CHECK (address = lower(address)),
  basis       TEXT NOT NULL CHECK (basis IN ('published_business', 'permission', 'introduced')),
  source_url  TEXT CHECK (source_url ~ '^https?://'),
  permission  TEXT,                                        -- who agreed to what, and where that is recorded
  verified_at TIMESTAMPTZ NOT NULL,
  recorded_by TEXT NOT NULL REFERENCES crm.team_members(key),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (basis <> 'published_business' OR source_url IS NOT NULL),
  CHECK (basis <> 'permission' OR length(trim(permission)) >= 10)
);

CREATE TABLE IF NOT EXISTS crm.outreach_control (
  id                BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),
  paused_at         TIMESTAMPTZ,                           -- every automated email, whatever its route
  paused_by         TEXT,
  pause_reason      TEXT,
  draft_preparation BOOLEAN NOT NULL DEFAULT false,        -- first drafts for qualified leads without being asked
  drafts_per_day    INTEGER NOT NULL DEFAULT 3 CHECK (drafts_per_day BETWEEN 1 AND 10),
  max_waiting       INTEGER NOT NULL DEFAULT 9 CHECK (max_waiting BETWEEN 1 AND 30),
  -- A plan to look at. Saving it creates no profile, no run and no objective.
  pilot_plan        JSONB NOT NULL DEFAULT '[
    {"label": "Indonesian system integrators", "segment": "integrator_id", "countries": ["ID"], "per_week": 5},
    {"label": "Singapore and Malaysia engineering partners", "segment": "agency_overseas", "countries": ["SG", "MY"], "per_week": 3},
    {"label": "Indonesian distributors", "segment": "startup_sme", "countries": ["ID"], "per_week": 5},
    {"label": "Indonesian payment companies", "segment": "bank_fintech", "countries": ["ID"], "per_week": 2}]',
  version           INTEGER NOT NULL DEFAULT 1,
  updated_by        TEXT,
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now()
);
INSERT INTO crm.outreach_control (id) VALUES (true) ON CONFLICT DO NOTHING;

-- What the approver saw is what gets approved: the route, both addresses and the kind of email.
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS purpose       TEXT;
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS send_route    TEXT;
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS route_version INTEGER;
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS send_from     TEXT;
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS reply_to      TEXT;
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS send_to       TEXT[];
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS purpose    TEXT;
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS route_key  TEXT;
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS route_mode TEXT;
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS gate_at    TIMESTAMPTZ;
CREATE INDEX IF NOT EXISTS draft_send_attempts_route_idx ON crm.draft_send_attempts (route_key, gate_at);
-- An admin's statement that this is not a first approach, when the records don't show it.
ALTER TABLE crm.sales_drafts ADD COLUMN IF NOT EXISTS contact_basis    TEXT;
ALTER TABLE crm.sales_drafts ADD COLUMN IF NOT EXISTS contact_basis_by TEXT REFERENCES crm.team_members(key);

-- ─────────────────────────────────────────
-- 10.2 · Prospecting or correspondence
-- ─────────────────────────────────────────
-- Has this person really been in touch, or is there running business with them? A message counts when a
-- person logged it or it carries the id of a received message; an agent's bare note does not.
CREATE OR REPLACE FUNCTION crm.outreach_known(p_people UUID[], p_lead UUID, p_deal UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT EXISTS (
      SELECT 1 FROM crm.activities a LEFT JOIN crm.team_members m ON m.key = a.actor
       WHERE a.visibility = 'delivered' AND (a.kind = 'meeting' OR a.direction = 'inbound')
         AND coalesce(a.buyer_signal, '') NOT IN ('opt_out', 'rejection')
         AND (m.kind = 'human' OR nullif(a.provider_message_id, '') IS NOT NULL)
         AND (a.contact_id = ANY (p_people) OR a.lead_id = p_lead OR a.deal_id = p_deal))
    OR EXISTS (
      SELECT 1 FROM crm.leads l WHERE (l.id = p_lead OR l.contact_id = ANY (p_people))
         AND l.source_type IN ('inbound', 'referral', 'forwarded_brief')
         -- Found by a search, or written by the prospecting agent: its label proves nothing.
         AND l.prospecting_run_id IS NULL AND l.tool_run_id IS NULL AND l.agent_objective_ref IS NULL
         AND NOT EXISTS (SELECT 1 FROM crm.audit_log g WHERE g.entity = 'lead' AND g.entity_id = l.id::TEXT AND g.action = 'create' AND g.actor = 'raka'))
    OR EXISTS (
      SELECT 1 FROM crm.deals d WHERE (d.id = p_deal OR d.contact_id = ANY (p_people))
         AND d.stage IN ('Discovery', 'Solution review', 'Proposal sent', 'Negotiation', 'Won'));
$$;

CREATE OR REPLACE FUNCTION crm.outreach_purpose(p_draft UUID, p_revision INTEGER)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  r crm.sales_draft_revisions%ROWTYPE;
  v_lead UUID;
  v_deal UUID;
  rec JSONB;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft;
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = p_draft AND revision = p_revision;
  IF d.cold_thread_id IS NOT NULL THEN RETURN 'prospecting'; END IF;
  IF d.contact_basis IS NOT NULL THEN RETURN 'correspondence'; END IF;
  v_lead := crm.resolve_lead(coalesce(d.lead_id, (SELECT lead_id FROM crm.deals WHERE id = d.deal_id)));
  v_deal := coalesce(d.deal_id, (SELECT deal_id FROM crm.leads WHERE id = v_lead));
  IF crm.outreach_known('{}', v_lead, v_deal) THEN RETURN 'correspondence'; END IF;
  -- Otherwise every recipient has to be somebody we know. Nothing on record means unsolicited.
  FOR rec IN SELECT * FROM jsonb_array_elements(r.recipients) LOOP
    IF NOT crm.outreach_known(coalesce(crm.cold_people(nullif(rec->>'contact_id', '')::UUID, rec->>'address'), '{}'), NULL, NULL) THEN
      RETURN 'prospecting';
    END IF;
  END LOOP;
  RETURN 'correspondence';
END;
$$;

-- ─────────────────────────────────────────
-- 10.3 · Readiness
-- ─────────────────────────────────────────
-- Why one piece of evidence does not count (NULL = it does).
CREATE OR REPLACE FUNCTION crm.outreach_check_problem(p_route TEXT, p_key TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE
    WHEN c.id IS NULL THEN 'nobody has checked this'
    WHEN c.route_version <> r.version THEN 'checked before the provider, mailbox or address changed'
    WHEN c.status = 'fail' THEN 'the last check failed'
    WHEN c.basis = 'simulated' THEN 'only simulated so far'
    WHEN p_key = 'auth_received' AND c.basis <> 'received_message' THEN 'needs a message that really arrived, not published DNS'
    WHEN c.expires_at <= crm.cold_now() THEN 'the evidence expired on ' || c.expires_at::DATE
  END
  FROM crm.outreach_routes r
  LEFT JOIN LATERAL (SELECT * FROM crm.outreach_checks x WHERE x.route_key = r.key AND x.key = p_key ORDER BY x.checked_at DESC, x.created_at DESC LIMIT 1) c ON true
  WHERE r.key = p_route;
$$;

-- Everything a prospecting route needs, per stage. `problem` NULL = in order.
CREATE OR REPLACE FUNCTION crm.outreach_requirements(p_route TEXT)
RETURNS TABLE (key TEXT, label TEXT, stage TEXT, owner TEXT, problem TEXT, fix TEXT) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  r crm.outreach_routes%ROWTYPE;
  h crm.outreach_health%ROWTYPE;
  v_who TEXT := (SELECT approver_key FROM crm.cold_settings);
  v_today DATE := crm.cold_now()::DATE;
BEGIN
  SELECT * INTO r FROM crm.outreach_routes x WHERE x.key = p_route;
  SELECT * INTO h FROM crm.outreach_health x WHERE x.route_key = p_route;
  RETURN QUERY SELECT * FROM (VALUES
    ('route', 'Approved route', 'local', 'admin',
      CASE WHEN r.provider IS NULL OR r.mailbox IS NULL THEN 'no provider or return mailbox is entered'
           WHEN NOT EXISTS (SELECT 1 FROM crm.outreach_senders s WHERE s.route_key = p_route AND s.owner = 'raka') THEN 'Raka has no sender address on this route' END,
      'Choose a provider, then enter its mailbox and the sender address'),
    ('approver', 'Verified approver', 'local', 'admin',
      CASE WHEN v_who IS NULL THEN 'no approver is chosen'
           WHEN NOT EXISTS (SELECT 1 FROM crm.team_members m WHERE m.key = v_who AND m.kind = 'human' AND m.can_approve AND m.active) THEN 'the approver is not an active admin'
           WHEN NOT EXISTS (SELECT 1 FROM crm.team_members m WHERE m.key = v_who AND m.auth_user_id IS NOT NULL) THEN 'the approver has no CRM login linked' END,
      'Settings → Cold email → Who approves cold emails'),
    ('cold_switch', 'Cold email switch', 'local', 'admin', CASE WHEN NOT crm.cold_enabled() THEN 'switched off' END, 'Settings → Cold email → Switch on'),
    ('sender_identity', 'Sender identity', 'controlled_test', 'admin', crm.outreach_check_problem(p_route, 'sender_identity'), 'Confirm with the provider that this address may send, under an honest name'),
    ('spf', 'SPF published', 'controlled_test', 'admin', crm.outreach_check_problem(p_route, 'spf'), 'Look up the TXT record of the sending domain'),
    ('dkim', 'DKIM published', 'controlled_test', 'admin', crm.outreach_check_problem(p_route, 'dkim'), 'Look up the selector the provider gives you'),
    ('dmarc', 'DMARC published', 'controlled_test', 'admin', crm.outreach_check_problem(p_route, 'dmarc'), 'Look up _dmarc on the sending domain'),
    ('inbox', 'Return mailbox is read', 'controlled_test', 'agent service',
      CASE WHEN h.last_ok_at IS NULL THEN 'the agent service has never read this mailbox'
           WHEN h.last_ok_at < crm.cold_now() - interval '15 minutes' THEN 'not read since ' || to_char(h.last_ok_at AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM-DD HH24:MI') || ' (Jakarta)' END,
      'Check the outreach mailbox settings of the agent service'),
    ('test_inboxes', 'Own test inboxes', 'controlled_test', 'admin', CASE WHEN cardinality(r.test_recipients) = 0 THEN 'none entered' END, 'Enter company-controlled Gmail and Outlook addresses'),
    ('provider_terms', 'Provider allows this use', 'live', 'admin', crm.outreach_check_problem(p_route, 'provider_terms'), 'Get the provider''s written answer about one-to-one unsolicited business email'),
    ('auth_received', 'SPF, DKIM and DMARC pass on a received message', 'live', 'admin', crm.outreach_check_problem(p_route, 'auth_received'), 'Read the headers of a controlled test message in Gmail and Outlook'),
    ('reply_test', 'A real answer reaches the CRM', 'live', 'admin', crm.outreach_check_problem(p_route, 'reply_test'), 'Answer a controlled test message'),
    ('bounce_test', 'A real bounce is noticed', 'live', 'admin', crm.outreach_check_problem(p_route, 'bounce_test'), 'Send a controlled test to an address of ours that does not exist'),
    ('optout_test', 'A real "no" blocks the person', 'live', 'admin', crm.outreach_check_problem(p_route, 'optout_test'), 'Answer a controlled test message with "no"'),
    ('lark_approval', 'Approval by the right person in Lark', 'live', 'admin', crm.outreach_check_problem(p_route, 'lark_approval'), 'Approve a controlled test in the private Lark chat'),
    ('market', 'A reviewed market with a calendar', 'live', 'admin',
      CASE WHEN NOT EXISTS (SELECT 1 FROM crm.outreach_markets m JOIN crm.cold_calendars c ON c.country = m.country WHERE m.status = 'allowed' AND m.expires_at > crm.cold_now()
             AND c.hold_reason IS NULL AND crm.cold_calendar_gap(m.country, v_today, v_today) IS NULL) THEN 'no country is both reviewed and covered by a working calendar' END,
      'Review a country under Settings → Cold email and enter its calendar')
  ) v(key, label, stage, owner, problem, fix);
END;
$$;

-- The first thing that keeps a route from a stage (NULL = nothing does).
CREATE OR REPLACE FUNCTION crm.outreach_missing(p_route TEXT, p_stage TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT lower(label) || ': ' || problem FROM crm.outreach_requirements(p_route)
   WHERE problem IS NOT NULL AND array_position(ARRAY['local', 'controlled_test', 'live'], stage) <= array_position(ARRAY['local', 'controlled_test', 'live'], p_stage)
     -- A launched route may lose its test inboxes; they are only for testing.
     AND NOT (key = 'test_inboxes' AND p_stage = 'live')
   ORDER BY array_position(ARRAY['local', 'controlled_test', 'live'], stage) LIMIT 1;
$$;

-- Why the rules of a country, or the source of an address, hold a real prospect (NULL = they don't).
CREATE OR REPLACE FUNCTION crm.outreach_contact_problem(p_contact UUID, p_country TEXT)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  m crm.outreach_markets%ROWTYPE;
  s crm.outreach_contacts%ROWTYPE;
  v_id UUID := crm.current_record('contact', p_contact);
  v_email TEXT := (SELECT normalized_email FROM crm.contacts WHERE id = v_id);
BEGIN
  SELECT * INTO m FROM crm.outreach_markets WHERE country = p_country;
  IF m.country IS NULL OR m.status = 'unreviewed' THEN RETURN 'nobody has reviewed the email rules of ' || coalesce(p_country, 'an unknown country'); END IF;
  IF m.status = 'blocked' THEN RETURN 'outreach to ' || p_country || ' is blocked: ' || m.conditions; END IF;
  IF m.expires_at <= crm.cold_now() THEN RETURN 'the review of the email rules of ' || p_country || ' expired on ' || m.expires_at::DATE; END IF;
  SELECT * INTO s FROM crm.outreach_contacts WHERE contact_id = v_id OR (address = v_email) ORDER BY (contact_id = v_id) DESC LIMIT 1;
  IF s.contact_id IS NULL OR s.address <> v_email THEN RETURN 'the source of this email address is not recorded'; END IF;
  IF s.verified_at < crm.cold_now() - interval '180 days' THEN RETURN 'the email address was last verified on ' || s.verified_at::DATE; END IF;
  IF m.requires_permission AND s.basis <> 'permission' THEN RETURN p_country || ' needs recorded permission, and this person has given none'; END IF;
  IF s.basis = 'published_business' AND split_part(v_email, '@', 2) ~ '^(gmail|googlemail|yahoo|ymail|hotmail|outlook|live|icloud|me|proton|protonmail|aol)\.' THEN
    RETURN 'this is a personal mailbox, not a business address';
  END IF;
  RETURN NULL;
END;
$$;

-- Text that must not reach the approver, let alone a buyer (NULL = nothing found).
CREATE OR REPLACE FUNCTION crm.outreach_copy_problem(p_draft UUID, r crm.sales_draft_revisions)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_text TEXT := coalesce(r.subject, '') || E'\n' || r.body;
  v_norm TEXT := regexp_replace(lower(r.body), '[^a-z]+', '', 'g');
  v_thread UUID := (SELECT cold_thread_id FROM crm.sales_drafts WHERE id = p_draft);
BEGIN
  IF nullif(trim(r.subject), '') IS NULL THEN RETURN 'the subject is empty'; END IF;
  IF v_text ~ '\{\{|\}\}|\$\{|<<|>>' OR v_text ~* '\[(your|their|the|first|last|full|company|name|nama|perusahaan|role|jabatan|insert|isi|signal|date|tanggal|link|project|proyek)\M[^\]]*\]'
     OR v_text ~* '\m(lorem ipsum|TODO|TBD|XXX)\M' THEN
    RETURN 'it still contains a placeholder';
  END IF;
  -- The offer to stop has to be in the text itself, in the language of the email.
  IF v_text !~* '(\munsubscribe\M|\mopt[ -]?out\M|reply[^.\n]{0,20}\m(no|stop)\M|\m(balas|jawab)[^.\n]{0,20}\m(tidak|stop|berhenti)\M|\mberhenti\M)' THEN
    RETURN 'it does not say how to stop further emails';
  END IF;
  IF length(v_norm) > 40 AND EXISTS (
       SELECT 1 FROM crm.sales_drafts d JOIN crm.sales_draft_revisions x ON x.draft_id = d.id
        WHERE d.cold_thread_id IS NOT NULL AND d.cold_thread_id IS DISTINCT FROM v_thread AND d.status NOT IN ('cancelled', 'rejected')
          AND x.revision = coalesce(d.sent_revision, d.current_revision) AND regexp_replace(lower(x.body), '[^a-z]+', '', 'g') = v_norm) THEN
    RETURN 'the same text was already written to somebody else';
  END IF;
  RETURN NULL;
END;
$$;

-- ─────────────────────────────────────────
-- 10.4 · The gate
-- Runs in the database, so an older worker, a changed label or a queued job cannot go around it.
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.outreach_route_of(p_purpose TEXT)
RETURNS crm.outreach_routes LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  -- The switched-on route of this purpose. Two would be a choice, and nothing here chooses.
  SELECT * FROM crm.outreach_routes WHERE purpose = p_purpose ORDER BY (mode <> 'off') DESC, (key IN ('outreach', 'correspondence')) DESC, key LIMIT 1;
$$;

CREATE OR REPLACE FUNCTION crm.outreach_guard_approval()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  v crm.sales_draft_revisions%ROWTYPE;
  r crm.outreach_routes%ROWTYPE;
  s crm.outreach_senders%ROWTYPE;
  v_purpose TEXT;
  why TEXT;
BEGIN
  IF NEW.draft_id IS NULL THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND (NEW.status = OLD.status OR NEW.status <> 'approved') THEN RETURN NEW; END IF;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id;
  SELECT * INTO v FROM crm.sales_draft_revisions WHERE draft_id = NEW.draft_id AND revision = NEW.revision;
  IF v.id IS NULL OR v.channel <> 'email' THEN RETURN NEW; END IF;
  v_purpose := crm.outreach_purpose(d.id, NEW.revision);
  r := crm.outreach_route_of(v_purpose);
  SELECT * INTO s FROM crm.outreach_senders WHERE route_key = r.key AND owner = d.owner;
  IF TG_OP = 'INSERT' THEN
    IF d.cold_thread_id IS NOT NULL THEN
      why := crm.outreach_copy_problem(d.id, v);
      IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot ask for approval: %', why USING ERRCODE = 'check_violation'; END IF;
    END IF;
    NEW.purpose := v_purpose; NEW.send_route := r.key; NEW.route_version := r.version;
    NEW.send_from := s.address; NEW.reply_to := s.reply_to; NEW.send_to := crm.draft_addresses(d.id, NEW.revision);
    RETURN NEW;
  END IF;
  IF d.cold_thread_id IS NOT NULL THEN
    IF r.mode = 'off' THEN why := 'the outreach route is switched off, so there is nothing to approve for sending yet';
    ELSIF s.address IS NULL THEN why := d.owner || ' has no address on the outreach route'; END IF;
  END IF;
  -- Requests from before this upgrade carry no route. An ordinary one gets it now; a cold one is asked again.
  IF why IS NULL AND NEW.send_route IS NULL AND d.cold_thread_id IS NULL THEN
    NEW.purpose := v_purpose; NEW.send_route := r.key; NEW.route_version := r.version;
    NEW.send_from := s.address; NEW.reply_to := s.reply_to; NEW.send_to := crm.draft_addresses(d.id, NEW.revision);
  ELSIF why IS NULL AND (NEW.send_route, NEW.route_version, NEW.send_from, NEW.reply_to) IS DISTINCT FROM (r.key, r.version, s.address, s.reply_to) THEN
    why := 'the sending address changed since this was put up for approval; ask for approval again';
  ELSIF why IS NULL AND NEW.send_to IS DISTINCT FROM crm.draft_addresses(d.id, NEW.revision) THEN
    why := 'the address of the recipient changed since this was put up for approval; ask for approval again';
  END IF;
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot approve: %', why USING ERRCODE = 'check_violation'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS approvals_outreach ON crm.approvals;
CREATE TRIGGER approvals_outreach BEFORE INSERT OR UPDATE OF status ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_guard_approval();

-- Why this automated email may not leave from this address (NULL = it may). Timing and pauses are separate.
CREATE OR REPLACE FUNCTION crm.outreach_send_reason(p_draft UUID, p_revision INTEGER, p_account TEXT)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  a crm.approvals%ROWTYPE;
  r crm.outreach_routes%ROWTYPE;
  s crm.outreach_senders%ROWTYPE;
  t crm.cold_threads%ROWTYPE;
  v_purpose TEXT := crm.outreach_purpose(p_draft, p_revision);
  v_from TEXT := lower(trim(p_account));
  v_to TEXT[] := crm.draft_addresses(p_draft, p_revision);
  why TEXT;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft;
  SELECT * INTO a FROM crm.approvals WHERE draft_id = p_draft AND revision = p_revision AND status = 'approved' ORDER BY decided_at DESC LIMIT 1;
  IF v_purpose = 'prospecting' AND d.cold_thread_id IS NULL THEN
    RETURN 'nothing shows that this person was in contact with us, so this is a first approach. Mark it as a cold email, or have an admin record the existing relationship';
  END IF;
  r := crm.outreach_route_of(v_purpose);
  SELECT * INTO s FROM crm.outreach_senders WHERE address = v_from;
  IF s.address IS NOT NULL AND s.route_key <> r.key THEN RETURN 'this address belongs to another route'; END IF;
  IF a.send_to IS NOT NULL AND a.send_to IS DISTINCT FROM v_to THEN RETURN 'the address of the recipient changed after the approval'; END IF;
  IF v_purpose = 'correspondence' THEN
    -- Until addresses are entered for ordinary mail, the agent service's own list applies, as before.
    IF EXISTS (SELECT 1 FROM crm.outreach_senders x WHERE x.route_key = r.key) AND s.address IS NULL THEN RETURN 'this sender address is not on the list for correspondence'; END IF;
    IF a.send_from IS NOT NULL AND a.send_from <> v_from THEN RETURN 'the email was approved for another sender address'; END IF;
    RETURN NULL;
  END IF;

  IF r.mode = 'off' THEN RETURN 'the outreach route is switched off'; END IF;
  IF s.address IS NULL OR s.owner <> d.owner THEN RETURN 'this sender address is not approved for outreach'; END IF;
  IF (a.purpose, a.send_route, a.route_version, a.send_from, a.reply_to) IS DISTINCT FROM ('prospecting', r.key, r.version, v_from, s.reply_to) THEN
    RETURN 'the sending route changed after the approval; it needs a new one';
  END IF;
  IF a.decided_at < crm.cold_now() - make_interval(days => r.approval_days) THEN RETURN 'the approval is older than ' || r.approval_days || ' days; review it again'; END IF;
  why := crm.outreach_missing(r.key, r.mode);
  IF why IS NOT NULL THEN RETURN 'the outreach route is not ready: ' || why; END IF;
  IF r.mode = 'controlled_test' THEN
    IF EXISTS (SELECT 1 FROM unnest(v_to) x WHERE x <> ALL (r.test_recipients)) THEN RETURN 'the route is in test mode and this is not one of our own test inboxes'; END IF;
    RETURN NULL;
  END IF;
  SELECT * INTO t FROM crm.cold_threads WHERE id = d.cold_thread_id;
  RETURN crm.outreach_contact_problem(t.contact_id, t.country);
END;
$$;

CREATE OR REPLACE FUNCTION crm.outreach_guard_send()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  k crm.outreach_control%ROWTYPE;
  r crm.outreach_routes%ROWTYPE;
  v_now TIMESTAMPTZ := crm.cold_now();
  v_at TIMESTAMPTZ;
  v_used INTEGER;
  why TEXT;
BEGIN
  IF NEW.state <> 'reserved' THEN RETURN NEW; END IF;
  NEW.purpose := crm.outreach_purpose(NEW.draft_id, NEW.revision);
  SELECT * INTO k FROM crm.outreach_control FOR SHARE;
  r := crm.outreach_route_of(NEW.purpose);
  PERFORM 1 FROM crm.outreach_routes WHERE key = r.key FOR UPDATE;          -- one reservation at a time per route
  SELECT * INTO r FROM crm.outreach_routes WHERE key = r.key;
  -- A pause keeps the approval. PT425 makes any version of the agent service wait instead of giving up.
  IF k.paused_at IS NOT NULL OR r.paused_at IS NOT NULL THEN
    RAISE EXCEPTION 'sending is paused%', CASE WHEN k.paused_at IS NULL THEN ' on the route ' || r.key ELSE '' END
      USING ERRCODE = 'PT425', DETAIL = to_char((v_now + interval '15 minutes') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), HINT = 'paused';
  END IF;
  -- An outage passes. The approval stays, and nothing leaves while answers and opt-outs cannot be seen.
  IF NEW.purpose = 'prospecting' AND r.mode <> 'off' AND NOT EXISTS (SELECT 1 FROM crm.outreach_health WHERE route_key = r.key AND last_ok_at >= v_now - interval '15 minutes') THEN
    RAISE EXCEPTION 'the return mailbox has not been read lately'
      USING ERRCODE = 'PT425', DETAIL = to_char((v_now + interval '5 minutes') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), HINT = 'mailbox';
  END IF;
  why := crm.outreach_send_reason(NEW.draft_id, NEW.revision, NEW.provider_account);
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;
  IF NEW.purpose = 'prospecting' THEN
    SELECT count(*), max(gate_at) INTO v_used, v_at FROM crm.draft_send_attempts
     WHERE route_key = r.key AND id <> NEW.id AND state <> 'failed' AND gate_at > v_now - interval '24 hours';
    IF v_used >= r.daily_limit THEN
      SELECT min(gate_at) + interval '24 hours' INTO v_at FROM crm.draft_send_attempts
       WHERE route_key = r.key AND id <> NEW.id AND state <> 'failed' AND gate_at > v_now - interval '24 hours';
      RAISE EXCEPTION 'the limit of % emails in 24 hours is reached', r.daily_limit
        USING ERRCODE = 'PT425', DETAIL = to_char(v_at AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), HINT = 'limit';
    END IF;
    IF TG_OP = 'INSERT' AND r.min_gap_minutes > 0 AND v_at + make_interval(mins => r.min_gap_minutes) > v_now THEN
      RAISE EXCEPTION 'emails keep a distance of % minutes', r.min_gap_minutes
        USING ERRCODE = 'PT425', DETAIL = to_char((v_at + make_interval(mins => r.min_gap_minutes)) AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), HINT = 'spacing';
    END IF;
  END IF;
  NEW.route_key := r.key; NEW.route_mode := r.mode; NEW.gate_at := coalesce(NEW.gate_at, v_now);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS draft_send_attempts_outreach ON crm.draft_send_attempts;
CREATE TRIGGER draft_send_attempts_outreach BEFORE INSERT OR UPDATE OF checked_at ON crm.draft_send_attempts
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_guard_send();

-- ─────────────────────────────────────────
-- 10.5 · Operations
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.outreach_require_admin(p_actor TEXT)
RETURNS VOID LANGUAGE plpgsql STABLE AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_actor AND kind = 'human' AND can_approve AND active) THEN
    RAISE EXCEPTION 'only an admin does this' USING ERRCODE = 'insufficient_privilege';
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION crm.outreach_log(p_actor TEXT, p_id TEXT, p_action TEXT, p_changes JSONB, p_reason TEXT DEFAULT NULL)
RETURNS VOID LANGUAGE sql AS $$
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes, reason) VALUES (p_actor, 'outreach', p_id, p_action, p_changes, p_reason);
$$;

-- A new provider, mailbox or address is a new route in all but name: it goes back to off, its evidence
-- no longer counts and every approval that has not been used is withdrawn.
CREATE OR REPLACE FUNCTION crm.save_outreach_route(p JSONB, p_actor TEXT)
RETURNS crm.outreach_routes LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  b crm.outreach_routes%ROWTYPE;
  r crm.outreach_routes%ROWTYPE;
  v_before JSONB;
  v_after JSONB;
  v_moved BOOLEAN;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  SELECT * INTO b FROM crm.outreach_routes WHERE key = p->>'key' FOR UPDATE;
  IF b.key IS NULL THEN RAISE EXCEPTION 'route not found' USING ERRCODE = 'no_data_found'; END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('address', address, 'owner', owner, 'reply_to', reply_to) ORDER BY address), '[]') INTO v_before FROM crm.outreach_senders WHERE route_key = b.key;
  IF jsonb_typeof(p->'senders') = 'array' THEN
    DELETE FROM crm.outreach_senders WHERE route_key = b.key;
    INSERT INTO crm.outreach_senders (address, route_key, owner, reply_to)
    SELECT lower(trim(x->>'address')), b.key, x->>'owner', lower(trim(coalesce(nullif(x->>'reply_to', ''), x->>'address'))) FROM jsonb_array_elements(p->'senders') x;
  END IF;
  SELECT coalesce(jsonb_agg(jsonb_build_object('address', address, 'owner', owner, 'reply_to', reply_to) ORDER BY address), '[]') INTO v_after FROM crm.outreach_senders WHERE route_key = b.key;
  v_moved := v_before <> v_after OR (p ? 'provider' AND nullif(trim(p->>'provider'), '') IS DISTINCT FROM b.provider)
             OR (p ? 'mailbox' AND nullif(lower(trim(p->>'mailbox')), '') IS DISTINCT FROM b.mailbox);
  UPDATE crm.outreach_routes SET
    provider = CASE WHEN p ? 'provider' THEN nullif(trim(p->>'provider'), '') ELSE provider END,
    mailbox = CASE WHEN p ? 'mailbox' THEN nullif(lower(trim(p->>'mailbox')), '') ELSE mailbox END,
    test_recipients = CASE WHEN jsonb_typeof(p->'test_recipients') = 'array' THEN ARRAY(SELECT lower(trim(x)) FROM jsonb_array_elements_text(p->'test_recipients') x) ELSE test_recipients END,
    daily_limit = coalesce((p->>'daily_limit')::INTEGER, daily_limit), min_gap_minutes = coalesce((p->>'min_gap_minutes')::INTEGER, min_gap_minutes),
    approval_days = coalesce((p->>'approval_days')::INTEGER, approval_days),
    version = version + v_moved::INTEGER, mode = CASE WHEN v_moved AND purpose = 'prospecting' THEN 'off' ELSE mode END,
    launched_by = CASE WHEN v_moved THEN NULL ELSE launched_by END, launched_at = CASE WHEN v_moved THEN NULL ELSE launched_at END,
    updated_by = p_actor, updated_at = now()
   WHERE key = b.key RETURNING * INTO r;
  IF v_moved THEN
    WITH gone AS (UPDATE crm.approvals SET status = 'expired', expired_reason = 'the sending route changed'
                   WHERE send_route = b.key AND status IN ('pending', 'approved')
                     AND draft_id IN (SELECT id FROM crm.sales_drafts WHERE status IN ('pending_approval', 'approved')) RETURNING draft_id)
    UPDATE crm.sales_drafts SET status = 'draft' WHERE id IN (SELECT draft_id FROM gone) AND status IN ('pending_approval', 'approved');
  END IF;
  PERFORM crm.outreach_log(p_actor, b.key, 'save_route', jsonb_build_object('before', to_jsonb(b), 'after', to_jsonb(r), 'senders', v_after, 'approvals_withdrawn', v_moved));
  RETURN r;
END;
$$;

-- Only the approver of cold emails turns a route on, and only when nothing is missing. Off is always possible.
CREATE OR REPLACE FUNCTION crm.set_outreach_mode(p_route TEXT, p_mode TEXT, p_reason TEXT, p_actor TEXT)
RETURNS crm.outreach_routes LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.outreach_routes%ROWTYPE; why TEXT;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  SELECT * INTO r FROM crm.outreach_routes WHERE key = p_route FOR UPDATE;
  IF r.key IS NULL THEN RAISE EXCEPTION 'route not found' USING ERRCODE = 'no_data_found'; END IF;
  IF r.purpose <> 'prospecting' THEN RAISE EXCEPTION 'ordinary correspondence is paused, not switched' USING ERRCODE = 'check_violation'; END IF;
  IF p_mode NOT IN ('off', 'controlled_test', 'live') THEN RAISE EXCEPTION 'unknown mode %', p_mode USING ERRCODE = 'check_violation'; END IF;
  IF p_mode <> 'off' THEN
    PERFORM crm.cold_require_approver(p_actor);
    IF EXISTS (SELECT 1 FROM crm.outreach_routes WHERE purpose = 'prospecting' AND key <> p_route AND mode <> 'off') THEN
      RAISE EXCEPTION 'another outreach route is on; switch it off first' USING ERRCODE = 'PT409';
    END IF;
    why := crm.outreach_missing(p_route, p_mode);
    IF why IS NOT NULL THEN RAISE EXCEPTION 'not ready: %', why USING ERRCODE = 'check_violation'; END IF;
    IF p_mode = 'live' AND length(trim(coalesce(p_reason, ''))) < 10 THEN RAISE EXCEPTION 'write down the launch decision' USING ERRCODE = 'check_violation'; END IF;
  END IF;
  UPDATE crm.outreach_routes SET mode = p_mode, launched_by = CASE WHEN p_mode = 'live' THEN p_actor END, launched_at = CASE WHEN p_mode = 'live' THEN crm.cold_now() END,
         updated_by = p_actor, updated_at = now() WHERE key = p_route RETURNING * INTO r;
  PERFORM crm.outreach_log(p_actor, p_route, 'mode_' || p_mode, jsonb_build_object('version', r.version), p_reason);
  RETURN r;
END;
$$;

-- Anyone in the team, the agent service included, may stop sending. Only an admin starts it again.
CREATE OR REPLACE FUNCTION crm.set_outreach_pause(p_route TEXT, p_paused BOOLEAN, p_reason TEXT, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
BEGIN
  PERFORM crm.assert_actor(p_actor);
  IF p_paused IS NOT TRUE THEN PERFORM crm.outreach_require_admin(p_actor); END IF;
  IF p_route IS NULL THEN
    UPDATE crm.outreach_control SET paused_at = CASE WHEN p_paused THEN coalesce(paused_at, crm.cold_now()) END, paused_by = CASE WHEN p_paused THEN coalesce(paused_by, p_actor) END,
           pause_reason = CASE WHEN p_paused THEN coalesce(p_reason, pause_reason) END WHERE id;
  ELSE
    UPDATE crm.outreach_routes SET paused_at = CASE WHEN p_paused THEN coalesce(paused_at, crm.cold_now()) END, paused_by = CASE WHEN p_paused THEN coalesce(paused_by, p_actor) END,
           pause_reason = CASE WHEN p_paused THEN coalesce(p_reason, pause_reason) END WHERE key = p_route;
    IF NOT FOUND THEN RAISE EXCEPTION 'route not found' USING ERRCODE = 'no_data_found'; END IF;
  END IF;
  PERFORM crm.outreach_log(p_actor, coalesce(p_route, 'all'), CASE WHEN p_paused THEN 'pause' ELSE 'resume' END, NULL, p_reason);
  RETURN crm.outreach_state();
END;
$$;

-- What both systems show about sending. No names or addresses of buyers.
CREATE OR REPLACE FUNCTION crm.outreach_state()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT jsonb_build_object('paused', k.paused_at IS NOT NULL, 'paused_by', k.paused_by, 'pause_reason', k.pause_reason, 'draft_preparation', k.draft_preparation,
    'routes', (SELECT jsonb_agg(jsonb_build_object('key', r.key, 'purpose', r.purpose, 'mode', r.mode, 'version', r.version, 'mailbox', r.mailbox,
                 'paused', r.paused_at IS NOT NULL, 'paused_by', r.paused_by, 'pause_reason', r.pause_reason, 'daily_limit', r.daily_limit,
                 'senders', (SELECT coalesce(jsonb_agg(jsonb_build_object('owner', s.owner, 'address', s.address, 'reply_to', s.reply_to) ORDER BY s.owner), '[]') FROM crm.outreach_senders s WHERE s.route_key = r.key)) ORDER BY r.key)
               FROM crm.outreach_routes r))
    FROM crm.outreach_control k;
$$;

CREATE OR REPLACE FUNCTION crm.record_outreach_check(p JSONB, p_actor TEXT)
RETURNS crm.outreach_checks LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE c crm.outreach_checks%ROWTYPE; v_at TIMESTAMPTZ := coalesce((p->>'checked_at')::TIMESTAMPTZ, crm.cold_now());
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  IF v_at > crm.cold_now() + interval '1 day' THEN RAISE EXCEPTION 'the check is dated in the future' USING ERRCODE = 'check_violation'; END IF;
  IF p->>'key' = 'provider_terms' AND p->>'status' = 'pass' AND (p->>'basis' <> 'document' OR p->>'source_url' IS NULL) THEN
    RAISE EXCEPTION 'provider terms need the written answer or the page that states them' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO crm.outreach_checks (route_key, route_version, key, status, basis, evidence, source_url, checked_at, expires_at, recorded_by)
  SELECT r.key, r.version, p->>'key', p->>'status', p->>'basis', p->>'evidence', nullif(p->>'source_url', ''), v_at,
         least(coalesce((p->>'expires_at')::TIMESTAMPTZ, v_at + interval '90 days'), v_at + interval '180 days'), p_actor
    FROM crm.outreach_routes r WHERE r.key = p->>'route_key' RETURNING * INTO c;
  IF c.id IS NULL THEN RAISE EXCEPTION 'route not found' USING ERRCODE = 'no_data_found'; END IF;
  PERFORM crm.outreach_log(p_actor, c.route_key, 'check', jsonb_build_object('key', c.key, 'status', c.status, 'basis', c.basis));
  RETURN c;
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_outreach_market(p JSONB, p_actor TEXT)
RETURNS crm.outreach_markets LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE m crm.outreach_markets%ROWTYPE;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  INSERT INTO crm.outreach_markets AS k (country, status, requires_permission, conditions, sources, reviewed_by, reviewed_at, expires_at)
  VALUES (p->>'country', p->>'status', coalesce((p->>'requires_permission')::BOOLEAN, true), nullif(trim(p->>'conditions'), ''),
          crm.text_list(p->'sources'), p_actor, crm.cold_now(), least((p->>'expires_at')::TIMESTAMPTZ, crm.cold_now() + interval '1 year'))
  ON CONFLICT (country) DO UPDATE SET status = EXCLUDED.status, requires_permission = EXCLUDED.requires_permission, conditions = EXCLUDED.conditions,
         sources = EXCLUDED.sources, reviewed_by = EXCLUDED.reviewed_by, reviewed_at = EXCLUDED.reviewed_at, expires_at = EXCLUDED.expires_at, updated_at = now()
  RETURNING * INTO m;
  PERFORM crm.outreach_log(p_actor, m.country, 'market', to_jsonb(m));
  RETURN m;
END;
$$;

-- Where an address was found. An agent can say "published here"; only a person records a permission.
CREATE OR REPLACE FUNCTION crm.record_outreach_contact(p JSONB, p_actor TEXT)
RETURNS crm.outreach_contacts LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE c crm.contacts%ROWTYPE; o crm.outreach_contacts%ROWTYPE; v_basis TEXT := coalesce(p->>'basis', 'published_business');
BEGIN
  PERFORM crm.assert_actor(p_actor);
  IF v_basis <> 'published_business' THEN PERFORM crm.outreach_require_admin(p_actor); END IF;
  SELECT * INTO c FROM crm.contacts WHERE id = crm.current_record('contact', (p->>'contact_id')::UUID);
  IF c.id IS NULL THEN RAISE EXCEPTION 'contact not found' USING ERRCODE = 'no_data_found'; END IF;
  IF p->>'address' IS NOT NULL AND lower(trim(p->>'address')) <> c.normalized_email THEN RAISE EXCEPTION 'the contact has another address' USING ERRCODE = 'PT409'; END IF;
  INSERT INTO crm.outreach_contacts AS k (contact_id, address, basis, source_url, permission, verified_at, recorded_by)
  VALUES (c.id, c.normalized_email, v_basis, nullif(p->>'source_url', ''), nullif(trim(p->>'permission'), ''), least(coalesce((p->>'verified_at')::TIMESTAMPTZ, crm.cold_now()), crm.cold_now()), p_actor)
  ON CONFLICT (contact_id) DO UPDATE SET address = EXCLUDED.address, basis = EXCLUDED.basis, source_url = coalesce(EXCLUDED.source_url, k.source_url),
         permission = EXCLUDED.permission, verified_at = EXCLUDED.verified_at, recorded_by = EXCLUDED.recorded_by, updated_at = now()
   -- A page never replaces what a person recorded, unless the address is another one.
   WHERE NOT (EXCLUDED.basis = 'published_business' AND k.basis <> 'published_business' AND k.address = EXCLUDED.address)
  RETURNING * INTO o;
  IF o.contact_id IS NULL THEN SELECT * INTO o FROM crm.outreach_contacts WHERE contact_id = c.id; END IF;
  RETURN o;
END;
$$;

CREATE OR REPLACE FUNCTION crm.report_outreach_health(p JSONB, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
BEGIN
  PERFORM crm.assert_actor(p_actor);
  -- The time is the database's, so a wrong clock elsewhere cannot make an old reading look fresh.
  INSERT INTO crm.outreach_health AS h (route_key, last_ok_at, last_error_at, error_code, unsettled, oldest_unprocessed_at, reported_at)
  SELECT r.key, CASE WHEN (x->>'ok')::BOOLEAN THEN crm.cold_now() END, CASE WHEN NOT (x->>'ok')::BOOLEAN THEN crm.cold_now() END, left(x->>'error_code', 60),
         coalesce((x->>'unsettled')::INTEGER, 0), (x->>'oldest_unprocessed_at')::TIMESTAMPTZ, crm.cold_now()
    FROM jsonb_array_elements(p->'mailboxes') x JOIN crm.outreach_routes r ON r.key = x->>'route_key'
  ON CONFLICT (route_key) DO UPDATE SET last_ok_at = coalesce(EXCLUDED.last_ok_at, h.last_ok_at), last_error_at = coalesce(EXCLUDED.last_error_at, h.last_error_at),
         error_code = EXCLUDED.error_code, unsettled = EXCLUDED.unsettled, oldest_unprocessed_at = EXCLUDED.oldest_unprocessed_at, reported_at = EXCLUDED.reported_at;
  RETURN crm.outreach_state();
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_outreach_control(p JSONB, p_actor TEXT)
RETURNS crm.outreach_control LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.outreach_control%ROWTYPE;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  IF jsonb_typeof(p->'pilot_plan') = 'array' AND EXISTS (SELECT 1 FROM jsonb_array_elements(p->'pilot_plan') x
       WHERE nullif(trim(x->>'label'), '') IS NULL OR jsonb_typeof(x->'countries') IS DISTINCT FROM 'array' OR (x->>'per_week')::INTEGER NOT BETWEEN 0 AND 20
          OR x->>'segment' NOT IN ('bank_fintech', 'integrator_id', 'agency_overseas', 'startup_sme', 'public_institution')) THEN
    RAISE EXCEPTION 'each line of the plan needs a label, a segment, countries and 0 to 20 companies a week' USING ERRCODE = 'check_violation';
  END IF;
  UPDATE crm.outreach_control SET draft_preparation = coalesce((p->>'draft_preparation')::BOOLEAN, draft_preparation), drafts_per_day = coalesce((p->>'drafts_per_day')::INTEGER, drafts_per_day),
         max_waiting = coalesce((p->>'max_waiting')::INTEGER, max_waiting), pilot_plan = CASE WHEN jsonb_typeof(p->'pilot_plan') = 'array' THEN p->'pilot_plan' ELSE pilot_plan END,
         version = version + 1, updated_by = p_actor, updated_at = now() WHERE id RETURNING * INTO k;
  PERFORM crm.outreach_log(p_actor, 'control', 'update', p);
  RETURN k;
END;
$$;

-- An admin vouches for a relationship the records don't show. The statement stays on the draft.
CREATE OR REPLACE FUNCTION crm.set_contact_basis(p_draft UUID, p_basis TEXT, p_actor TEXT)
RETURNS crm.sales_drafts LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE d crm.sales_drafts%ROWTYPE; r crm.outreach_routes%ROWTYPE; s crm.outreach_senders%ROWTYPE;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  IF length(trim(coalesce(p_basis, ''))) < 10 THEN RAISE EXCEPTION 'say how this person knows us' USING ERRCODE = 'check_violation'; END IF;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft FOR UPDATE;
  IF d.id IS NULL THEN RAISE EXCEPTION 'draft not found' USING ERRCODE = 'no_data_found'; END IF;
  IF d.cold_thread_id IS NOT NULL OR d.status IN ('sent', 'cancelled', 'rejected') THEN RAISE EXCEPTION 'this draft is a cold email or already closed' USING ERRCODE = 'check_violation'; END IF;
  UPDATE crm.sales_drafts SET contact_basis = trim(p_basis), contact_basis_by = p_actor WHERE id = p_draft RETURNING * INTO d;
  -- It now leaves from the ordinary address. An open request shows that address; a given approval was for the other one.
  r := crm.outreach_route_of('correspondence');
  SELECT * INTO s FROM crm.outreach_senders WHERE route_key = r.key AND owner = d.owner;
  UPDATE crm.approvals SET purpose = 'correspondence', send_route = r.key, route_version = r.version, send_from = s.address, reply_to = s.reply_to
   WHERE draft_id = p_draft AND status = 'pending';
  UPDATE crm.approvals SET status = 'expired', expired_reason = 'the sending route changed' WHERE draft_id = p_draft AND status = 'approved' AND purpose = 'prospecting';
  IF FOUND THEN UPDATE crm.sales_drafts SET status = 'draft' WHERE id = p_draft AND status = 'approved' RETURNING * INTO d; END IF;
  PERFORM crm.outreach_log(p_actor, p_draft::TEXT, 'contact_basis', NULL, p_basis);
  RETURN d;
END;
$$;

CREATE OR REPLACE FUNCTION crm.outreach_guard_basis()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF current_user IN ('anon', 'authenticated', 'service_role') AND NEW.contact_basis IS DISTINCT FROM (CASE WHEN TG_OP = 'UPDATE' THEN OLD.contact_basis END) THEN
    RAISE EXCEPTION 'the existing relationship is recorded by an admin in the inbox' USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS sales_drafts_outreach ON crm.sales_drafts;
CREATE TRIGGER sales_drafts_outreach BEFORE INSERT OR UPDATE ON crm.sales_drafts
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_guard_basis();

-- One decision on one exact revision. With p_cold the same click also confirms that it is a cold email,
-- in one transaction: either both are recorded or neither.
CREATE OR REPLACE FUNCTION crm.decide_draft(p_approval UUID, p_revision INTEGER, p_decision TEXT, p_actor TEXT, p_via TEXT, p_comment TEXT, p_cold JSONB DEFAULT NULL)
RETURNS crm.approvals LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  a crm.approvals%ROWTYPE;
  t crm.cold_threads%ROWTYPE;
BEGIN
  IF p_decision NOT IN ('approved', 'changes_requested', 'rejected') THEN RAISE EXCEPTION 'unknown decision %', p_decision USING ERRCODE = 'check_violation'; END IF;
  -- Drafts before approvals, like everywhere else.
  PERFORM 1 FROM crm.sales_drafts WHERE id = (SELECT draft_id FROM crm.approvals WHERE id = p_approval) FOR UPDATE;
  SELECT * INTO a FROM crm.approvals WHERE id = p_approval FOR UPDATE;
  IF a.id IS NULL THEN RAISE EXCEPTION 'approval not found' USING ERRCODE = 'no_data_found'; END IF;
  IF a.revision <> p_revision THEN RAISE EXCEPTION 'approval is for revision %, not %', a.revision, p_revision USING ERRCODE = 'PT409'; END IF;
  IF a.status <> 'pending' THEN
    IF a.status = p_decision THEN RETURN a; END IF;
    RAISE EXCEPTION 'approval is already %', a.status USING ERRCODE = 'PT409';
  END IF;
  IF p_decision = 'approved' AND p_cold IS NOT NULL THEN
    SELECT x.* INTO t FROM crm.cold_threads x JOIN crm.sales_drafts d ON d.cold_thread_id = x.id WHERE d.id = a.draft_id;
    IF t.id IS NULL THEN RAISE EXCEPTION 'this draft is not marked as a cold email' USING ERRCODE = 'check_violation'; END IF;
    IF t.status = 'proposed' THEN PERFORM crm.cold_action(t.id, 'confirm', p_cold, p_actor, NULL); END IF;
  END IF;
  UPDATE crm.approvals SET status = p_decision, decided_by = p_actor, decided_via = p_via, decided_at = greatest(now(), crm.cold_now()), comment = nullif(trim(p_comment), '')
   WHERE id = p_approval RETURNING * INTO a;
  RETURN a;
END;
$$;

-- ─────────────────────────────────────────
-- 10.6 · The legacy bulk mailer (crm.email_drafts)
-- It sends without approvals or threads, so it may not reach anybody who did not contact us first.
-- ─────────────────────────────────────────
-- p_scheduled: nobody presses send, so an unknown address is refused as well.
CREATE OR REPLACE FUNCTION crm.mailer_block_reason(p_recipients JSONB, p_scheduled BOOLEAN DEFAULT true)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE rec JSONB; p UUID[]; n INTEGER := 0;
BEGIN
  FOR rec IN SELECT * FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_recipients) = 'array' THEN p_recipients ELSE '[]' END) LOOP
    n := n + 1;
    p := coalesce(crm.cold_people(nullif(rec->>'contact_id', '')::UUID, rec->>'email'), '{}');
    IF EXISTS (SELECT 1 FROM unnest(p) c WHERE crm.contact_suppressed(c, 'email')) THEN RETURN 'recipient ' || n || ' asked not to be contacted'; END IF;
    IF EXISTS (SELECT 1 FROM crm.cold_threads t WHERE t.status IN ('proposed', 'active', 'paused') AND crm.current_record('contact', t.contact_id) = ANY (p)) THEN
      RETURN 'recipient ' || n || ' is in a cold email thread; use the inbox';
    END IF;
    IF (cardinality(p) > 0 OR p_scheduled) AND NOT crm.outreach_known(p, NULL, NULL) THEN
      RETURN 'recipient ' || n || ' has not been in contact with us; a first email goes through the cold email review';
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION crm.outreach_guard_mailer()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE why TEXT;
BEGIN
  IF NEW.status NOT IN ('scheduled', 'sending') THEN RETURN NEW; END IF;
  why := CASE WHEN EXISTS (SELECT 1 FROM crm.outreach_control WHERE paused_at IS NOT NULL) AND NEW.status = 'sending' THEN 'sending is paused' ELSE crm.mailer_block_reason(NEW.recipients) END;
  IF why IS NULL THEN RETURN NEW; END IF;
  -- The worker claims many drafts in one statement. Leaving this one out of the claim keeps it unsent, also
  -- with a worker from before this upgrade.
  IF TG_OP = 'UPDATE' AND NEW.status = 'sending' THEN RETURN NULL; END IF;
  RAISE EXCEPTION 'cannot schedule: %', why USING ERRCODE = 'check_violation';
END;
$$;
DROP TRIGGER IF EXISTS email_drafts_outreach ON crm.email_drafts;
CREATE TRIGGER email_drafts_outreach BEFORE INSERT OR UPDATE ON crm.email_drafts
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_guard_mailer();

-- ─────────────────────────────────────────
-- 10.7 · What people and the agent service read (nothing here changes a record)
-- ─────────────────────────────────────────
-- Every email waiting for a decision, in the order to decide it, with all that is needed to decide.
CREATE OR REPLACE FUNCTION crm.outreach_review()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  WITH q AS (
    SELECT a.id AS approval_id, a.revision, a.requested_at, a.purpose, a.send_route, a.send_from, a.reply_to, a.send_to, d.id AS draft_id, d.owner, d.cold_step, d.cold_thread_id, d.deal_id, d.purpose AS about,
           v.channel, v.subject, v.body, v.cold_rationale, v.attachments, v.commercial_terms, v.in_reply_to, t, r,
           crm.current_record('contact', coalesce(t.contact_id, nullif(v.recipients->0->>'contact_id', '')::UUID,
             (SELECT id FROM crm.contacts WHERE normalized_email = lower(trim(v.recipients->0->>'address')) ORDER BY created_at LIMIT 1))) AS contact_id,
           crm.resolve_lead(coalesce(d.lead_id, (SELECT lead_id FROM crm.deals WHERE id = d.deal_id))) AS lead_id,
           -- Interest and running conversations, then first contacts, then follow-ups.
           CASE WHEN d.cold_thread_id IS NULL AND crm.outreach_purpose(d.id, a.revision) = 'correspondence' THEN 1 WHEN coalesce(d.cold_step, 'first_email') = 'first_email' THEN 2 ELSE 3 END AS rank,
           -- Why pressing approve would be refused right now.
           CASE WHEN d.cold_thread_id IS NOT NULL THEN coalesce(
                  -- The approver can fill in a missing place in the same step.
                  nullif(crm.cold_revision_reason(t, d.cold_step, v), 'the time zone of the recipient is unknown'),
                  CASE WHEN r.mode = 'off' THEN 'the outreach route is switched off' WHEN r.mode = 'live' THEN crm.outreach_contact_problem(t.contact_id, t.country) END,
                  CASE WHEN (a.send_route, a.route_version) IS DISTINCT FROM (r.key, r.version) THEN 'the sending address changed; put it up for approval again' END)
                WHEN v.channel = 'email' AND crm.outreach_purpose(d.id, a.revision) = 'prospecting' THEN 'nothing shows that this person knows us. Mark it as a cold email, or say how they know us'
                END AS hold
      FROM crm.approvals a
      JOIN crm.sales_drafts d ON d.id = a.draft_id
      JOIN crm.sales_draft_revisions v ON v.draft_id = d.id AND v.revision = a.revision
      LEFT JOIN crm.cold_threads t ON t.id = d.cold_thread_id
      LEFT JOIN crm.outreach_routes r ON r.key = (crm.outreach_route_of('prospecting')).key
     WHERE a.status = 'pending')
  SELECT coalesce(jsonb_agg(jsonb_build_object(
      'approval_id', q.approval_id, 'draft_id', q.draft_id, 'revision', q.revision, 'requested_at', q.requested_at, 'rank', q.rank, 'hold', q.hold,
      'channel', q.channel, 'owner', q.owner, 'about', q.about, 'step', q.cold_step, 'thread_id', q.cold_thread_id, 'thread_version', (q.t).version, 'thread_status', (q.t).status,
      'deal_id', q.deal_id, 'lead_id', q.lead_id, 'contact_id', c.id, 'contact_name', c.full_name, 'contact_role', coalesce(c.job_title, l.buyer_role), 'company_name', co.name,
      'to', q.send_to, 'from', q.send_from, 'reply_to', q.reply_to, 'route', q.send_route, 'country', coalesce((q.t).country, l.market_country), 'time_zone', coalesce((q.t).time_zone, c.time_zone, l.market_time_zone),
      'segment', (q.t).segment, 'permitted_route', (q.t).permitted_route, 'signal', (q.t).signal, 'signal_url', (q.t).signal_url, 'rationale', q.cold_rationale,
      'stage', (SELECT stage FROM crm.deals WHERE id = coalesce(q.deal_id, l.deal_id)),
      'source', (SELECT jsonb_build_object('basis', s.basis, 'url', s.source_url, 'verified_at', s.verified_at) FROM crm.outreach_contacts s WHERE s.contact_id = c.id),
      'evidence', (SELECT coalesce(jsonb_agg(jsonb_build_object('note', e.note, 'url', e.url, 'published_at', e.published_at, 'strength', e.strength) ORDER BY e.strength = 'strong' DESC, e.published_at DESC NULLS LAST), '[]')
                     FROM (SELECT * FROM crm.lead_evidence WHERE lead_id = q.lead_id AND url IS NOT NULL ORDER BY strength = 'strong' DESC, published_at DESC NULLS LAST LIMIT 5) e),
      'subject', q.subject, 'body', q.body, 'attachments', q.attachments, 'commercial_terms', q.commercial_terms,
      -- The text somebody last decided on, to show what is different now.
      'last_reviewed', (SELECT jsonb_build_object('revision', o.revision, 'subject', o.subject, 'body', o.body, 'comment', x.comment) FROM crm.approvals x JOIN crm.sales_draft_revisions o ON o.draft_id = x.draft_id AND o.revision = x.revision
                         WHERE x.draft_id = q.draft_id AND x.revision < q.revision AND x.decided_at IS NOT NULL ORDER BY x.revision DESC LIMIT 1),
      'previous', (SELECT coalesce(jsonb_agg(jsonb_build_object('direction', m.direction, 'at', m.occurred_at, 'subject', m.subject, 'body', left(m.body, 4000)) ORDER BY m.occurred_at DESC), '[]')
                     FROM (SELECT * FROM crm.activities y WHERE y.visibility = 'delivered' AND y.contact_id = c.id ORDER BY y.occurred_at DESC LIMIT 5) m),
      'send_from_at', CASE WHEN q.cold_thread_id IS NOT NULL AND crm.cold_valid_zone((q.t).time_zone) THEN crm.cold_send_slot((q.t).country, (q.t).time_zone, greatest(crm.cold_now(), (q.t).next_at)) END
    ) ORDER BY q.hold IS NOT NULL, q.rank, q.requested_at), '[]')
    FROM q LEFT JOIN crm.contacts c ON c.id = q.contact_id
           LEFT JOIN crm.leads l ON l.id = q.lead_id
           LEFT JOIN crm.companies co ON co.id = crm.current_record('company', coalesce(c.company_id, l.company_id));
$$;

-- For the private digest: how much waits, never who.
CREATE OR REPLACE FUNCTION crm.outreach_review_summary()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  WITH q AS (SELECT * FROM jsonb_to_recordset(crm.outreach_review()) AS x(approval_id UUID, revision INTEGER, rank INTEGER, hold TEXT, requested_at TIMESTAMPTZ))
  SELECT jsonb_build_object(
    'conversations', count(*) FILTER (WHERE hold IS NULL AND rank = 1), 'first_contacts', count(*) FILTER (WHERE hold IS NULL AND rank = 2),
    'follow_ups', count(*) FILTER (WHERE hold IS NULL AND rank = 3), 'held', count(*) FILTER (WHERE hold IS NOT NULL), 'oldest_at', min(requested_at) FILTER (WHERE hold IS NULL),
    'exceptions', (SELECT count(*) FROM crm.draft_send_attempts WHERE state = 'uncertain')
                + (SELECT count(*) FROM crm.cold_threads WHERE status = 'paused' AND reason_code NOT IN ('out_of_office', 'send_uncertain')),
    -- Changes when the list changes, so the same list is not announced twice.
    'fingerprint', md5(coalesce(string_agg(approval_id::TEXT || revision, ',' ORDER BY approval_id) FILTER (WHERE hold IS NULL), ''))) FROM q;
$$;

-- Qualified leads for whom one first draft may be prepared now, best evidence first. Empty while the
-- switch is off. `held` counts the others by reason, so missing coverage is not mistaken for no matches.
CREATE OR REPLACE FUNCTION crm.outreach_candidates()
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  k crm.outreach_control%ROWTYPE;
  l RECORD;
  t crm.cold_threads%ROWTYPE;
  why TEXT;
  v_left INTEGER;
  v_out JSONB := '[]';
  v_held JSONB := '{}';
  v_companies UUID[] := '{}';
  v_today DATE := crm.cold_now()::DATE;
BEGIN
  SELECT * INTO k FROM crm.outreach_control;
  IF NOT k.draft_preparation OR k.paused_at IS NOT NULL OR NOT crm.cold_enabled() THEN
    RETURN jsonb_build_object('enabled', false, 'candidates', '[]'::JSONB, 'held', '{}'::JSONB);
  END IF;
  v_left := least(k.drafts_per_day - (SELECT count(*) FROM crm.cold_threads WHERE created_at > crm.cold_now() - interval '20 hours' AND designated_by = 'raka'),
                  k.max_waiting - (SELECT count(*) FROM crm.approvals WHERE status = 'pending' AND draft_id IS NOT NULL));
  FOR l IN SELECT x.*, c.time_zone AS contact_zone, c.full_name, c.email AS contact_email,
                  coalesce(x.company_id, c.company_id) AS co,
                  (SELECT max(e.published_at) FROM crm.lead_evidence e WHERE e.lead_id = x.id AND e.strength IN ('strong', 'medium') AND e.url IS NOT NULL AND NOT e.simulated) AS fresh,
                  EXISTS (SELECT 1 FROM crm.lead_evidence e WHERE e.lead_id = x.id AND e.simulated) AS fake
             FROM crm.leads x LEFT JOIN crm.contacts c ON c.id = x.contact_id
            WHERE x.decision = 'pursue' AND x.status = 'qualified' AND x.source_type NOT IN ('inbound', 'referral', 'forwarded_brief')
              AND NOT EXISTS (SELECT 1 FROM crm.cold_threads o WHERE o.lead_id = x.id)
              AND NOT EXISTS (SELECT 1 FROM crm.sales_drafts d WHERE d.lead_id = x.id AND d.status NOT IN ('cancelled', 'rejected'))
            ORDER BY x.qualification_score DESC NULLS LAST, fresh DESC NULLS LAST, x.captured_at LIMIT 300 LOOP
    IF l.fake THEN CONTINUE; END IF;                       -- test data is nobody's prospect
    why := CASE WHEN l.contact_id IS NULL THEN 'no contact with a business email'
                WHEN l.co IS NULL THEN 'the company is unknown'
                WHEN l.fresh IS NULL OR l.fresh < crm.cold_now() - interval '120 days' THEN 'no dated evidence from the last 120 days'
                WHEN crm.cold_company_doubt(l.co) IS NOT NULL THEN crm.cold_company_doubt(l.co)
                WHEN l.co = ANY (v_companies) OR EXISTS (SELECT 1 FROM crm.cold_threads o WHERE crm.current_record('company', o.company_id) = crm.current_record('company', l.co)
                       AND (o.status IN ('proposed', 'active', 'paused') OR o.created_at > crm.cold_now() - interval '90 days')) THEN 'somebody at this company was approached recently' END;
    IF why IS NULL THEN
      t := jsonb_populate_record(NULL::crm.cold_threads, jsonb_build_object('id', gen_random_uuid(), 'contact_id', l.contact_id, 'company_id', l.co, 'lead_id', l.id,
             'segment', 'startup_sme', 'country', l.market_country, 'time_zone', coalesce(l.contact_zone, l.market_time_zone), 'created_at', now()));
      why := coalesce(crm.cold_ineligible(t), crm.outreach_contact_problem(l.contact_id, l.market_country), crm.cold_calendar_gap(l.market_country, v_today, v_today),
               CASE WHEN EXISTS (SELECT 1 FROM crm.activities a WHERE a.visibility = 'delivered' AND a.direction = 'outbound' AND a.contact_id = ANY (crm.cold_people(l.contact_id, l.contact_email)))
                    THEN 'this person was written to before' END,
               CASE WHEN NOT crm.cold_working_day(l.market_country, (crm.cold_now() AT TIME ZONE t.time_zone)::DATE) THEN 'not a working day there' END);
    END IF;
    IF why IS NOT NULL THEN v_held := jsonb_set(v_held, ARRAY[why], to_jsonb(coalesce((v_held->>why)::INTEGER, 0) + 1)); CONTINUE; END IF;
    IF v_left <= 0 THEN v_held := jsonb_set(v_held, '{waiting for tomorrow}', to_jsonb(coalesce((v_held->>'waiting for tomorrow')::INTEGER, 0) + 1)); CONTINUE; END IF;
    v_left := v_left - 1;
    v_companies := v_companies || l.co;
    v_out := v_out || jsonb_build_object('lead_id', l.id, 'contact_id', l.contact_id, 'country', l.market_country, 'time_zone', t.time_zone,
      'segment', CASE l.buyer_type WHEN 'agency_integrator' THEN CASE WHEN l.market_country = 'ID' THEN 'integrator_id' ELSE 'agency_overseas' END WHEN 'institution' THEN 'bank_fintech' ELSE 'startup_sme' END);
  END LOOP;
  RETURN jsonb_build_object('enabled', true, 'candidates', v_out, 'held', v_held);
END;
$$;

-- The plan next to what exists. Reading it creates nothing.
CREATE OR REPLACE FUNCTION crm.outreach_plan_preview()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT jsonb_build_object('per_week', sum((x->>'per_week')::INTEGER), 'lines', jsonb_agg(x || jsonb_build_object(
      'profiles', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', p.id, 'name', p.name, 'status', p.status) ORDER BY p.name), '[]') FROM crm.prospecting_profiles p
                    WHERE EXISTS (SELECT 1 FROM jsonb_array_elements_text(x->'countries') c JOIN (VALUES ('ID', 'indonesia'), ('SG', 'singapore'), ('MY', 'malaysia')) n(code, name) ON n.code = c
                                   JOIN unnest(p.markets) m ON lower(m) = lower(c) OR lower(m) LIKE '%' || n.name || '%')),
      'qualified_waiting', (SELECT count(*) FROM crm.leads l WHERE l.decision = 'pursue' AND l.status = 'qualified' AND l.market_country IN (SELECT jsonb_array_elements_text(x->'countries'))
                             AND NOT EXISTS (SELECT 1 FROM crm.cold_threads t WHERE t.lead_id = l.id)),
      'markets_ready', (SELECT coalesce(jsonb_agg(c), '[]') FROM jsonb_array_elements_text(x->'countries') c JOIN crm.outreach_markets m ON m.country = c WHERE m.status = 'allowed' AND m.expires_at > crm.cold_now()))))
    FROM crm.outreach_control k, jsonb_array_elements(k.pilot_plan) x;
$$;

CREATE OR REPLACE FUNCTION crm.outreach_readiness()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT jsonb_build_object('state', crm.outreach_state(), 'now', crm.cold_now(), 'control', (SELECT to_jsonb(k) - 'id' FROM crm.outreach_control k), 'plan', crm.outreach_plan_preview(),
    'markets', (SELECT jsonb_agg(to_jsonb(m) || jsonb_build_object('calendar', crm.cold_calendar_gap(m.country, crm.cold_now()::DATE, crm.cold_now()::DATE)) ORDER BY m.country) FROM crm.outreach_markets m),
    'health', (SELECT coalesce(jsonb_agg(to_jsonb(h) || jsonb_build_object('stale', h.last_ok_at IS NULL OR h.last_ok_at < crm.cold_now() - interval '15 minutes') ORDER BY route_key), '[]') FROM crm.outreach_health h),
    'work', jsonb_build_object(
      'pending_approvals', (SELECT count(*) FROM crm.approvals WHERE status = 'pending'), 'oldest_approval_at', (SELECT min(requested_at) FROM crm.approvals WHERE status = 'pending'),
      'stuck_reservations', (SELECT count(*) FROM crm.draft_send_attempts WHERE state = 'reserved' AND checked_at < now() - interval '15 minutes'),
      'uncertain_sends', (SELECT count(*) FROM crm.draft_send_attempts WHERE state = 'uncertain'),
      'settled_by_hand', (SELECT count(*) FROM crm.draft_send_attempts WHERE resolved_by IS NOT NULL AND finalized_at > now() - interval '7 days'),
      'undelivered_events', (SELECT count(*) FROM crm.outbox_events WHERE delivered_at IS NULL), 'oldest_event_at', (SELECT min(occurred_at) FROM crm.outbox_events WHERE delivered_at IS NULL)),
    'routes', (SELECT jsonb_agg(to_jsonb(r) || jsonb_build_object(
        'senders', (SELECT coalesce(jsonb_agg(to_jsonb(s) ORDER BY s.owner), '[]') FROM crm.outreach_senders s WHERE s.route_key = r.key),
        'used_today', (SELECT count(*) FROM crm.draft_send_attempts a WHERE a.route_key = r.key AND a.state <> 'failed' AND a.gate_at > crm.cold_now() - interval '24 hours'),
        'ready', CASE WHEN r.purpose = 'prospecting' THEN jsonb_build_object('local', crm.outreach_missing(r.key, 'local') IS NULL, 'controlled_test', crm.outreach_missing(r.key, 'controlled_test') IS NULL,
                                                                           'live', crm.outreach_missing(r.key, 'live') IS NULL) END,
        'requirements', CASE WHEN r.purpose = 'prospecting' THEN (SELECT jsonb_agg(to_jsonb(q) || jsonb_build_object('last', (SELECT to_jsonb(c) - 'id' FROM crm.outreach_checks c
             WHERE c.route_key = r.key AND c.key = q.key ORDER BY c.checked_at DESC, c.created_at DESC LIMIT 1))) FROM crm.outreach_requirements(r.key) q) END) ORDER BY r.key)
      FROM crm.outreach_routes r));
$$;

-- One row per country and segment. A company counts once, whatever its aliases, leads or addresses.
-- Test sends and simulated research are counted apart. NULL means the CRM cannot know.
CREATE OR REPLACE FUNCTION crm.outreach_weekly(p_from TIMESTAMPTZ, p_to TIMESTAMPTZ)
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  WITH l AS (
    SELECT x.*, coalesce(crm.current_record('company', x.company_id), x.id) AS co, EXISTS (SELECT 1 FROM crm.lead_evidence e WHERE e.lead_id = x.id AND e.simulated) AS fake
      FROM crm.leads x WHERE x.prospecting_run_id IS NOT NULL OR x.agent_objective_ref IS NOT NULL OR x.tool_run_id IS NOT NULL OR x.source_type = 'discovery' OR EXISTS (SELECT 1 FROM crm.cold_threads t WHERE t.lead_id = x.id)),
  th AS (
    SELECT t.*, coalesce(crm.current_record('company', t.company_id), t.contact_id) AS co, crm.current_record('contact', t.contact_id) AS person,
           EXISTS (SELECT 1 FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id WHERE d.cold_thread_id = t.id AND a.route_mode = 'controlled_test') AS test
      FROM crm.cold_threads t),
  dl AS (SELECT DISTINCT d.id, th.co, th.country, th.segment FROM th JOIN crm.deals d ON d.id = coalesce(th.deal_id, (SELECT deal_id FROM crm.leads WHERE id = th.lead_id)) WHERE NOT th.test),
  facts AS (
    SELECT 'researched' AS k, market_country AS country, NULL::TEXT AS segment, co::TEXT AS who FROM l WHERE NOT fake AND captured_at >= p_from AND captured_at < p_to
    UNION SELECT 'qualified', market_country, NULL, co::TEXT FROM l WHERE NOT fake AND decision = 'pursue' AND captured_at >= p_from AND captured_at < p_to
    UNION SELECT 'contacted', country, segment, co::TEXT FROM th WHERE NOT test AND day0_at >= p_from AND day0_at < p_to
    UNION ALL SELECT 'accepted', th.country, th.segment, a.id::TEXT FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id JOIN th ON th.id = d.cold_thread_id
       WHERE NOT th.test AND a.state = 'accepted' AND a.finalized_at >= p_from AND a.finalized_at < p_to
    UNION SELECT CASE e.kind WHEN 'bounce' THEN 'hard_bounces' WHEN 'opt_out' THEN 'opt_outs' ELSE 'complaints' END, th.country, th.segment, th.person::TEXT FROM crm.cold_mail_events e JOIN th ON th.id = e.thread_id
       WHERE NOT th.test AND e.kind IN ('bounce', 'opt_out', 'complaint') AND e.occurred_at >= p_from AND e.occurred_at < p_to
    UNION SELECT 'positive_replies', th.country, th.segment, th.person::TEXT FROM crm.activities a JOIN th ON crm.current_record('contact', a.contact_id) = th.person OR a.lead_id = th.lead_id
       WHERE NOT th.test AND a.direction = 'inbound' AND a.buyer_signal = 'positive' AND a.occurred_at >= greatest(p_from, th.day0_at) AND a.occurred_at < p_to
    UNION SELECT 'meetings_held', dl.country, dl.segment, a.id::TEXT FROM crm.activities a JOIN dl ON dl.id = a.deal_id JOIN crm.deals d ON d.id = dl.id
       WHERE a.kind = 'meeting' AND d.stage <> 'New' AND a.occurred_at >= p_from AND a.occurred_at < least(p_to, crm.cold_now())
    UNION SELECT 'priced_scopes', dl.country, dl.segment, dl.id::TEXT FROM crm.proposals p JOIN dl ON dl.id = p.deal_id WHERE p.amount IS NOT NULL AND p.created_at >= p_from AND p.created_at < p_to
    UNION SELECT 'paid_work', dl.country, dl.segment, dl.id::TEXT FROM crm.deals d JOIN dl ON dl.id = d.id WHERE d.stage = 'Won' AND d.updated_at >= p_from AND d.updated_at < p_to),
  keys(k) AS (VALUES ('researched'), ('qualified'), ('contacted'), ('accepted'), ('hard_bounces'), ('opt_outs'), ('complaints'), ('positive_replies'), ('meetings_held'), ('priced_scopes'), ('paid_work'))
  SELECT jsonb_build_object('from', p_from, 'to', p_to,
    'total', (SELECT jsonb_object_agg(keys.k, (SELECT count(DISTINCT who) FROM facts f WHERE f.k = keys.k)) FROM keys),
    'groups', (SELECT coalesce(jsonb_agg(jsonb_build_object('country', g.country, 'segment', g.segment, 'counts', g.counts) ORDER BY g.country NULLS LAST, g.segment NULLS FIRST), '[]') FROM (
       SELECT country, segment, jsonb_object_agg(k, n) AS counts FROM (SELECT country, segment, k, count(DISTINCT who) AS n FROM facts GROUP BY 1, 2, 3) z GROUP BY 1, 2) g),
    'synthetic', jsonb_build_object('leads', (SELECT count(*) FROM l WHERE fake AND captured_at >= p_from AND captured_at < p_to), 'test_threads', (SELECT count(*) FROM th WHERE test AND day0_at >= p_from AND day0_at < p_to)),
    'unknown', jsonb_build_object(
      'inbox_placement', NULL::INTEGER,                    -- no message tells us which folder it landed in
      'unclassified_replies', (SELECT count(DISTINCT th.person) FROM th WHERE NOT th.test AND th.status = 'paused' AND th.reason_code = 'reply_unclear' AND th.replied_at >= p_from AND th.replied_at < p_to),
      'unsettled_sends', (SELECT count(*) FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id WHERE d.cold_thread_id IS NOT NULL AND a.state IN ('reserved', 'uncertain'))),
    'decisions', (SELECT jsonb_build_object('made', count(*), 'approved', count(*) FILTER (WHERE status = 'approved'), 'changes', count(*) FILTER (WHERE status = 'changes_requested'), 'rejected', count(*) FILTER (WHERE status = 'rejected'))
                    FROM crm.approvals WHERE draft_id IS NOT NULL AND decided_at >= p_from AND decided_at < p_to));
$$;

-- `outreach_gate`: this database decides on routes, evidence and pauses, and answers /outreach.
CREATE OR REPLACE FUNCTION crm.capabilities()
RETURNS JSONB LANGUAGE sql STABLE AS $$
  SELECT '{"draft_send_phases": true, "website_intake": true, "outreach_gate": true}'::JSONB || jsonb_build_object('cold_follow_ups', crm.cold_enabled());
$$;

-- ─────────────────────────────────────────
-- 10.8 · Access
-- Signed-in users read; every change goes through /api/v1.
-- ─────────────────────────────────────────
DO $$
DECLARE t TEXT; fn RECORD;
BEGIN
  FOREACH t IN ARRAY ARRAY['outreach_routes', 'outreach_senders', 'outreach_checks', 'outreach_health', 'outreach_markets', 'outreach_contacts', 'outreach_control'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON crm.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON crm.%I TO authenticated, service_role', t);
    EXECUTE format('DROP POLICY IF EXISTS "%s: authenticated read" ON crm.%I', t, t);
    EXECUTE format('CREATE POLICY "%s: authenticated read" ON crm.%I FOR SELECT TO authenticated USING (true)', t, t);
  END LOOP;
  FOR fn IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p WHERE p.pronamespace = 'crm'::regnamespace
             AND (p.proname LIKE 'outreach\_%' OR p.proname = ANY (ARRAY['save_outreach_route', 'set_outreach_mode', 'set_outreach_pause', 'record_outreach_check', 'save_outreach_market',
                  'record_outreach_contact', 'report_outreach_health', 'save_outreach_control', 'set_contact_basis', 'decide_draft', 'mailer_block_reason'])) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', fn.sig);
    IF fn.proname NOT LIKE 'outreach\_%' OR fn.proname = ANY (ARRAY['outreach_state', 'outreach_review', 'outreach_review_summary', 'outreach_candidates', 'outreach_readiness', 'outreach_weekly']) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', fn.sig);
    END IF;
    IF fn.proname = ANY (ARRAY['outreach_state', 'outreach_review', 'outreach_readiness', 'outreach_weekly', 'mailer_block_reason']) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn.sig);
    END IF;
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';

COMMIT;
