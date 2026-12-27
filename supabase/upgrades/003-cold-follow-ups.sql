-- ═════════════════════════════════════════════════════════════════════════════
-- 003 · Cold email follow-ups (incremental upgrade)
--
-- Run after 002-integration.sql. A clean install only needs setup.sql, which contains the same
-- statements; tests/schema.test.mjs checks that both paths end in the same schema.
--
-- Additive and safe to re-run, in one transaction. It adds seven tables, six nullable columns and
-- the triggers that check them, and updates two functions. No existing row is changed and
-- nobody is enrolled. Everything stays off until an admin switches it on in Settings.
-- Re-running 001 or 002 afterwards restores their older functions: run this file again after them.
-- Order, dry run and rollback: docs/rollout-2027.md.
-- ═════════════════════════════════════════════════════════════════════════════
BEGIN;

-- ─────────────────────────────────────────
-- Existing functions, updated
-- ─────────────────────────────────────────
-- Deterministic overdue check (runs even when no model is available).
-- Marks overdue open follow-ups as escalated once and emits follow_up.overdue,
-- which the agent service routes to Nadia.
CREATE OR REPLACE FUNCTION crm.escalate_overdue_follow_ups()
RETURNS INTEGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE n INTEGER := 0; f RECORD;
BEGIN
  FOR f IN
    UPDATE crm.follow_ups SET escalated_at = now()
     WHERE status = 'open' AND due_at < now() AND escalated_at IS NULL
       AND cold_thread_id IS NULL                          -- cold emails have their own list and dates
    RETURNING id, deal_id, lead_id, owner, due_at, version, task_ref
  LOOP
    PERFORM crm.emit('follow_up.overdue', f.deal_id, f.lead_id, f.version,
                     jsonb_build_object('follow_up_id', f.id, 'owner', f.owner, 'due_at', f.due_at, 'escalate_to', 'nadia'),
                     f.task_ref);
    n := n + 1;
  END LOOP;
  RETURN n;
END;
$$;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 9 · Cold email follow-ups (off until an admin switches them on)
--
--   9.1 Settings, calendars and records
--   9.2 Calendar arithmetic in the recipient's time zone
--   9.3 Eligibility: one set of rules for scheduling, drafting, approval and dispatch
--   9.4 State: scheduling, the one next action, closing
--   9.5 Guards on drafts, approvals, sends and follow-ups
--   9.6 What moves a record: accepted sends, replies, automated mail, opt-outs, merges
--   9.7 Operations used by /api/v1/cold-outreach
--   9.8 Pilot and reports
--   9.9 Access
--
-- One cold_threads row is one cold approach to one person. It decides nothing about the lead or
-- deal. Existing leads, drafts and follow-ups are never turned into cold threads by this script.
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────
-- 9.1 · Settings, calendars and records
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.cold_settings (
  id               BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),
  enabled          BOOLEAN NOT NULL DEFAULT false,
  approver_key     TEXT REFERENCES crm.team_members(key),   -- the one person who may approve cold emails
  first_review     INTEGER NOT NULL DEFAULT 4,              -- working days after day 0
  second_review    INTEGER NOT NULL DEFAULT 10,
  archive_after    INTEGER NOT NULL DEFAULT 15,
  reconsider_after INTEGER NOT NULL DEFAULT 90,
  observe_days     INTEGER NOT NULL DEFAULT 20,             -- pilot window
  second_gap       INTEGER NOT NULL DEFAULT 6 CHECK (second_gap >= 6),    -- after the accepted first follow-up
  archive_gap      INTEGER NOT NULL DEFAULT 5 CHECK (archive_gap >= 5),   -- after the last accepted email
  max_emails       INTEGER NOT NULL DEFAULT 3 CHECK (max_emails BETWEEN 1 AND 3),
  send_from        TIME NOT NULL DEFAULT '09:00',
  send_until       TIME NOT NULL DEFAULT '16:00',
  version          INTEGER NOT NULL DEFAULT 1,
  updated_by       TEXT,
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (first_review >= 1 AND first_review < second_review AND second_review < archive_after AND archive_after < reconsider_after),
  CHECK (observe_days >= archive_after),
  CHECK (send_from < send_until),
  CHECK (NOT enabled OR approver_key IS NOT NULL)
);
INSERT INTO crm.cold_settings (id) VALUES (true) ON CONFLICT DO NOTHING;

-- Working days per country. Without a row, or past covered_through, dates are not trusted and the
-- record goes to a person. hold_reason stops a market until an admin clears it.
CREATE TABLE IF NOT EXISTS crm.cold_calendars (
  country         TEXT PRIMARY KEY CHECK (country ~ '^[A-Z]{2}$'),
  weekend         INTEGER[] NOT NULL DEFAULT '{6,7}' CHECK (weekend <@ ARRAY[1,2,3,4,5,6,7] AND cardinality(weekend) < 7),
  covered_from    DATE,
  covered_through DATE,
  hold_reason     TEXT,
  updated_by      TEXT,
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE TABLE IF NOT EXISTS crm.cold_holidays (
  country TEXT NOT NULL REFERENCES crm.cold_calendars(country) ON DELETE CASCADE,
  day     DATE NOT NULL,
  name    TEXT NOT NULL,
  PRIMARY KEY (country, day)
);
INSERT INTO crm.cold_calendars (country, hold_reason) VALUES
  ('US', 'commercial email to the US needs our physical postal address, which has not been provided'),
  ('DE', 'Germany generally needs prior consent for cold email')
ON CONFLICT DO NOTHING;

-- contact_id, company_id, lead_id and deal_id have no foreign key: merges delete rows and the
-- history has to survive them. crm.cold_on_merge moves the ids.
CREATE TABLE IF NOT EXISTS crm.cold_threads (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id           UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  contact_id        UUID NOT NULL,
  company_id        UUID,
  lead_id           UUID,
  deal_id           UUID,
  owner             TEXT NOT NULL REFERENCES crm.team_members(key),
  segment           TEXT NOT NULL CHECK (segment IN
                      ('bank_fintech', 'integrator_id', 'agency_overseas', 'startup_sme', 'public_institution')),
  country           TEXT CHECK (country ~ '^[A-Z]{2}$'),
  time_zone         TEXT,
  signal            TEXT NOT NULL,                         -- the verified, work-related reason to write
  signal_url        TEXT NOT NULL CHECK (signal_url ~ '^https?://'),
  permitted_route   TEXT,                                  -- public institutions: why we may write to this person
  -- proposed: Bisma has not reviewed the designation. active: one next action. paused: a person decides.
  -- archived: no response. stopped: ended for the reason in reason_code.
  status            TEXT NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'active', 'paused', 'archived', 'stopped')),
  reason_code       TEXT,
  reason            TEXT,
  next_step         TEXT CHECK (next_step IN ('first_email', 'day4', 'day10', 'archive')),
  next_at           TIMESTAMPTZ,
  postponed_until   TIMESTAMPTZ,
  resume_at         TIMESTAMPTZ,                           -- out of office until
  address           TEXT,                                  -- where the accepted first email went
  subject           TEXT,
  provider_account  TEXT,
  first_message_id  TEXT,
  last_message_id   TEXT,
  day0_at           TIMESTAMPTZ,
  day0_date         DATE,                                  -- local date of the recipient
  followup1_at      TIMESTAMPTZ,
  followup2_at      TIMESTAMPTZ,
  last_accepted_at  TIMESTAMPTZ,
  accepted_count    INTEGER NOT NULL DEFAULT 0,
  day4_outcome      TEXT CHECK (day4_outcome IN ('accepted', 'skipped')),
  day10_outcome     TEXT CHECK (day10_outcome IN ('accepted', 'skipped', 'holdout')),
  skip_reason       TEXT,
  assessment        JSONB,                                 -- the day 10 review, made before any pilot assignment
  replied_at        TIMESTAMPTZ,
  reply_reviewed_at TIMESTAMPTZ,
  late_reply_at     TIMESTAMPTZ,
  archived_at       TIMESTAMPTZ,
  reconsider_at     TIMESTAMPTZ,
  previous_id       UUID REFERENCES crm.cold_threads(id) ON DELETE SET NULL,
  designated_by     TEXT NOT NULL,
  confirmed_by      TEXT,
  confirmed_at      TIMESTAMPTZ,
  version           INTEGER NOT NULL DEFAULT 1,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (lead_id IS NOT NULL OR deal_id IS NOT NULL),
  CHECK (status NOT IN ('paused', 'archived', 'stopped') OR reason_code IS NOT NULL),
  CHECK (accepted_count BETWEEN 0 AND 3)
);
-- One live pursuit per person, whoever starts it.
CREATE UNIQUE INDEX IF NOT EXISTS cold_threads_live_contact_idx
  ON crm.cold_threads (contact_id) WHERE status IN ('proposed', 'active', 'paused');
CREATE INDEX IF NOT EXISTS cold_threads_due_idx     ON crm.cold_threads (next_at) WHERE status = 'active';
CREATE INDEX IF NOT EXISTS cold_threads_lead_idx    ON crm.cold_threads (lead_id);
CREATE INDEX IF NOT EXISTS cold_threads_company_idx ON crm.cold_threads (company_id);
DROP TRIGGER IF EXISTS cold_threads_bump_version ON crm.cold_threads;
CREATE TRIGGER cold_threads_bump_version BEFORE UPDATE ON crm.cold_threads
  FOR EACH ROW EXECUTE FUNCTION crm.bump_version();

ALTER TABLE crm.sales_drafts ADD COLUMN IF NOT EXISTS cold_thread_id UUID REFERENCES crm.cold_threads(id) ON DELETE SET NULL;
ALTER TABLE crm.sales_drafts ADD COLUMN IF NOT EXISTS cold_step TEXT;
-- One draft per step. A second worker gets a conflict.
CREATE UNIQUE INDEX IF NOT EXISTS sales_drafts_cold_step_idx
  ON crm.sales_drafts (cold_thread_id, cold_step) WHERE cold_thread_id IS NOT NULL AND status NOT IN ('cancelled', 'rejected');
-- { "signal", "signal_url", "whats_new", "why_now" }: for the approver, never for the buyer.
ALTER TABLE crm.sales_draft_revisions ADD COLUMN IF NOT EXISTS cold_rationale JSONB;
-- The accepted message this revision answers in its own thread. Set by the CRM.
ALTER TABLE crm.sales_draft_revisions ADD COLUMN IF NOT EXISTS in_reply_to TEXT;

ALTER TABLE crm.follow_ups ADD COLUMN IF NOT EXISTS cold_thread_id UUID REFERENCES crm.cold_threads(id) ON DELETE CASCADE;
ALTER TABLE crm.follow_ups ADD COLUMN IF NOT EXISTS cold_step TEXT;
CREATE UNIQUE INDEX IF NOT EXISTS follow_ups_cold_open_idx
  ON crm.follow_ups (cold_thread_id) WHERE cold_thread_id IS NOT NULL AND status IN ('open', 'paused');

-- Mail that says something about a thread. Ids and kinds only: no text and no address.
CREATE TABLE IF NOT EXISTS crm.cold_mail_events (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  thread_id           UUID NOT NULL REFERENCES crm.cold_threads(id) ON DELETE CASCADE,
  kind                TEXT NOT NULL CHECK (kind IN ('reply', 'opt_out', 'auto_reply', 'bounce', 'delivery_problem', 'complaint')),
  provider_message_id TEXT NOT NULL,
  occurred_at         TIMESTAMPTZ NOT NULL,
  return_on           DATE,
  recorded_by         TEXT NOT NULL,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (thread_id, kind, provider_message_id)
);

CREATE TABLE IF NOT EXISTS crm.cold_pilots (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  segment    TEXT NOT NULL,
  started_by TEXT NOT NULL,
  started_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  ended_at   TIMESTAMPTZ
);
CREATE UNIQUE INDEX IF NOT EXISTS cold_pilots_one_open_idx ON crm.cold_pilots ((true)) WHERE ended_at IS NULL;
-- A company is assigned once, for good. Group A gets no day 10 email, group B may.
CREATE TABLE IF NOT EXISTS crm.cold_pilot_assignments (
  company_id     UUID PRIMARY KEY,
  pilot_id       UUID NOT NULL REFERENCES crm.cold_pilots(id) ON DELETE CASCADE,
  thread_id      UUID REFERENCES crm.cold_threads(id) ON DELETE SET NULL,
  arm            TEXT NOT NULL CHECK (arm IN ('A', 'B')),
  day0_at        TIMESTAMPTZ NOT NULL,
  window_end     TIMESTAMPTZ NOT NULL,
  calendar_known BOOLEAN NOT NULL,
  assigned_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ─────────────────────────────────────────
-- 9.2 · Calendar arithmetic
-- ─────────────────────────────────────────
-- The clock of this part. Tests replace this function to move time.
CREATE OR REPLACE FUNCTION crm.cold_now()
RETURNS TIMESTAMPTZ LANGUAGE sql STABLE AS $$ SELECT now() $$;

CREATE OR REPLACE FUNCTION crm.cold_enabled()
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT coalesce((SELECT enabled FROM crm.cold_settings), false);
$$;

CREATE OR REPLACE FUNCTION crm.cold_working_day(p_country TEXT, p_day DATE)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
  SELECT extract(isodow FROM p_day)::INTEGER <> ALL (coalesce((SELECT weekend FROM crm.cold_calendars WHERE country = p_country), '{6,7}'))
     AND NOT EXISTS (SELECT 1 FROM crm.cold_holidays WHERE country = p_country AND day = p_day);
$$;

-- The p_n-th working day after p_from. p_from itself is day 0, also when it is a holiday.
CREATE OR REPLACE FUNCTION crm.cold_add_days(p_country TEXT, p_from DATE, p_n INTEGER)
RETURNS DATE LANGUAGE plpgsql STABLE AS $$
DECLARE d DATE := p_from; n INTEGER := 0;
BEGIN
  WHILE n < p_n LOOP
    d := d + 1;
    IF d > p_from + 1000 THEN RAISE EXCEPTION 'the calendar of % has too few working days', p_country USING ERRCODE = 'check_violation'; END IF;
    IF crm.cold_working_day(p_country, d) THEN n := n + 1; END IF;
  END LOOP;
  RETURN d;
END;
$$;

-- Why dates between p_from and p_to cannot be trusted (NULL = they can).
CREATE OR REPLACE FUNCTION crm.cold_calendar_gap(p_country TEXT, p_from DATE, p_to DATE)
RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT CASE
    WHEN p_country IS NULL THEN 'the country of the recipient is unknown'
    WHEN c.country IS NULL OR c.covered_through IS NULL THEN 'no holiday calendar for ' || p_country
    WHEN coalesce(c.covered_from, p_from) > p_from THEN 'the ' || p_country || ' holiday calendar starts on ' || c.covered_from
    WHEN c.covered_through < p_to THEN 'the ' || p_country || ' holiday calendar ends on ' || c.covered_through
  END FROM (SELECT 1) one LEFT JOIN crm.cold_calendars c ON c.country = p_country;
$$;

CREATE OR REPLACE FUNCTION crm.cold_valid_zone(p_zone TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
  -- Abbreviations and fixed offsets are not places, so they are refused.
  SELECT coalesce(p_zone ~ '^[A-Z][A-Za-z_]+(/[A-Za-z0-9_+-]+)+$' AND p_zone !~ '^(Etc|posix|right)/'
                  AND EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = p_zone), false);
$$;

-- The first moment at or after p_from that is a working day and inside safe hours for the recipient.
CREATE OR REPLACE FUNCTION crm.cold_send_slot(p_country TEXT, p_zone TEXT, p_from TIMESTAMPTZ)
RETURNS TIMESTAMPTZ LANGUAGE plpgsql STABLE AS $$
DECLARE
  s   crm.cold_settings%ROWTYPE;
  l   TIMESTAMP := p_from AT TIME ZONE p_zone;
  d   DATE := l::DATE;
BEGIN
  SELECT * INTO s FROM crm.cold_settings;
  IF crm.cold_working_day(p_country, d) AND l::TIME < s.send_until THEN
    RETURN greatest(p_from, (d + s.send_from) AT TIME ZONE p_zone);
  END IF;
  RETURN (crm.cold_add_days(p_country, d, 1) + s.send_from) AT TIME ZONE p_zone;
END;
$$;

-- ─────────────────────────────────────────
-- 9.3 · Eligibility
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.current_record(p_entity TEXT, p_id UUID)
RETURNS UUID LANGUAGE sql STABLE AS $$
  WITH RECURSIVE chain(id, depth) AS (
    SELECT p_id, 0
    UNION ALL
    SELECT a.kept_id, c.depth + 1 FROM chain c JOIN crm.record_aliases a ON a.entity = p_entity AND a.merged_id = c.id WHERE c.depth < 20
  )
  SELECT id FROM chain ORDER BY depth DESC LIMIT 1;
$$;

-- Why we do not know which company this is (NULL = we do).
CREATE OR REPLACE FUNCTION crm.cold_company_doubt(p_company UUID)
RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT CASE
    WHEN p_company IS NULL OR c.id IS NULL THEN 'the contact has no company'
    WHEN EXISTS (SELECT 1 FROM crm.duplicate_reviews WHERE entity = 'company' AND status = 'open' AND c.id IN (record_a, record_b)) THEN
      'the company is in an open duplicate review'
    WHEN EXISTS (SELECT 1 FROM crm.companies o WHERE o.id <> c.id AND (o.normalized_domain = c.normalized_domain OR lower(trim(o.name)) = lower(trim(c.name)))
                    AND NOT EXISTS (SELECT 1 FROM crm.duplicate_reviews r WHERE r.entity = 'company' AND r.status = 'distinct'
                                       AND c.id IN (r.record_a, r.record_b) AND o.id IN (r.record_a, r.record_b))) THEN
      'another company has the same name or domain'
  END FROM (SELECT 1) one LEFT JOIN crm.companies c ON c.id = crm.current_record('company', p_company);
$$;

-- Everyone in the CRM behind an address, following merges.
CREATE OR REPLACE FUNCTION crm.cold_people(p_contact UUID, p_address TEXT)
RETURNS UUID[] LANGUAGE sql STABLE AS $$
  SELECT array_agg(DISTINCT id) FROM (
    SELECT crm.current_record('contact', p_contact) AS id
    UNION SELECT id FROM crm.contacts WHERE normalized_email = lower(trim(p_address))
    UNION SELECT crm.current_record('contact', merged_id) FROM crm.record_aliases
           WHERE entity = 'contact' AND snapshot->>'normalized_email' = lower(trim(p_address))) p
   WHERE id IS NOT NULL;
$$;

-- Why this person may not be pursued by cold email (NULL = they may). Says nothing about timing.
CREATE OR REPLACE FUNCTION crm.cold_ineligible(t crm.cold_threads)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  c       crm.contacts%ROWTYPE;
  l       crm.leads%ROWTYPE;
  v_deal  UUID := t.deal_id;
  v_since TIMESTAMPTZ := coalesce(t.reply_reviewed_at, '-infinity');
  v_people UUID[];
  v_co    UUID;
  v       TEXT;
BEGIN
  IF NOT crm.cold_enabled() THEN RETURN 'cold email follow-ups are switched off'; END IF;
  SELECT * INTO c FROM crm.contacts WHERE id = crm.current_record('contact', t.contact_id);
  IF c.id IS NULL THEN RETURN 'the contact no longer exists'; END IF;
  IF coalesce(c.normalized_email, '') !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$' THEN RETURN 'the contact has no usable email address'; END IF;
  IF t.address IS NOT NULL AND t.address <> c.normalized_email THEN RETURN 'the email address changed since the first email'; END IF;
  v_people := crm.cold_people(c.id, c.normalized_email);
  IF EXISTS (SELECT 1 FROM unnest(v_people) p WHERE crm.contact_suppressed(p, 'email'))
     OR EXISTS (SELECT 1 FROM crm.record_aliases WHERE entity = 'contact' AND snapshot->>'normalized_email' = c.normalized_email
                   AND (snapshot->>'do_not_contact')::BOOLEAN AND coalesce(snapshot->>'dnc_scope', 'all') IN ('all', 'email')) THEN
    RETURN 'the contact opted out';
  END IF;

  SELECT * INTO l FROM crm.leads WHERE id = crm.resolve_lead(coalesce(t.lead_id, (SELECT lead_id FROM crm.deals WHERE id = t.deal_id)));
  IF t.lead_id IS NOT NULL AND l.id IS NULL THEN RETURN 'the lead no longer exists'; END IF;
  v_deal := coalesce(v_deal, l.deal_id);
  IF l.id IS NOT NULL THEN
    IF l.origin = 'inbound' OR l.source_type IN ('inbound', 'referral', 'marketplace', 'procurement', 'forwarded_brief') THEN
      RETURN 'a ' || replace(CASE WHEN l.origin = 'inbound' THEN 'inbound' ELSE l.source_type END, '_', ' ') || ' lead is not a cold approach';
    END IF;
    IF l.acquisition_channel IN ('referral', 'website', 'marketplace', 'procurement') THEN
      RETURN 'a lead that came through ' || l.acquisition_channel || ' is not a cold approach';
    END IF;
    IF EXISTS (SELECT 1 FROM crm.lead_evidence WHERE lead_id = l.id AND kind IN ('tender_notice', 'buyer_brief', 'conversation')) THEN
      RETURN 'this lead rests on a tender, a buyer brief or a conversation, which have their own route';
    END IF;
    IF l.status = 'skipped' THEN RETURN 'the lead was skipped'; END IF;
  END IF;
  IF v_deal IS NOT NULL THEN
    SELECT stage INTO v FROM crm.deals WHERE id = v_deal;
    IF v IS NULL THEN RETURN 'the deal no longer exists'; END IF;
    IF v NOT IN ('New', 'Qualified', 'Contacted') THEN RETURN 'the deal is at ' || v; END IF;
  END IF;
  -- Anything real going on with this person or their company ends the cold approach.
  v_co := crm.current_record('company', coalesce(t.company_id, c.company_id));
  IF EXISTS (SELECT 1 FROM crm.deals d WHERE (d.contact_id = ANY (v_people) OR d.company_id = v_co)
                AND d.stage IN ('Discovery', 'Solution review', 'Proposal sent', 'Negotiation', 'Won'))
     OR EXISTS (SELECT 1 FROM crm.proposals p JOIN crm.deals d ON d.id = p.deal_id WHERE d.contact_id = ANY (v_people) OR d.id = v_deal) THEN
    RETURN 'there is an active discussion, proposal or delivery with this buyer';
  END IF;
  IF t.replied_at > v_since OR EXISTS (
       SELECT 1 FROM crm.activities a WHERE a.created_at > v_since
          AND (a.kind = 'meeting' OR (a.direction = 'inbound' AND a.kind IN ('email', 'whatsapp', 'call', 'other')))
          AND (a.contact_id = ANY (v_people) OR a.lead_id = l.id OR a.deal_id = v_deal)) THEN
    RETURN 'the buyer has been in contact';
  END IF;
  IF EXISTS (SELECT 1 FROM crm.leads x WHERE x.contact_id = ANY (v_people) AND x.source_type IN ('inbound', 'referral') AND x.created_at > v_since) THEN
    RETURN 'the buyer has an enquiry or a referral';
  END IF;
  IF EXISTS (SELECT 1 FROM crm.cold_threads o WHERE o.id <> t.id AND o.status IN ('proposed', 'active', 'paused')
                AND crm.current_record('contact', o.contact_id) = ANY (v_people) AND (o.created_at, o.id) < (t.created_at, t.id)) THEN
    RETURN 'this person is already in another cold email thread';
  END IF;
  IF t.segment = 'public_institution' AND nullif(trim(t.permitted_route), '') IS NULL THEN
    RETURN 'no permitted contact route is recorded for this public institution';
  END IF;
  IF NOT crm.cold_valid_zone(t.time_zone) THEN RETURN 'the time zone of the recipient is unknown'; END IF;
  SELECT hold_reason INTO v FROM crm.cold_calendars WHERE country = t.country;
  IF v IS NOT NULL THEN RETURN v; END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION crm.cold_open_send(p_thread UUID)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
  SELECT EXISTS (SELECT 1 FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id
                  WHERE d.cold_thread_id = p_thread AND a.state IN ('reserved', 'uncertain'));
$$;

-- The pilot arm that binds this thread's company now, or NULL.
CREATE OR REPLACE FUNCTION crm.cold_arm(p_company UUID)
RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT a.arm FROM crm.cold_pilot_assignments a JOIN crm.cold_pilots p ON p.id = a.pilot_id
   WHERE crm.current_record('company', a.company_id) = crm.current_record('company', p_company)
     AND (p.ended_at IS NULL OR a.window_end > crm.cold_now())
   ORDER BY a.assigned_at LIMIT 1;
$$;

-- Why one revision of a linked draft is refused (NULL = fine). p_sending: the open send attempt is
-- the one being checked right now.
CREATE OR REPLACE FUNCTION crm.cold_revision_reason(
  t crm.cold_threads, p_step TEXT, r crm.sales_draft_revisions, p_sending BOOLEAN DEFAULT false
) RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE why TEXT; v_email TEXT; v_to TEXT;
BEGIN
  IF t.id IS NULL THEN RETURN 'the cold email record no longer exists'; END IF;
  why := crm.cold_ineligible(t);
  IF why IS NOT NULL THEN RETURN why; END IF;
  IF t.status NOT IN ('proposed', 'active') THEN RETURN 'this cold outreach is ' || t.status || coalesce(' (' || t.reason || ')', ''); END IF;
  IF p_step <> 'first_email' AND t.status <> 'active' THEN RETURN 'nobody has confirmed that this is a cold email yet'; END IF;
  IF p_step IS DISTINCT FROM t.next_step OR p_step NOT IN ('first_email', 'day4', 'day10') THEN
    RETURN 'the next step is ' || coalesce(t.next_step, 'nothing') || ', not ' || coalesce(p_step, 'nothing');
  END IF;
  IF NOT p_sending AND crm.cold_open_send(t.id) THEN RETURN 'an earlier send has no clear outcome yet'; END IF;
  IF t.accepted_count >= (SELECT max_emails FROM crm.cold_settings) THEN RETURN 'the limit of accepted emails is reached'; END IF;
  IF r.channel <> 'email' THEN RETURN 'a cold follow-up is an email in the same thread'; END IF;
  SELECT normalized_email INTO v_email FROM crm.contacts WHERE id = crm.current_record('contact', t.contact_id);
  SELECT lower(coalesce(nullif(trim(r.recipients->0->>'address'), ''),
                        (SELECT normalized_email FROM crm.contacts WHERE id = nullif(r.recipients->0->>'contact_id', '')::UUID))) INTO v_to;
  IF jsonb_array_length(r.recipients) <> 1 OR v_to IS DISTINCT FROM v_email THEN RETURN 'a cold email goes to its one contact only'; END IF;
  IF p_step = 'first_email' THEN RETURN NULL; END IF;

  IF t.last_message_id IS NULL THEN RETURN 'the original email thread is unknown'; END IF;
  IF nullif(trim(r.cold_rationale->>'signal'), '') IS NULL OR nullif(trim(r.cold_rationale->>'whats_new'), '') IS NULL
     OR nullif(trim(r.cold_rationale->>'why_now'), '') IS NULL THEN
    RETURN 'a follow-up needs its signal, what is new and why it is appropriate now';
  END IF;
  IF p_step = 'day10' THEN
    IF t.day4_outcome IS DISTINCT FROM 'accepted' THEN RETURN 'there was no accepted first follow-up'; END IF;
    IF NOT coalesce((t.assessment->>'useful')::BOOLEAN, false) THEN RETURN 'the second follow-up has not been reviewed as useful'; END IF;
    IF crm.cold_arm(t.company_id) = 'A' THEN RETURN 'the pilot assigned this company to no second follow-up'; END IF;
  END IF;
  RETURN NULL;
END;
$$;

-- Why a draft outside the cold thread may not go to this person (NULL = it may). It keeps a second
-- agent, lead, address or channel from pursuing someone behind the thread's back. Once the buyer
-- has been in contact the normal rules apply again.
CREATE OR REPLACE FUNCTION crm.cold_parallel_reason(p_draft UUID, r crm.sales_draft_revisions)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d        crm.sales_drafts%ROWTYPE;
  v_people UUID[] := '{}';
  v_lead   UUID;
  v_deal   UUID;
  v_loose  BOOLEAN := false;                               -- a recipient we cannot tie to a contact
  rec      JSONB;
  p        UUID[];
  t        RECORD;
BEGIN
  IF NOT crm.cold_enabled() THEN RETURN NULL; END IF;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft;
  v_lead := crm.resolve_lead(coalesce(d.lead_id, (SELECT lead_id FROM crm.deals WHERE id = d.deal_id)));
  v_deal := coalesce(d.deal_id, (SELECT deal_id FROM crm.leads WHERE id = v_lead));
  FOR rec IN SELECT * FROM jsonb_array_elements(r.recipients) LOOP
    p := crm.cold_people(nullif(rec->>'contact_id', '')::UUID, rec->>'address');
    IF p IS NULL AND r.channel <> 'email' THEN v_loose := true; END IF;
    v_people := v_people || coalesce(p, '{}');
  END LOOP;
  FOR t IN SELECT x.*, (x.lead_id = v_lead OR x.deal_id = v_deal) IS TRUE AS same FROM crm.cold_threads x
            WHERE x.replied_at IS NULL AND x.reason_code IS DISTINCT FROM 'not_cold'
              AND (crm.current_record('contact', x.contact_id) = ANY (v_people)
                   OR (v_loose AND (x.lead_id = v_lead OR x.deal_id = v_deal))) LOOP
    IF t.status IN ('proposed', 'active', 'paused') THEN
      RETURN 'this person is in a cold email thread; write through it, or stop it first';
    END IF;
    IF t.same AND NOT EXISTS (SELECT 1 FROM crm.cold_threads n WHERE n.previous_id = t.id)
       AND NOT EXISTS (SELECT 1 FROM crm.deals WHERE id = v_deal AND stage NOT IN ('New', 'Qualified', 'Contacted')) THEN
      RETURN 'the cold outreach to this person ended (' || coalesce(t.reason, t.status) || '); an admin decides whether to start again';
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;

-- ─────────────────────────────────────────
-- 9.4 · State
-- Every function below locks the thread's drafts first and the thread second.
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.cold_lock(p_id UUID)
RETURNS crm.cold_threads LANGUAGE plpgsql AS $$
DECLARE t crm.cold_threads%ROWTYPE;
BEGIN
  PERFORM 1 FROM crm.sales_drafts WHERE cold_thread_id = p_id ORDER BY id FOR UPDATE;
  SELECT * INTO t FROM crm.cold_threads WHERE id = p_id FOR UPDATE;
  IF t.id IS NULL THEN RAISE EXCEPTION 'cold outreach record not found' USING ERRCODE = 'no_data_found'; END IF;
  RETURN t;
END;
$$;

CREATE OR REPLACE FUNCTION crm.cold_log(t crm.cold_threads, p_actor TEXT, p_action TEXT, p_changes JSONB DEFAULT NULL, p_reason TEXT DEFAULT NULL)
RETURNS VOID LANGUAGE sql AS $$
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes, reason)
  VALUES (p_actor, 'cold_thread', t.id::TEXT, p_action,
          jsonb_strip_nulls(jsonb_build_object('status', t.status, 'step', t.next_step, 'reason_code', t.reason_code, 'next_at', t.next_at)) || coalesce(p_changes, '{}'),
          p_reason);
$$;

-- The thread decides; one follow-up shows its next action next to the team's other work.
CREATE OR REPLACE FUNCTION crm.cold_sync_action(p_id UUID)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  t crm.cold_threads%ROWTYPE;
  f crm.follow_ups%ROWTYPE;
  v_deal UUID;
  v_draft UUID;
  v_want BOOLEAN;
BEGIN
  SELECT * INTO t FROM crm.cold_threads WHERE id = p_id;
  SELECT * INTO f FROM crm.follow_ups WHERE cold_thread_id = p_id AND status IN ('open', 'paused') FOR UPDATE;
  v_want := t.status IN ('active', 'paused') AND t.next_step IN ('day4', 'day10', 'archive') AND t.next_at IS NOT NULL;
  IF f.id IS NOT NULL AND (NOT v_want OR f.cold_step IS DISTINCT FROM t.next_step) THEN
    UPDATE crm.follow_ups SET status = 'done', completion_evidence = 'cold outreach: ' || coalesce(t.reason, 'moved on to ' || coalesce(t.next_step, t.status))
     WHERE id = f.id;
    f := NULL;
  END IF;
  IF NOT v_want THEN RETURN; END IF;
  SELECT id INTO v_draft FROM crm.sales_drafts
   WHERE cold_thread_id = p_id AND cold_step = t.next_step AND status NOT IN ('cancelled', 'rejected', 'sent') LIMIT 1;
  IF f.id IS NULL THEN
    -- A pause without a scheduled action has nothing to hold open.
    SELECT coalesce(t.deal_id, l.deal_id) INTO v_deal FROM (SELECT 1) one LEFT JOIN crm.leads l ON l.id = t.lead_id;
    INSERT INTO crm.follow_ups (user_id, deal_id, lead_id, contact_id, action, kind, owner, due_at, time_zone, status, status_reason,
                                draft_id, cold_thread_id, cold_step)
    VALUES (t.user_id, v_deal, t.lead_id, t.contact_id,
            CASE t.next_step WHEN 'day4' THEN 'Cold email: prepare the first follow-up'
                             WHEN 'day10' THEN 'Cold email: review whether a second follow-up is useful'
                             ELSE 'Cold email: archive if there is still no response' END,
            'outreach', t.owner, t.next_at, coalesce(t.time_zone, 'Asia/Jakarta'),
            CASE t.status WHEN 'paused' THEN 'paused' ELSE 'open' END, CASE t.status WHEN 'paused' THEN coalesce(t.reason, 'paused') END,
            v_draft, p_id, t.next_step);
  ELSE
    UPDATE crm.follow_ups SET status = CASE t.status WHEN 'paused' THEN 'paused' ELSE 'open' END,
           status_reason = CASE t.status WHEN 'paused' THEN coalesce(t.reason, 'paused') END,
           due_at = t.next_at, draft_id = v_draft, owner = t.owner, time_zone = coalesce(t.time_zone, time_zone)
     WHERE id = f.id AND (status, status_reason, due_at, draft_id, owner) IS DISTINCT FROM
           (CASE t.status WHEN 'paused' THEN 'paused' ELSE 'open' END, CASE t.status WHEN 'paused' THEN coalesce(t.reason, 'paused') END, t.next_at, v_draft, t.owner);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION crm.cold_emit(p_id UUID)
RETURNS VOID LANGUAGE sql AS $$
  SELECT crm.emit('cold_outreach.updated', t.deal_id, t.lead_id, t.version,
                  jsonb_build_object('cold_thread_id', t.id, 'status', t.status, 'step', t.next_step, 'reason_code', t.reason_code), NULL)
    FROM crm.cold_threads t WHERE t.id = p_id;
$$;

-- Ends or pauses a thread. Ending cancels its unsent drafts; pausing keeps them, but no approval
-- or send gets past crm.cold_revision_reason while the thread is paused.
CREATE OR REPLACE FUNCTION crm.cold_set_status(p_id UUID, p_status TEXT, p_code TEXT, p_reason TEXT, p_actor TEXT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE t crm.cold_threads%ROWTYPE := crm.cold_lock(p_id);
BEGIN
  IF (t.status, t.reason_code) IS NOT DISTINCT FROM (p_status, p_code) THEN RETURN; END IF;
  UPDATE crm.cold_threads SET status = p_status, reason_code = p_code, reason = p_reason,
         next_step = CASE WHEN p_status IN ('archived', 'stopped') THEN NULL ELSE next_step END,
         next_at   = CASE WHEN p_status IN ('archived', 'stopped') THEN NULL ELSE next_at END,
         resume_at = CASE WHEN p_status = 'paused' THEN resume_at END,
         archived_at = CASE WHEN p_status = 'archived' THEN crm.cold_now() ELSE archived_at END
   WHERE id = p_id RETURNING * INTO t;
  IF p_status IN ('archived', 'stopped') THEN
    UPDATE crm.approvals SET status = 'expired', expired_reason = 'cold outreach ended: ' || p_reason
     WHERE status IN ('pending', 'approved') AND draft_id IN (SELECT id FROM crm.sales_drafts WHERE cold_thread_id = p_id AND status <> 'sent');
    UPDATE crm.sales_drafts SET status = 'cancelled' WHERE cold_thread_id = p_id AND status NOT IN ('sent', 'cancelled', 'rejected');
  END IF;
  PERFORM crm.cold_sync_action(p_id);
  PERFORM crm.cold_log(t, p_actor, p_status, NULL, p_reason);
  PERFORM crm.cold_emit(p_id);
END;
$$;

-- Works out the next step and its date from what really happened. Late work moves later dates
-- forward: every date also keeps its distance from the last accepted email.
CREATE OR REPLACE FUNCTION crm.cold_schedule(p_id UUID, p_actor TEXT DEFAULT 'system')
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  t crm.cold_threads%ROWTYPE := crm.cold_lock(p_id);
  s crm.cold_settings%ROWTYPE;
  v_step TEXT;
  d DATE;
  v_at TIMESTAMPTZ;
  why TEXT;
BEGIN
  IF t.status NOT IN ('proposed', 'active', 'paused') OR t.day0_at IS NULL THEN RETURN; END IF;
  SELECT * INTO s FROM crm.cold_settings;
  v_step := CASE WHEN t.day4_outcome IS NULL AND t.accepted_count < s.max_emails THEN 'day4'
                 WHEN t.day4_outcome = 'accepted' AND t.day10_outcome IS NULL AND t.accepted_count < s.max_emails THEN 'day10'
                 ELSE 'archive' END;
  IF NOT crm.cold_valid_zone(t.time_zone) OR t.country IS NULL THEN
    UPDATE crm.cold_threads SET next_step = v_step, next_at = crm.cold_now() WHERE id = p_id;
    IF t.status = 'active' THEN PERFORM crm.cold_set_status(p_id, 'paused', 'location', 'the country or time zone of the recipient is unknown', p_actor); END IF;
    RETURN;
  END IF;
  t.day0_date := (t.day0_at AT TIME ZONE t.time_zone)::DATE;
  d := CASE v_step
    WHEN 'day4' THEN crm.cold_add_days(t.country, t.day0_date, s.first_review)
    WHEN 'day10' THEN greatest(crm.cold_add_days(t.country, t.day0_date, s.second_review),
                               crm.cold_add_days(t.country, (t.followup1_at AT TIME ZONE t.time_zone)::DATE, s.second_gap))
    ELSE greatest(crm.cold_add_days(t.country, t.day0_date, s.archive_after),
                  crm.cold_add_days(t.country, (t.last_accepted_at AT TIME ZONE t.time_zone)::DATE, s.archive_gap)) END;
  v_at := (d + s.send_from) AT TIME ZONE t.time_zone;
  IF v_step IS NOT DISTINCT FROM t.next_step THEN v_at := greatest(v_at, t.postponed_until); ELSE t.postponed_until := NULL; END IF;
  UPDATE crm.cold_threads SET next_step = v_step, next_at = v_at, day0_date = t.day0_date, postponed_until = t.postponed_until WHERE id = p_id;
  why := crm.cold_calendar_gap(t.country, t.day0_date, d);
  IF why IS NOT NULL AND t.status = 'active' THEN
    PERFORM crm.cold_set_status(p_id, 'paused', 'calendar', why || ', so the date is not certain', p_actor);
  ELSE
    PERFORM crm.cold_sync_action(p_id);
  END IF;
END;
$$;

-- ─────────────────────────────────────────
-- 9.5 · Guards
-- They run for the API, the dashboard and any older worker alike. Triggers named *_cold.
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.cold_guard_draft()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE t crm.cold_threads%ROWTYPE;
BEGIN
  IF TG_OP = 'INSERT' THEN
    IF NEW.cold_thread_id IS NULL THEN NEW.cold_step := NULL; RETURN NEW; END IF;
    SELECT * INTO t FROM crm.cold_threads WHERE id = NEW.cold_thread_id;
    IF t.id IS NULL THEN RAISE EXCEPTION 'cold outreach record not found' USING ERRCODE = 'no_data_found'; END IF;
    IF (NEW.lead_id IS NOT NULL AND NEW.lead_id IS DISTINCT FROM t.lead_id) OR (NEW.deal_id IS NOT NULL AND t.deal_id IS NOT NULL AND NEW.deal_id <> t.deal_id) THEN
      RAISE EXCEPTION 'the draft and the cold outreach record belong to different opportunities' USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.owner <> t.owner THEN RAISE EXCEPTION 'this cold outreach belongs to %', t.owner USING ERRCODE = 'check_violation'; END IF;
    NEW.lead_id := coalesce(NEW.lead_id, t.lead_id);
    NEW.deal_id := coalesce(NEW.deal_id, t.deal_id, (SELECT deal_id FROM crm.leads WHERE id = t.lead_id));
    NEW.cold_step := t.next_step;
    RETURN NEW;
  END IF;
  -- Unlinking a draft would take it out from under these rules.
  IF (NEW.cold_thread_id, NEW.cold_step) IS DISTINCT FROM (OLD.cold_thread_id, OLD.cold_step)
     AND current_user IN ('anon', 'authenticated', 'service_role') THEN
    RAISE EXCEPTION 'the link to a cold email thread cannot be edited' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.cold_thread_id IS NOT NULL AND NEW.status = 'sent' AND OLD.status <> 'sent' AND NOT EXISTS (
       SELECT 1 FROM crm.draft_send_attempts WHERE draft_id = NEW.id AND revision = NEW.sent_revision AND state IN ('reserved', 'uncertain')) THEN
    RAISE EXCEPTION 'a cold email is sent only by the coordinator, so its thread and outcome are known' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS sales_drafts_cold ON crm.sales_drafts;
CREATE TRIGGER sales_drafts_cold BEFORE INSERT OR UPDATE ON crm.sales_drafts
  FOR EACH ROW EXECUTE FUNCTION crm.cold_guard_draft();

CREATE OR REPLACE FUNCTION crm.cold_guard_revision()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  t crm.cold_threads%ROWTYPE;
  why TEXT;
BEGIN
  NEW.in_reply_to := NULL;                                 -- only the CRM fills this in
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id;
  IF d.cold_thread_id IS NULL THEN
    NEW.cold_rationale := NULL;
    why := crm.cold_parallel_reason(NEW.draft_id, NEW);
    IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot draft: %', why USING ERRCODE = 'check_violation'; END IF;
    RETURN NEW;
  END IF;
  SELECT * INTO t FROM crm.cold_threads WHERE id = d.cold_thread_id FOR UPDATE;
  -- An edit in the CRM keeps the reasoning it does not change.
  NEW.cold_rationale := coalesce(NEW.cold_rationale,
    (SELECT cold_rationale FROM crm.sales_draft_revisions WHERE draft_id = NEW.draft_id AND revision = NEW.revision - 1));
  IF d.cold_step <> 'first_email' THEN
    IF NEW.revision = 1 AND t.next_at > crm.cold_now() THEN
      RAISE EXCEPTION 'cannot draft: this step is not due until %', t.next_at USING ERRCODE = 'check_violation';
    END IF;
    NEW.in_reply_to := t.last_message_id;
    NEW.subject := CASE WHEN t.subject ~* '^\s*re:' THEN t.subject ELSE 'Re: ' || t.subject END;   -- the real thread, never an invented one
  END IF;
  -- The address is part of what gets approved. A contact alone is not enough to send to.
  IF jsonb_typeof(NEW.recipients) = 'array' AND jsonb_array_length(NEW.recipients) = 1 AND nullif(trim(NEW.recipients->0->>'address'), '') IS NULL THEN
    NEW.recipients := jsonb_build_array(NEW.recipients->0 || jsonb_build_object('address',
      (SELECT nullif(trim(email), '') FROM crm.contacts WHERE id = crm.current_record('contact', t.contact_id))));
    IF NEW.recipients->0->>'address' IS NULL THEN why := 'the recipient has no email address'; END IF;
  END IF;
  why := coalesce(why, crm.cold_revision_reason(t, d.cold_step, NEW));
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot draft: %', why USING ERRCODE = 'check_violation'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS sales_draft_revisions_cold ON crm.sales_draft_revisions;
CREATE TRIGGER sales_draft_revisions_cold BEFORE INSERT ON crm.sales_draft_revisions
  FOR EACH ROW EXECUTE FUNCTION crm.cold_guard_revision();

CREATE OR REPLACE FUNCTION crm.cold_after_revision()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v UUID;
BEGIN
  SELECT cold_thread_id INTO v FROM crm.sales_drafts WHERE id = NEW.draft_id;
  IF v IS NOT NULL THEN PERFORM crm.cold_sync_action(v); END IF;    -- the action shows its draft
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS sales_draft_revisions_cold_after ON crm.sales_draft_revisions;
CREATE TRIGGER sales_draft_revisions_cold_after AFTER INSERT ON crm.sales_draft_revisions
  FOR EACH ROW EXECUTE FUNCTION crm.cold_after_revision();

CREATE OR REPLACE FUNCTION crm.cold_guard_approval()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  r crm.sales_draft_revisions%ROWTYPE;
  t crm.cold_threads%ROWTYPE;
  v_who TEXT;
  why TEXT;
BEGIN
  IF NEW.draft_id IS NULL THEN RETURN NEW; END IF;
  IF TG_OP = 'UPDATE' AND (NEW.status = OLD.status OR NEW.status <> 'approved') THEN RETURN NEW; END IF;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id FOR UPDATE;
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = NEW.draft_id AND revision = NEW.revision;
  IF r.id IS NULL THEN RETURN NEW; END IF;                 -- the older check explains a wrong revision
  IF d.cold_thread_id IS NULL THEN
    why := crm.cold_parallel_reason(d.id, r);
  ELSE
    SELECT * INTO t FROM crm.cold_threads WHERE id = d.cold_thread_id FOR UPDATE;
    why := crm.cold_revision_reason(t, d.cold_step, r);
    SELECT approver_key INTO v_who FROM crm.cold_settings;
    IF why IS NULL AND TG_OP = 'UPDATE' AND NEW.decided_by IS DISTINCT FROM v_who THEN
      RAISE EXCEPTION 'only % approves cold emails', v_who USING ERRCODE = 'insufficient_privilege';
    END IF;
  END IF;
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot approve: %', why USING ERRCODE = 'check_violation'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS approvals_cold ON crm.approvals;
CREATE TRIGGER approvals_cold BEFORE INSERT OR UPDATE OF status ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.cold_guard_approval();

-- A rejected draft is a decision not to send this step. The next draft is never asked for again.
CREATE OR REPLACE FUNCTION crm.cold_after_approval()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE d crm.sales_drafts%ROWTYPE;
BEGIN
  IF NEW.status = 'rejected' AND OLD.status = 'pending' AND NEW.draft_id IS NOT NULL THEN
    SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id;
    IF d.cold_thread_id IS NOT NULL THEN
      PERFORM crm.cold_skip(d.cold_thread_id, 'the draft was rejected' || coalesce(': ' || nullif(trim(NEW.comment), ''), ''), NEW.decided_by);
    END IF;
  END IF;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS approvals_cold_after ON crm.approvals;
CREATE TRIGGER approvals_cold_after AFTER UPDATE OF status ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.cold_after_approval();

-- Runs when a send is reserved and again right before every attempt (checked_at).
CREATE OR REPLACE FUNCTION crm.cold_guard_send()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  r crm.sales_draft_revisions%ROWTYPE;
  t crm.cold_threads%ROWTYPE;
  why TEXT;
  v_slot TIMESTAMPTZ;
BEGIN
  IF NEW.state <> 'reserved' THEN RETURN NEW; END IF;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id;
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = NEW.draft_id AND revision = NEW.revision;
  IF d.cold_thread_id IS NULL THEN
    why := crm.cold_parallel_reason(d.id, r);
    IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;
    RETURN NEW;
  END IF;
  SELECT * INTO t FROM crm.cold_threads WHERE id = d.cold_thread_id FOR UPDATE;
  why := crm.cold_revision_reason(t, d.cold_step, r, true);
  IF why IS NULL AND NOT EXISTS (SELECT 1 FROM crm.approvals a JOIN crm.cold_settings s ON s.approver_key = a.decided_by
                                  WHERE a.draft_id = d.id AND a.revision = NEW.revision AND a.status = 'approved') THEN
    why := 'the person who approves cold emails has not approved this revision';
  END IF;
  IF why IS NULL AND t.provider_account IS NOT NULL AND lower(t.provider_account) <> lower(NEW.provider_account) THEN
    why := 'the thread was started from another address';
  END IF;
  IF why IS NULL AND r.in_reply_to IS DISTINCT FROM (CASE WHEN d.cold_step <> 'first_email' THEN t.last_message_id END) THEN
    why := 'the draft does not answer the last email of this thread';
  END IF;
  IF why IS NULL THEN why := crm.cold_calendar_gap(t.country, (crm.cold_now() AT TIME ZONE t.time_zone)::DATE, (crm.cold_now() AT TIME ZONE t.time_zone)::DATE); END IF;
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;
  -- Allowed, but not now. PT425 tells the coordinator to keep the approval and ask again then.
  v_slot := crm.cold_send_slot(t.country, t.time_zone, greatest(crm.cold_now(), t.next_at));
  IF v_slot > crm.cold_now() THEN
    RAISE EXCEPTION 'too early to send: it is outside working hours for the recipient or before the planned date'
      USING ERRCODE = 'PT425', DETAIL = to_char(v_slot AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"');
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS draft_send_attempts_cold ON crm.draft_send_attempts;
CREATE TRIGGER draft_send_attempts_cold BEFORE INSERT OR UPDATE OF checked_at ON crm.draft_send_attempts
  FOR EACH ROW EXECUTE FUNCTION crm.cold_guard_send();

-- The action of a thread changes with the thread. Pausing or cancelling by another rule (a reply,
-- an opt-out) still works, and so does closing it when its draft is confirmed sent.
CREATE OR REPLACE FUNCTION crm.cold_guard_follow_up()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF current_user NOT IN ('anon', 'authenticated', 'service_role') OR pg_trigger_depth() > 1 THEN RETURN NEW; END IF;
  IF TG_OP = 'INSERT' THEN
    IF NEW.cold_thread_id IS NULL AND NEW.cold_step IS NULL THEN RETURN NEW; END IF;
  ELSE
    IF (NEW.cold_thread_id, NEW.cold_step) IS NOT DISTINCT FROM (OLD.cold_thread_id, OLD.cold_step) AND (OLD.cold_thread_id IS NULL
        OR (NEW.status, NEW.due_at, NEW.owner, NEW.draft_id, NEW.kind) IS NOT DISTINCT FROM (OLD.status, OLD.due_at, OLD.owner, OLD.draft_id, OLD.kind)
        OR (NEW.status = 'done' AND EXISTS (SELECT 1 FROM crm.sales_drafts WHERE id = OLD.draft_id AND status = 'sent'))) THEN
      RETURN NEW;
    END IF;
  END IF;
  RAISE EXCEPTION 'change this from the cold outreach list: it is the next step of a cold email thread' USING ERRCODE = 'check_violation';
END;
$$;
DROP TRIGGER IF EXISTS follow_ups_cold ON crm.follow_ups;
CREATE TRIGGER follow_ups_cold BEFORE INSERT OR UPDATE ON crm.follow_ups
  FOR EACH ROW EXECUTE FUNCTION crm.cold_guard_follow_up();

-- ─────────────────────────────────────────
-- 9.6 · What moves a thread
-- ─────────────────────────────────────────
-- Only an accepted send starts or advances the clock. Facts are counted from the attempts, so a
-- repeated finalization changes nothing.
CREATE OR REPLACE FUNCTION crm.cold_after_send()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  t crm.cold_threads%ROWTYPE;
  v_subject TEXT;
BEGIN
  IF NEW.state = OLD.state THEN RETURN NULL; END IF;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id;
  IF d.cold_thread_id IS NULL THEN RETURN NULL; END IF;
  t := crm.cold_lock(d.cold_thread_id);
  IF NEW.state = 'uncertain' THEN
    IF t.status = 'active' THEN PERFORM crm.cold_set_status(t.id, 'paused', 'send_uncertain', 'nobody knows yet whether the last email left', 'system'); END IF;
    RETURN NULL;
  END IF;
  IF NEW.state = 'accepted' THEN
    SELECT subject INTO v_subject FROM crm.sales_draft_revisions WHERE draft_id = d.id AND revision = NEW.revision;
    UPDATE crm.cold_threads SET
      accepted_count   = (SELECT count(*) FROM crm.draft_send_attempts a JOIN crm.sales_drafts x ON x.id = a.draft_id
                           WHERE x.cold_thread_id = t.id AND a.state = 'accepted'),
      day0_at          = CASE WHEN d.cold_step = 'first_email' THEN coalesce(day0_at, NEW.finalized_at) ELSE day0_at END,
      address          = CASE WHEN d.cold_step = 'first_email' THEN coalesce(address, NEW.recipients[1]) ELSE address END,
      subject          = CASE WHEN d.cold_step = 'first_email' THEN coalesce(subject, v_subject, '') ELSE subject END,
      first_message_id = coalesce(first_message_id, NEW.provider_message_id),
      provider_account = coalesce(provider_account, NEW.provider_account),
      followup1_at     = CASE WHEN d.cold_step = 'day4' THEN coalesce(followup1_at, NEW.finalized_at) ELSE followup1_at END,
      followup2_at     = CASE WHEN d.cold_step = 'day10' THEN coalesce(followup2_at, NEW.finalized_at) ELSE followup2_at END,
      day4_outcome     = CASE WHEN d.cold_step = 'day4' THEN 'accepted' ELSE day4_outcome END,
      day10_outcome    = CASE WHEN d.cold_step = 'day10' THEN 'accepted' ELSE day10_outcome END,
      last_accepted_at = NEW.finalized_at, last_message_id = NEW.provider_message_id
     WHERE id = t.id RETURNING * INTO t;
    PERFORM crm.cold_log(t, NEW.actor, 'email_accepted', jsonb_build_object('email', d.cold_step, 'draft_id', d.id, 'revision', NEW.revision));
  END IF;
  IF t.status = 'paused' AND t.reason_code = 'send_uncertain' THEN
    UPDATE crm.cold_threads SET status = CASE WHEN confirmed_at IS NULL THEN 'proposed' ELSE 'active' END, reason_code = NULL, reason = NULL WHERE id = t.id;
  END IF;
  PERFORM crm.cold_schedule(t.id);
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS draft_send_attempts_cold_after ON crm.draft_send_attempts;
CREATE TRIGGER draft_send_attempts_cold_after AFTER UPDATE OF state ON crm.draft_send_attempts
  FOR EACH ROW EXECUTE FUNCTION crm.cold_after_send();

-- Threads that a message about this contact, lead or deal belongs to, following merges and conversions.
CREATE OR REPLACE FUNCTION crm.cold_threads_of(p_contact UUID, p_lead UUID, p_deal UUID)
RETURNS SETOF UUID LANGUAGE sql STABLE AS $$
  SELECT t.id FROM crm.cold_threads t
   WHERE t.status <> 'stopped'
     AND (crm.current_record('contact', t.contact_id) = crm.current_record('contact', p_contact)
          OR t.lead_id = coalesce(crm.resolve_lead(p_lead), crm.resolve_lead((SELECT lead_id FROM crm.deals WHERE id = p_deal)))
          OR t.deal_id = p_deal
          OR t.lead_id IN (SELECT id FROM crm.leads WHERE deal_id = p_deal))
   ORDER BY t.id;
$$;

-- Any contact with the buyer, on any channel. crm.on_activity_insert has already applied the
-- commercial side (owner, rejection, reminder, suppression); this ends or pauses the cold thread.
CREATE OR REPLACE FUNCTION crm.cold_after_activity()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_id UUID;
  t crm.cold_threads%ROWTYPE;
  v_reply BOOLEAN := NEW.kind = 'meeting' OR (NEW.direction = 'inbound' AND NEW.kind IN ('email', 'whatsapp', 'call', 'other'));
BEGIN
  IF NOT v_reply AND NOT (NEW.direction = 'outbound' AND NEW.visibility = 'delivered') THEN RETURN NULL; END IF;
  FOR v_id IN SELECT * FROM crm.cold_threads_of(NEW.contact_id, NEW.lead_id, NEW.deal_id) LOOP
    t := crm.cold_lock(v_id);
    IF NOT v_reply THEN
      -- Our own cold email, or a message to a colleague, is not a second pursuit.
      CONTINUE WHEN t.status NOT IN ('proposed', 'active')
        OR EXISTS (SELECT 1 FROM crm.sales_drafts d WHERE d.cold_thread_id = t.id AND d.sent_at = NEW.occurred_at)
        OR (NEW.contact_id IS NOT NULL AND crm.current_record('contact', NEW.contact_id) <> crm.current_record('contact', t.contact_id));
      PERFORM crm.cold_set_status(t.id, 'paused', 'contacted_elsewhere', 'somebody wrote to this person outside the cold email thread', 'system');
      CONTINUE;
    END IF;
    UPDATE crm.cold_threads SET replied_at = greatest(replied_at, crm.cold_now()),
           late_reply_at = CASE WHEN archived_at IS NOT NULL THEN coalesce(late_reply_at, NEW.occurred_at) END WHERE id = t.id;
    IF NEW.buyer_signal = 'reconnect_later' THEN
      -- One dated reminder: the newest answer replaces an older one.
      UPDATE crm.follow_ups SET status = 'cancelled', status_reason = 'the buyer named another date later'
       WHERE kind = 'reminder' AND status = 'open' AND cold_thread_id IS NULL AND action LIKE 'Reconnect:%'
         AND (contact_id = t.contact_id OR lead_id = t.lead_id)
         AND id <> (SELECT id FROM crm.follow_ups WHERE kind = 'reminder' AND status = 'open' AND action LIKE 'Reconnect:%'
                       AND (contact_id = t.contact_id OR lead_id = t.lead_id) ORDER BY created_at DESC, (due_at = NEW.reconnect_at) DESC LIMIT 1);
    END IF;
    PERFORM crm.cold_set_status(t.id,
      CASE WHEN NEW.kind = 'meeting' OR NEW.buyer_signal IN ('positive', 'neutral', 'rejection', 'opt_out', 'reconnect_later') THEN 'stopped' ELSE 'paused' END,
      CASE NEW.buyer_signal WHEN 'positive' THEN 'positive_reply' WHEN 'neutral' THEN 'conversation' WHEN 'rejection' THEN 'rejected'
           WHEN 'opt_out' THEN 'opt_out' WHEN 'reconnect_later' THEN 'reconnect_later'
           ELSE CASE WHEN NEW.kind = 'meeting' THEN 'conversation' ELSE 'reply_unclear' END END,
      CASE NEW.buyer_signal WHEN 'positive' THEN 'the buyer answered positively' WHEN 'neutral' THEN 'the buyer answered; this is a conversation now'
           WHEN 'rejection' THEN 'the buyer declined' WHEN 'opt_out' THEN 'the buyer opted out' WHEN 'reconnect_later' THEN 'the buyer named a later date'
           ELSE CASE WHEN NEW.kind = 'meeting' THEN 'there was a meeting with the buyer' ELSE 'the buyer answered and the message needs reading' END END,
      'system');
  END LOOP;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS activities_cold ON crm.activities;
CREATE TRIGGER activities_cold AFTER INSERT ON crm.activities
  FOR EACH ROW EXECUTE FUNCTION crm.cold_after_activity();

-- An enquiry or a referral about the same person is contact too.
CREATE OR REPLACE FUNCTION crm.cold_after_lead()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_id UUID;
BEGIN
  IF NEW.contact_id IS NULL OR NEW.source_type NOT IN ('inbound', 'referral') THEN RETURN NULL; END IF;
  FOR v_id IN SELECT * FROM crm.cold_threads_of(NEW.contact_id, NULL, NULL) LOOP
    PERFORM crm.cold_lock(v_id);
    UPDATE crm.cold_threads SET replied_at = crm.cold_now(), late_reply_at = CASE WHEN archived_at IS NOT NULL THEN coalesce(late_reply_at, crm.cold_now()) END WHERE id = v_id;
    PERFORM crm.cold_set_status(v_id, 'stopped', 'conversation', 'the buyer has an ' || CASE NEW.source_type WHEN 'inbound' THEN 'enquiry' ELSE 'introduction' END || ' of their own', 'system');
  END LOOP;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS leads_cold ON crm.leads;
CREATE TRIGGER leads_cold AFTER INSERT ON crm.leads FOR EACH ROW EXECUTE FUNCTION crm.cold_after_lead();

CREATE OR REPLACE FUNCTION crm.cold_after_suppression()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_id UUID;
BEGIN
  IF NOT crm.contact_suppressed(NEW.id, 'email') THEN RETURN NULL; END IF;
  FOR v_id IN SELECT id FROM crm.cold_threads WHERE status IN ('proposed', 'active', 'paused')
               AND crm.current_record('contact', contact_id) = ANY (crm.cold_people(NEW.id, NEW.email)) ORDER BY id LOOP
    PERFORM crm.cold_set_status(v_id, 'stopped', 'opt_out', 'the contact opted out', 'system');
  END LOOP;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS contacts_cold ON crm.contacts;
CREATE TRIGGER contacts_cold AFTER UPDATE OF do_not_contact, dnc_scope ON crm.contacts
  FOR EACH ROW EXECUTE FUNCTION crm.cold_after_suppression();

-- Duplicate review merged two records: move the ids. Two live threads for one person become one.
CREATE OR REPLACE FUNCTION crm.cold_on_merge()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_id UUID;
BEGIN
  IF NEW.entity = 'contact' THEN
    FOR v_id IN SELECT id FROM crm.cold_threads WHERE status IN ('proposed', 'active', 'paused') AND contact_id IN (NEW.kept_id, NEW.merged_id)
                 ORDER BY accepted_count DESC, created_at, id OFFSET 1 LOOP
      PERFORM crm.cold_set_status(v_id, 'stopped', 'duplicate', 'the same person is in another cold email thread', 'system');
    END LOOP;
    UPDATE crm.cold_threads SET contact_id = NEW.kept_id WHERE contact_id = NEW.merged_id;
  ELSIF NEW.entity = 'company' THEN
    UPDATE crm.cold_threads SET company_id = NEW.kept_id WHERE company_id = NEW.merged_id;
  ELSE
    UPDATE crm.cold_threads SET lead_id = NEW.kept_id WHERE lead_id = NEW.merged_id;
  END IF;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS record_aliases_cold ON crm.record_aliases;
CREATE TRIGGER record_aliases_cold AFTER INSERT ON crm.record_aliases FOR EACH ROW EXECUTE FUNCTION crm.cold_on_merge();

-- ─────────────────────────────────────────
-- 9.7 · Operations
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.cold_require_approver(p_actor TEXT)
RETURNS VOID LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM crm.team_members m WHERE m.key = p_actor AND m.kind = 'human' AND m.can_approve AND m.active
                    AND m.key = coalesce((SELECT approver_key FROM crm.cold_settings), m.key)) THEN
    RAISE EXCEPTION '% may not decide on cold outreach', p_actor USING ERRCODE = 'insufficient_privilege';
  END IF;
END;
$$;

-- Marks one approach as a cold email, before its first email is sent. An agent proposes; the
-- approver confirms. Repeating the call for the same person and opportunity returns the same record.
CREATE OR REPLACE FUNCTION crm.propose_cold_outreach(p JSONB, p_actor TEXT)
RETURNS crm.cold_threads LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  l crm.leads%ROWTYPE;
  dl crm.deals%ROWTYPE;
  c crm.contacts%ROWTYPE;
  d crm.sales_drafts%ROWTYPE;
  t crm.cold_threads%ROWTYPE;
  r crm.sales_draft_revisions%ROWTYPE;
  v_human BOOLEAN;
  why TEXT;
BEGIN
  IF NOT crm.cold_enabled() THEN RAISE EXCEPTION 'cold email follow-ups are switched off' USING ERRCODE = 'check_violation'; END IF;
  SELECT kind = 'human' INTO v_human FROM crm.team_members WHERE key = p_actor AND active;
  IF v_human IS NULL OR NOT (v_human OR p_actor = 'raka') THEN
    RAISE EXCEPTION '% may not start cold outreach', p_actor USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF v_human THEN PERFORM crm.cold_require_approver(p_actor); END IF;
  IF crm.member('raka') IS NULL THEN RAISE EXCEPTION 'Raka is not active in the team' USING ERRCODE = 'check_violation'; END IF;
  IF p->>'draft_id' IS NOT NULL THEN
    SELECT * INTO d FROM crm.sales_drafts WHERE id = (p->>'draft_id')::UUID FOR UPDATE;
    IF d.id IS NULL THEN RAISE EXCEPTION 'draft not found' USING ERRCODE = 'no_data_found'; END IF;
    IF d.cold_thread_id IS NOT NULL THEN SELECT * INTO t FROM crm.cold_threads WHERE id = d.cold_thread_id; RETURN t; END IF;
    IF d.owner <> 'raka' THEN
      RAISE EXCEPTION 'cold emails are written and sent as Raka; this draft belongs to %', d.owner USING ERRCODE = 'check_violation';
    END IF;
    IF d.status IN ('sent', 'cancelled', 'rejected') OR EXISTS (SELECT 1 FROM crm.draft_send_attempts WHERE draft_id = d.id) THEN
      RAISE EXCEPTION 'only a draft that was never sent can become a cold email' USING ERRCODE = 'check_violation';
    END IF;
    SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = d.id AND revision = d.current_revision;
  END IF;
  SELECT * INTO dl FROM crm.deals WHERE id = coalesce((p->>'deal_id')::UUID, d.deal_id);
  SELECT * INTO l FROM crm.leads WHERE id = crm.resolve_lead(coalesce((p->>'lead_id')::UUID, d.lead_id, dl.lead_id));
  IF l.id IS NULL AND dl.id IS NULL THEN RAISE EXCEPTION 'lead or deal not found' USING ERRCODE = 'no_data_found'; END IF;
  SELECT * INTO c FROM crm.contacts WHERE id = crm.current_record('contact', coalesce((p->>'contact_id')::UUID,
    nullif(r.recipients->0->>'contact_id', '')::UUID,
    (SELECT id FROM crm.contacts WHERE normalized_email = lower(trim(coalesce(p->>'address', r.recipients->0->>'address'))) ORDER BY created_at LIMIT 1),
    l.contact_id, dl.contact_id));
  IF c.id IS NULL THEN RAISE EXCEPTION 'a cold email needs a contact in the CRM' USING ERRCODE = 'check_violation'; END IF;

  -- Serialises two workers proposing the same person.
  PERFORM pg_advisory_xact_lock(hashtextextended('cold:' || c.id::TEXT, 0));
  SELECT * INTO t FROM crm.cold_threads WHERE contact_id = c.id AND status IN ('proposed', 'active', 'paused');
  IF t.id IS NOT NULL THEN
    IF t.status = 'proposed' AND t.day0_at IS NULL AND t.lead_id IS NOT DISTINCT FROM l.id
       AND NOT EXISTS (SELECT 1 FROM crm.sales_drafts WHERE cold_thread_id = t.id AND status NOT IN ('cancelled', 'rejected')) THEN
      IF d.id IS NULL THEN RETURN t; END IF;
    ELSE
      RAISE EXCEPTION 'this person is already in a cold email thread' USING ERRCODE = 'PT409';
    END IF;
  END IF;
  IF p->>'previous_id' IS NULL AND EXISTS (SELECT 1 FROM crm.cold_threads WHERE contact_id = c.id AND reason_code IS DISTINCT FROM 'not_cold' AND id IS DISTINCT FROM t.id) THEN
    RAISE EXCEPTION 'this person was approached before; an admin decides whether to start again' USING ERRCODE = 'check_violation';
  END IF;
  IF p->>'previous_id' IS NULL AND EXISTS (
       SELECT 1 FROM crm.activities a WHERE a.visibility = 'delivered' AND a.direction = 'outbound' AND a.kind IN ('email', 'whatsapp', 'call', 'meeting', 'other')
          AND a.contact_id = ANY (crm.cold_people(c.id, c.normalized_email))) THEN
    RAISE EXCEPTION 'this person has already been written to, so this is not the original cold email' USING ERRCODE = 'check_violation';
  END IF;

  IF t.id IS NULL THEN
    INSERT INTO crm.cold_threads (user_id, contact_id, company_id, lead_id, deal_id, owner, segment, country, time_zone, signal, signal_url,
                                  permitted_route, next_step, previous_id, designated_by)
    VALUES (coalesce(l.user_id, dl.user_id), c.id, coalesce(l.company_id, dl.company_id, c.company_id), l.id, dl.id,
            'raka', p->>'segment', coalesce(p->>'country', l.market_country, dl.market_country),
            coalesce(p->>'time_zone', c.time_zone, l.market_time_zone, dl.market_time_zone), trim(p->>'signal'), p->>'signal_url',
            p->>'permitted_route', 'first_email', (p->>'previous_id')::UUID, p_actor)
    RETURNING * INTO t;
  END IF;
  why := crm.cold_ineligible(t);
  -- A missing time zone does not make someone ineligible to be proposed; the approver fills it in.
  IF why IS NOT NULL AND why <> 'the time zone of the recipient is unknown' THEN
    RAISE EXCEPTION 'not a cold approach: %', why USING ERRCODE = 'check_violation';
  END IF;
  IF d.id IS NOT NULL THEN
    why := coalesce(CASE WHEN why IS NULL THEN crm.cold_revision_reason(t, 'first_email', r) END, CASE WHEN r.channel <> 'email' THEN 'the draft is not an email' END);
    IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot link this draft: %', why USING ERRCODE = 'check_violation'; END IF;
    UPDATE crm.sales_drafts SET cold_thread_id = t.id, cold_step = 'first_email' WHERE id = d.id;
  END IF;
  PERFORM crm.cold_log(t, p_actor, 'propose', jsonb_strip_nulls(jsonb_build_object('segment', t.segment, 'previous_id', t.previous_id, 'draft_id', d.id)));
  RETURN t;
END;
$$;

-- Leaves out the current step and sends nothing. Without a first follow-up there is no second.
CREATE OR REPLACE FUNCTION crm.cold_skip(p_id UUID, p_reason TEXT, p_actor TEXT, p_outcome TEXT DEFAULT 'skipped')
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE t crm.cold_threads%ROWTYPE := crm.cold_lock(p_id);
BEGIN
  IF t.next_step = 'first_email' THEN
    PERFORM crm.cold_set_status(p_id, 'stopped', 'first_email_dropped', p_reason, p_actor);
    RETURN;
  END IF;
  IF t.next_step NOT IN ('day4', 'day10') OR t.status NOT IN ('active', 'paused') THEN
    RAISE EXCEPTION 'there is no follow-up to skip' USING ERRCODE = 'check_violation';
  END IF;
  IF crm.cold_open_send(p_id) THEN RAISE EXCEPTION 'a send is still open; settle it first' USING ERRCODE = 'PT409'; END IF;
  UPDATE crm.approvals SET status = 'expired', expired_reason = 'step skipped' WHERE status IN ('pending', 'approved')
     AND draft_id IN (SELECT id FROM crm.sales_drafts WHERE cold_thread_id = p_id AND status <> 'sent');
  UPDATE crm.sales_drafts SET status = 'cancelled' WHERE cold_thread_id = p_id AND status NOT IN ('sent', 'cancelled', 'rejected');
  UPDATE crm.cold_threads SET day4_outcome = CASE WHEN next_step = 'day4' THEN 'skipped' ELSE day4_outcome END,
         day10_outcome = p_outcome, skip_reason = p_reason WHERE id = p_id RETURNING * INTO t;
  PERFORM crm.cold_log(t, p_actor, 'skip', jsonb_build_object('skipped', t.next_step, 'outcome', p_outcome), p_reason);
  PERFORM crm.cold_schedule(p_id, p_actor);
  PERFORM crm.cold_emit(p_id);
END;
$$;

-- The day 10 review. It is recorded before any pilot assignment, and the assignment is random, so
-- both arms passed the same test.
CREATE OR REPLACE FUNCTION crm.cold_assess(p_id UUID, p JSONB, p_actor TEXT)
RETURNS crm.cold_threads LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  t crm.cold_threads%ROWTYPE := crm.cold_lock(p_id);
  s crm.cold_settings%ROWTYPE;
  v_pilot UUID;
  v_arm TEXT;
  v_co UUID;
  v_end DATE;
  why TEXT;
BEGIN
  IF t.assessment IS NOT NULL THEN RETURN t; END IF;       -- a repeated answer changes nothing
  IF t.status <> 'active' OR t.next_step <> 'day10' OR t.next_at > crm.cold_now() THEN
    RAISE EXCEPTION 'the second follow-up is not up for review' USING ERRCODE = 'check_violation';
  END IF;
  why := crm.cold_ineligible(t);
  IF why IS NOT NULL THEN RAISE EXCEPTION 'not eligible: %', why USING ERRCODE = 'check_violation'; END IF;
  IF jsonb_typeof(p->'signal_holds') IS DISTINCT FROM 'boolean' OR jsonb_typeof(p->'useful') IS DISTINCT FROM 'boolean'
     OR nullif(trim(p->>'reason'), '') IS NULL THEN
    RAISE EXCEPTION 'the review needs signal_holds, useful and a reason' USING ERRCODE = 'check_violation';
  END IF;
  IF (p->>'useful')::BOOLEAN AND (p->>'signal_holds')::BOOLEAN AND (nullif(trim(p->>'new_angle'), '') IS NULL OR nullif(trim(p->>'offer'), '') IS NULL) THEN
    RAISE EXCEPTION 'a useful second follow-up needs a new angle and one bounded offer' USING ERRCODE = 'check_violation';
  END IF;
  p := jsonb_build_object('signal_holds', (p->>'signal_holds')::BOOLEAN, 'useful', (p->>'useful')::BOOLEAN AND (p->>'signal_holds')::BOOLEAN,
                          'reason', p->>'reason', 'new_angle', p->>'new_angle', 'offer', p->>'offer', 'by', p_actor, 'at', crm.cold_now());
  UPDATE crm.cold_threads SET assessment = p WHERE id = p_id RETURNING * INTO t;
  PERFORM crm.cold_log(t, p_actor, 'assess', jsonb_build_object('useful', p->'useful', 'signal_holds', p->'signal_holds'), p->>'reason');
  IF NOT (p->>'useful')::BOOLEAN THEN
    PERFORM crm.cold_skip(p_id, p->>'reason', p_actor);
  ELSE
    v_co := crm.current_record('company', t.company_id);
    v_arm := crm.cold_arm(v_co);
    SELECT id INTO v_pilot FROM crm.cold_pilots WHERE ended_at IS NULL AND segment = t.segment FOR SHARE;
    IF v_arm IS NULL AND v_pilot IS NOT NULL THEN
      why := crm.cold_company_doubt(v_co);
      IF why IS NOT NULL THEN
        -- Not part of the experiment, and no email that could contradict it either.
        PERFORM crm.cold_skip(p_id, 'left out of the pilot: ' || why, 'system');
      ELSE
        SELECT * INTO s FROM crm.cold_settings;
        v_end := crm.cold_add_days(t.country, t.day0_date, s.observe_days);
        INSERT INTO crm.cold_pilot_assignments (company_id, pilot_id, thread_id, arm, day0_at, window_end, calendar_known, assigned_at)
        VALUES (v_co, v_pilot, p_id, CASE WHEN random() < 0.5 THEN 'A' ELSE 'B' END, t.day0_at,
                (v_end + 1)::TIMESTAMP AT TIME ZONE t.time_zone, crm.cold_calendar_gap(t.country, t.day0_date, v_end) IS NULL, crm.cold_now())
        ON CONFLICT (company_id) DO NOTHING;
        v_arm := crm.cold_arm(v_co);
        PERFORM crm.cold_log(t, 'system', 'pilot_assign', jsonb_build_object('arm', v_arm, 'pilot_id', v_pilot));
      END IF;
    END IF;
    IF v_arm = 'A' THEN PERFORM crm.cold_skip(p_id, 'pilot group A: no second follow-up', 'system', 'holdout'); END IF;
  END IF;
  SELECT * INTO t FROM crm.cold_threads WHERE id = p_id;
  RETURN t;
END;
$$;

-- Archives, resumes after an absence, sends anything doubtful to a person, and returns the work
-- that is due now. Safe to call as often as you like and from several workers at once.
CREATE OR REPLACE FUNCTION crm.run_cold_outreach()
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_id UUID;
  t crm.cold_threads%ROWTYPE;
  why TEXT;
  v_now TIMESTAMPTZ := crm.cold_now();
BEGIN
  IF NOT crm.cold_enabled() THEN RETURN '[]'; END IF;
  FOR v_id IN SELECT id FROM crm.cold_threads
               WHERE (status = 'active' AND next_at <= v_now) OR (status = 'paused' AND reason_code = 'out_of_office' AND resume_at <= v_now)
               ORDER BY next_at LIMIT 200 LOOP
    CONTINUE WHEN NOT pg_try_advisory_xact_lock(hashtextextended('cold-run:' || v_id::TEXT, 0));     -- another worker has it
    t := crm.cold_lock(v_id);
    CONTINUE WHEN crm.cold_open_send(v_id)                                                          -- never decide over an open send
      OR NOT ((t.status = 'active' AND t.next_at <= v_now) OR (t.status = 'paused' AND t.reason_code = 'out_of_office' AND t.resume_at <= v_now));
    why := crm.cold_ineligible(t);
    IF why IS NOT NULL THEN
      PERFORM crm.cold_set_status(v_id, 'paused', 'ineligible', why, 'system');
    ELSIF t.status = 'paused' THEN
      UPDATE crm.cold_threads SET status = 'active', reason_code = NULL, reason = NULL, postponed_until = resume_at, resume_at = NULL
       WHERE id = v_id RETURNING * INTO t;
      PERFORM crm.cold_log(t, 'system', 'resume', NULL, 'the recipient should be back');
      PERFORM crm.cold_schedule(v_id);
    ELSIF t.next_step = 'archive' THEN
      UPDATE crm.cold_threads SET reconsider_at = (crm.cold_add_days(country, day0_date, (SELECT reconsider_after FROM crm.cold_settings))
             + (SELECT send_from FROM crm.cold_settings)) AT TIME ZONE time_zone WHERE id = v_id;
      PERFORM crm.cold_set_status(v_id, 'archived', 'no_response', 'No response', 'system');
    ELSE
      PERFORM crm.cold_sync_action(v_id);
    END IF;
  END LOOP;

  RETURN coalesce((SELECT jsonb_agg(jsonb_build_object(
      'cold_thread_id', x.id, 'step', x.next_step, 'phase', CASE WHEN x.next_step = 'day10' AND x.assessment IS NULL THEN 'assess' ELSE 'draft' END,
      'owner', x.owner, 'due_at', x.next_at, 'lead_id', x.lead_id, 'deal_id', coalesce(x.deal_id, l.deal_id), 'segment', x.segment,
      'country', x.country, 'time_zone', x.time_zone, 'signal', x.signal, 'signal_url', x.signal_url, 'permitted_route', x.permitted_route,
      'in_reply_to', x.last_message_id, 'day0_date', x.day0_date, 'assessment', x.assessment - 'by' - 'at',
      'contact', jsonb_build_object('id', c.id, 'name', c.full_name, 'email', c.email, 'job_title', c.job_title, 'language', c.language),
      'company', co.name,
      'emails', (SELECT jsonb_agg(jsonb_build_object('step', d.cold_step, 'sent_at', d.sent_at, 'subject', r.subject, 'body', r.body) ORDER BY d.sent_at)
                   FROM crm.sales_drafts d JOIN crm.sales_draft_revisions r ON r.draft_id = d.id AND r.revision = d.sent_revision
                  WHERE d.cold_thread_id = x.id AND d.status = 'sent')) ORDER BY x.next_at, x.id)
    FROM crm.cold_threads x
    JOIN crm.contacts c ON c.id = x.contact_id
    LEFT JOIN crm.companies co ON co.id = crm.current_record('company', x.company_id)
    LEFT JOIN crm.leads l ON l.id = x.lead_id
   WHERE x.status = 'active' AND x.next_at <= v_now AND x.next_step IN ('day4', 'day10') AND NOT crm.cold_open_send(x.id)
     AND NOT EXISTS (SELECT 1 FROM crm.sales_drafts d WHERE d.cold_thread_id = x.id AND d.cold_step = x.next_step AND d.status NOT IN ('cancelled', 'rejected'))), '[]');
END;
$$;

-- What a mailbox says about a thread, before anyone interprets it. Matched on the ids of our own
-- accepted messages, or on the sender's address. `matched` is false when no thread is concerned.
CREATE OR REPLACE FUNCTION crm.record_cold_mail(p JSONB, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  t crm.cold_threads%ROWTYPE;
  v_kind TEXT := p->>'kind';
  v_mid  TEXT := nullif(p->>'provider_message_id', '');
  v_at   TIMESTAMPTZ := coalesce((p->>'occurred_at')::TIMESTAMPTZ, crm.cold_now());
  v_back DATE := (p->>'return_on')::DATE;
  v_refs TEXT[] := coalesce(ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(p->'references') = 'array' THEN p->'references' ELSE '[]' END)), '{}');
  v_ref  UUID;
  v_today DATE;
  n INTEGER;
BEGIN
  IF v_kind NOT IN ('reply', 'opt_out', 'auto_reply', 'bounce', 'delivery_problem', 'complaint') OR v_kind IS NULL OR v_mid IS NULL THEN
    RAISE EXCEPTION 'kind and provider_message_id are required' USING ERRCODE = 'check_violation';
  END IF;
  SELECT d.cold_thread_id INTO v_ref FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id
   WHERE a.provider_message_id = ANY (v_refs) AND d.cold_thread_id IS NOT NULL ORDER BY a.reserved_at DESC LIMIT 1;
  -- "No" only means "stop" as an answer to our email, so an opt-out by address alone must say so.
  IF p->>'cold_thread_id' IS NOT NULL THEN v_ref := (p->>'cold_thread_id')::UUID;
  -- The same message again, after its answer was lost: its thread may have ended since.
  ELSIF v_ref IS NULL AND EXISTS (SELECT 1 FROM crm.cold_mail_events WHERE kind = v_kind AND provider_message_id = v_mid) THEN
    SELECT thread_id INTO v_ref FROM crm.cold_mail_events WHERE kind = v_kind AND provider_message_id = v_mid;
  ELSIF v_ref IS NULL AND nullif(trim(p->>'address'), '') IS NOT NULL AND NOT coalesce((p->>'needs_thread')::BOOLEAN, false) THEN
    SELECT id INTO v_ref FROM crm.cold_threads WHERE status <> 'stopped'
       AND crm.current_record('contact', contact_id) = ANY (crm.cold_people(NULL, p->>'address')) ORDER BY (status <> 'archived') DESC, created_at DESC LIMIT 1;
  END IF;
  IF v_ref IS NULL THEN RETURN jsonb_build_object('matched', false); END IF;
  t := crm.cold_lock(v_ref);

  INSERT INTO crm.cold_mail_events (thread_id, kind, provider_message_id, occurred_at, return_on, recorded_by)
  VALUES (t.id, v_kind, v_mid, v_at, v_back, p_actor) ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n = 1 THEN
    IF v_kind = 'opt_out' THEN
      -- The existing rule suppresses the person on every channel and cancels what is open.
      INSERT INTO crm.activities (user_id, lead_id, deal_id, contact_id, kind, channel, direction, visibility, buyer_signal, occurred_at, subject, provider, provider_message_id, actor)
      VALUES (t.user_id, t.lead_id, t.deal_id, t.contact_id, 'email', 'email', 'inbound', 'delivered', 'opt_out', v_at, 'Opted out by email', 'mailbox', v_mid, crm.member(p_actor));
    ELSIF v_kind = 'complaint' THEN
      UPDATE crm.contacts SET do_not_contact = true, dnc_scope = 'all', dnc_reason = 'spam complaint', dnc_at = now() WHERE id = t.contact_id;
      PERFORM crm.cold_set_status(t.id, 'stopped', 'complaint', 'the recipient reported the email as spam', p_actor);
    ELSIF v_kind = 'bounce' THEN
      UPDATE crm.contacts SET email_verified = false WHERE id = t.contact_id AND email_verified;
      PERFORM crm.cold_set_status(t.id, 'stopped', 'hard_bounce', 'the address does not accept mail', p_actor);
    ELSIF t.status = 'stopped' THEN
      NULL;                                                -- already with a person, or over
    ELSIF v_kind = 'reply' THEN
      UPDATE crm.cold_threads SET replied_at = greatest(replied_at, crm.cold_now()),
             late_reply_at = CASE WHEN archived_at IS NOT NULL THEN coalesce(late_reply_at, v_at) END WHERE id = t.id;
      PERFORM crm.cold_set_status(t.id, 'paused', 'reply_unclear', 'the buyer answered and the message needs reading', p_actor);
    ELSIF t.status IN ('proposed', 'active') OR (t.status = 'paused' AND t.reason_code = 'out_of_office') THEN
      IF v_kind = 'delivery_problem' THEN
        PERFORM crm.cold_set_status(t.id, 'paused', 'delivery_uncertain', 'the mail system reported a delivery problem', p_actor);
      ELSE
        v_today := (crm.cold_now() AT TIME ZONE coalesce(t.time_zone, 'UTC'))::DATE;
        IF v_back > v_today AND v_back <= v_today + 120 AND crm.cold_valid_zone(t.time_zone) AND crm.cold_calendar_gap(t.country, v_today, v_back + 7) IS NULL THEN
          UPDATE crm.cold_threads SET resume_at = crm.cold_send_slot(t.country, t.time_zone, (v_back + (SELECT send_from FROM crm.cold_settings)) AT TIME ZONE t.time_zone)
           WHERE id = t.id;
          PERFORM crm.cold_set_status(t.id, 'paused', 'out_of_office', 'out of office until ' || v_back, p_actor);
        ELSE
          UPDATE crm.cold_threads SET resume_at = NULL WHERE id = t.id;
          PERFORM crm.cold_set_status(t.id, 'paused', 'absence_unclear', 'automatic reply without a clear return date', p_actor);
        END IF;
      END IF;
    END IF;
  END IF;
  SELECT * INTO t FROM crm.cold_threads WHERE id = t.id;
  RETURN jsonb_build_object('matched', true, 'new', n = 1, 'cold_thread_id', t.id, 'status', t.status, 'reason_code', t.reason_code,
                            'lead_id', t.lead_id, 'deal_id', t.deal_id, 'contact_id', t.contact_id);
END;
$$;

-- What a signed-in person may do from the cold outreach list, and the skip of an agent.
CREATE OR REPLACE FUNCTION crm.cold_action(p_id UUID, p_action TEXT, p JSONB, p_actor TEXT, p_expected_version INTEGER)
RETURNS crm.cold_threads LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  t crm.cold_threads%ROWTYPE := crm.cold_lock(p_id);
  n crm.cold_threads%ROWTYPE;
  v_human BOOLEAN := EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_actor AND kind = 'human' AND active);
  v_reason TEXT := nullif(trim(p->>'reason'), '');
  v_until TIMESTAMPTZ;
  why TEXT;
BEGIN
  IF p_expected_version IS NOT NULL AND p_expected_version <> t.version THEN
    RAISE EXCEPTION 'version conflict: expected %, current %', p_expected_version, t.version USING ERRCODE = 'PT409';
  END IF;
  IF v_human AND p_action NOT IN ('stop', 'pause') THEN PERFORM crm.cold_require_approver(p_actor); END IF;
  IF NOT v_human AND NOT (p_action IN ('skip', 'assess') AND p_actor = t.owner) THEN
    RAISE EXCEPTION '% may not do this', p_actor USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_action IN ('skip', 'postpone', 'pause', 'stop', 'archive', 'decline') AND v_reason IS NULL THEN
    RAISE EXCEPTION 'give a reason' USING ERRCODE = 'check_violation';
  END IF;

  IF p_action = 'confirm' THEN
    IF t.status <> 'proposed' THEN RAISE EXCEPTION 'this is already %', t.status USING ERRCODE = 'PT409'; END IF;
    UPDATE crm.cold_threads SET status = 'active', confirmed_by = p_actor, confirmed_at = crm.cold_now(),
           country = coalesce(p->>'country', country), time_zone = coalesce(p->>'time_zone', time_zone), segment = coalesce(p->>'segment', segment),
           permitted_route = coalesce(p->>'permitted_route', permitted_route) WHERE id = p_id RETURNING * INTO t;
    why := crm.cold_ineligible(t);
    IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot confirm: %', why USING ERRCODE = 'check_violation'; END IF;
    PERFORM crm.cold_log(t, p_actor, 'confirm');
    PERFORM crm.cold_schedule(p_id, p_actor);
  ELSIF p_action = 'decline' THEN
    -- Not a cold email after all: the draft goes back to being an ordinary one.
    IF t.status <> 'proposed' OR t.day0_at IS NOT NULL THEN RAISE EXCEPTION 'only a proposal that was not sent can be declined' USING ERRCODE = 'check_violation'; END IF;
    UPDATE crm.sales_drafts SET cold_thread_id = NULL, cold_step = NULL WHERE cold_thread_id = p_id AND status NOT IN ('sent', 'cancelled', 'rejected');
    PERFORM crm.cold_set_status(p_id, 'stopped', 'not_cold', v_reason, p_actor);
  ELSIF p_action = 'assess' THEN
    RETURN crm.cold_assess(p_id, p, p_actor);
  ELSIF p_action = 'skip' THEN
    PERFORM crm.cold_skip(p_id, v_reason, p_actor);
  ELSIF p_action = 'postpone' THEN
    IF t.status <> 'active' OR t.next_step NOT IN ('day4', 'day10', 'archive') THEN RAISE EXCEPTION 'nothing is planned to postpone' USING ERRCODE = 'check_violation'; END IF;
    v_until := crm.cold_send_slot(t.country, t.time_zone, ((p->>'until')::DATE + (SELECT send_from FROM crm.cold_settings)) AT TIME ZONE t.time_zone);
    IF v_until IS NULL OR v_until <= greatest(t.next_at, crm.cold_now()) THEN RAISE EXCEPTION 'choose a later date than the planned one' USING ERRCODE = 'check_violation'; END IF;
    UPDATE crm.cold_threads SET postponed_until = v_until WHERE id = p_id RETURNING * INTO t;
    PERFORM crm.cold_log(t, p_actor, 'postpone', jsonb_build_object('until', v_until), v_reason);
    PERFORM crm.cold_schedule(p_id, p_actor);
  ELSIF p_action = 'pause' THEN
    IF t.status <> 'active' THEN RAISE EXCEPTION 'only active outreach can be paused' USING ERRCODE = 'check_violation'; END IF;
    PERFORM crm.cold_set_status(p_id, 'paused', 'manual', v_reason, p_actor);
  ELSIF p_action = 'resume' THEN
    IF t.status <> 'paused' THEN RAISE EXCEPTION 'only paused outreach can be resumed' USING ERRCODE = 'check_violation'; END IF;
    IF t.reason_code = 'send_uncertain' OR crm.cold_open_send(p_id) THEN RAISE EXCEPTION 'settle the uncertain email in the inbox first' USING ERRCODE = 'check_violation'; END IF;
    IF t.archived_at IS NOT NULL THEN RAISE EXCEPTION 'this was archived; a late reply is a conversation, not a follow-up' USING ERRCODE = 'check_violation'; END IF;
    -- Only a person who read the message can say that it was no answer.
    IF t.replied_at IS NOT NULL AND NOT coalesce((p->>'not_a_reply')::BOOLEAN, false) THEN
      RAISE EXCEPTION 'the buyer answered; resume only if the message was automatic' USING ERRCODE = 'check_violation';
    END IF;
    UPDATE crm.cold_threads SET status = CASE WHEN confirmed_at IS NULL THEN 'proposed' ELSE 'active' END, reason_code = NULL, reason = NULL, resume_at = NULL,
           country = coalesce(p->>'country', country), time_zone = coalesce(p->>'time_zone', time_zone),
           reply_reviewed_at = CASE WHEN replied_at IS NOT NULL THEN greatest(now(), crm.cold_now()) ELSE reply_reviewed_at END, replied_at = NULL
     WHERE id = p_id RETURNING * INTO t;
    why := crm.cold_ineligible(t);
    IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot resume: %', why USING ERRCODE = 'check_violation'; END IF;
    PERFORM crm.cold_log(t, p_actor, 'resume', NULL, v_reason);
    PERFORM crm.cold_schedule(p_id, p_actor);
  ELSIF p_action IN ('archive', 'stop') THEN
    IF t.status IN ('archived', 'stopped') THEN RETURN t; END IF;
    IF p_action = 'archive' AND (t.day0_at IS NULL OR t.replied_at IS NOT NULL OR crm.cold_open_send(p_id)) THEN
      RAISE EXCEPTION 'only a sent cold email without an answer or an open send can be archived as no response' USING ERRCODE = 'check_violation';
    END IF;
    IF p_action = 'archive' THEN
      UPDATE crm.cold_threads SET reconsider_at = (crm.cold_add_days(country, day0_date, (SELECT reconsider_after FROM crm.cold_settings))
             + (SELECT send_from FROM crm.cold_settings)) AT TIME ZONE time_zone WHERE id = p_id;
      PERFORM crm.cold_set_status(p_id, 'archived', 'no_response', 'No response (' || v_reason || ')', p_actor);
    ELSE
      PERFORM crm.cold_set_status(p_id, 'stopped', 'manual', v_reason, p_actor);
    END IF;
  ELSIF p_action = 'reconsider' THEN
    -- Time alone never restarts anything: it takes the date, a new verified trigger and this decision.
    IF t.status <> 'archived' OR t.reconsider_at IS NULL OR t.reconsider_at > crm.cold_now() THEN
      RAISE EXCEPTION 'this can be reconsidered from %', coalesce(t.reconsider_at::DATE::TEXT, 'never') USING ERRCODE = 'check_violation';
    END IF;
    IF nullif(trim(p->>'signal'), '') IS NULL OR coalesce(p->>'signal_url', '') !~ '^https?://' OR (p->>'published_on')::DATE IS NULL
       OR (p->>'published_on')::DATE <= t.day0_date OR (p->>'published_on')::DATE > (crm.cold_now() AT TIME ZONE t.time_zone)::DATE
       OR p->>'signal_url' = t.signal_url OR lower(trim(p->>'signal')) = lower(trim(t.signal)) THEN
      RAISE EXCEPTION 'renewed outreach needs a new business trigger, published after the first email, with its source' USING ERRCODE = 'check_violation';
    END IF;
    n := crm.propose_cold_outreach(jsonb_build_object('lead_id', t.lead_id, 'deal_id', t.deal_id, 'contact_id', t.contact_id, 'segment', t.segment, 'country', t.country,
           'time_zone', t.time_zone, 'permitted_route', t.permitted_route, 'signal', p->>'signal', 'signal_url', p->>'signal_url', 'previous_id', t.id), p_actor);
    UPDATE crm.cold_threads SET status = 'active', confirmed_by = p_actor, confirmed_at = crm.cold_now() WHERE id = n.id RETURNING * INTO n;
    PERFORM crm.cold_log(t, p_actor, 'reconsider', jsonb_build_object('new_thread_id', n.id, 'published_on', p->>'published_on'));
    RETURN n;
  ELSE
    RAISE EXCEPTION 'unknown action %', p_action USING ERRCODE = 'check_violation';
  END IF;
  SELECT * INTO t FROM crm.cold_threads WHERE id = p_id;
  RETURN t;
END;
$$;

-- Switching on enrols nobody. Switching off stops drafting, approval and sending of cold emails at
-- once and leaves every record where it is.
CREATE OR REPLACE FUNCTION crm.save_cold_settings(p JSONB, p_actor TEXT)
RETURNS crm.cold_settings LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE s crm.cold_settings%ROWTYPE; b crm.cold_settings%ROWTYPE;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_actor AND kind = 'human' AND can_approve AND active) THEN
    RAISE EXCEPTION 'only an admin changes these settings' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p ? 'approver_key' AND NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p->>'approver_key' AND kind = 'human' AND can_approve AND active) THEN
    RAISE EXCEPTION 'the approver must be an active admin' USING ERRCODE = 'check_violation';
  END IF;
  SELECT * INTO b FROM crm.cold_settings FOR UPDATE;
  s := jsonb_populate_record(b, p - 'id' - 'version' - 'updated_at' - 'updated_by');
  UPDATE crm.cold_settings SET enabled = s.enabled, approver_key = CASE WHEN s.enabled THEN coalesce(s.approver_key, p_actor) ELSE s.approver_key END,
         first_review = s.first_review, second_review = s.second_review, archive_after = s.archive_after, reconsider_after = s.reconsider_after,
         observe_days = s.observe_days, second_gap = s.second_gap, archive_gap = s.archive_gap, max_emails = s.max_emails,
         send_from = s.send_from, send_until = s.send_until, version = b.version + 1, updated_by = p_actor, updated_at = now()
   WHERE id = b.id  -- Supabase rejects an UPDATE without WHERE
  RETURNING * INTO s;
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
  VALUES (p_actor, 'cold_settings', 'settings', 'update', jsonb_build_object('before', to_jsonb(b), 'after', to_jsonb(s)));
  RETURN s;
END;
$$;

-- Replaces the calendar of one country and re-plans the open work there.
CREATE OR REPLACE FUNCTION crm.save_cold_calendar(p JSONB, p_actor TEXT)
RETURNS crm.cold_calendars LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE c crm.cold_calendars%ROWTYPE; v_id UUID;
BEGIN
  IF NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_actor AND kind = 'human' AND can_approve AND active) THEN
    RAISE EXCEPTION 'only an admin changes calendars' USING ERRCODE = 'insufficient_privilege';
  END IF;
  INSERT INTO crm.cold_calendars AS k (country, weekend, covered_from, covered_through, hold_reason, updated_by)
  VALUES (p->>'country', coalesce(nullif(ARRAY(SELECT jsonb_array_elements_text(p->'weekend')::INTEGER), '{}'), '{6,7}'), (p->>'covered_from')::DATE, (p->>'covered_through')::DATE,
          nullif(trim(p->>'hold_reason'), ''), p_actor)
  ON CONFLICT (country) DO UPDATE SET weekend = EXCLUDED.weekend, covered_from = EXCLUDED.covered_from, covered_through = EXCLUDED.covered_through,
         hold_reason = EXCLUDED.hold_reason, updated_by = EXCLUDED.updated_by, updated_at = now()
  RETURNING * INTO c;
  DELETE FROM crm.cold_holidays WHERE country = c.country;
  INSERT INTO crm.cold_holidays (country, day, name)
  SELECT c.country, (h->>'day')::DATE, coalesce(nullif(trim(h->>'name'), ''), 'Holiday') FROM jsonb_array_elements(coalesce(p->'holidays', '[]')) h
  ON CONFLICT DO NOTHING;
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes) VALUES (p_actor, 'cold_calendar', c.country, 'update', p);
  FOR v_id IN SELECT id FROM crm.cold_threads WHERE country = c.country AND (status = 'active' OR (status = 'paused' AND reason_code = 'calendar')) ORDER BY id LOOP
    UPDATE crm.cold_threads SET status = 'active', reason_code = NULL, reason = NULL WHERE id = v_id AND status = 'paused';
    PERFORM crm.cold_schedule(v_id, p_actor);
  END LOOP;
  RETURN c;
END;
$$;

CREATE OR REPLACE FUNCTION crm.set_cold_pilot(p_segment TEXT, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.cold_pilots%ROWTYPE;
BEGIN
  PERFORM crm.cold_require_approver(p_actor);
  SELECT * INTO k FROM crm.cold_pilots WHERE ended_at IS NULL FOR UPDATE;
  IF p_segment IS NULL THEN
    UPDATE crm.cold_pilots SET ended_at = crm.cold_now() WHERE id = k.id RETURNING * INTO k;
  ELSIF k.id IS NULL THEN
    IF NOT crm.cold_enabled() THEN RAISE EXCEPTION 'cold email follow-ups are switched off' USING ERRCODE = 'check_violation'; END IF;
    IF p_segment NOT IN ('bank_fintech', 'integrator_id', 'agency_overseas', 'startup_sme', 'public_institution') THEN
      RAISE EXCEPTION 'unknown segment %', p_segment USING ERRCODE = 'check_violation';
    END IF;
    INSERT INTO crm.cold_pilots (segment, started_by, started_at) VALUES (p_segment, p_actor, crm.cold_now()) RETURNING * INTO k;
  ELSIF k.segment <> p_segment THEN
    RAISE EXCEPTION 'end the pilot for % first', k.segment USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
  VALUES (p_actor, 'cold_pilot', coalesce(k.id::TEXT, 'none'), CASE WHEN p_segment IS NULL THEN 'end' ELSE 'start' END, jsonb_build_object('segment', k.segment));
  RETURN to_jsonb(k);
END;
$$;

-- ─────────────────────────────────────────
-- 9.8 · Lists and reports (they change nothing)
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.cold_overview()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT jsonb_build_object(
    'settings', (SELECT to_jsonb(s) - 'id' FROM crm.cold_settings s),
    'pilot', (SELECT to_jsonb(p) FROM crm.cold_pilots p WHERE ended_at IS NULL),
    'now', crm.cold_now(),
    -- Accepted emails of every kind, follow-ups included. A volume check, not permission to send.
    'volume', (SELECT jsonb_build_object('day', count(*) FILTER (WHERE a.occurred_at > crm.cold_now() - interval '24 hours'),
                                         'month', count(*) FILTER (WHERE a.occurred_at > crm.cold_now() - interval '30 days'), 'year', count(*))
                 FROM crm.activities a WHERE a.kind = 'email' AND a.direction = 'outbound' AND a.visibility = 'delivered' AND a.occurred_at > crm.cold_now() - interval '1 year'),
    'threads', coalesce((SELECT jsonb_agg(to_jsonb(t) || jsonb_build_object(
        'contact_name', c.full_name, 'contact_email', c.email, 'company_name', co.name,
        'opportunity', coalesce(dl.title, l.title), 'deal_id', coalesce(t.deal_id, l.deal_id),
        'due', t.status = 'active' AND t.next_at <= crm.cold_now(),
        'blocked', CASE WHEN t.status IN ('proposed', 'active', 'paused') THEN crm.cold_ineligible(t) END,
        'can_reconsider', t.status = 'archived' AND t.reconsider_at <= crm.cold_now(),
        'arm', crm.cold_arm(t.company_id),
        'draft', (SELECT to_jsonb(d) || jsonb_build_object('current', to_jsonb(r),
                         'approval_id', (SELECT id FROM crm.approvals a WHERE a.draft_id = d.id AND a.revision = d.current_revision AND a.status = 'pending'))
                    FROM crm.sales_drafts d JOIN crm.sales_draft_revisions r ON r.draft_id = d.id AND r.revision = d.current_revision
                   WHERE d.cold_thread_id = t.id AND d.status NOT IN ('sent', 'cancelled', 'rejected') LIMIT 1),
        'last_email', (SELECT jsonb_build_object('step', d.cold_step, 'subject', r.subject, 'body', r.body, 'sent_at', d.sent_at)
                         FROM crm.sales_drafts d JOIN crm.sales_draft_revisions r ON r.draft_id = d.id AND r.revision = d.sent_revision
                        WHERE d.cold_thread_id = t.id AND d.status = 'sent' ORDER BY d.sent_at DESC LIMIT 1)) ORDER BY t.next_at NULLS LAST, t.updated_at DESC)
      FROM (SELECT * FROM crm.cold_threads ORDER BY (status IN ('proposed', 'active', 'paused')) DESC, updated_at DESC LIMIT 500) t
      LEFT JOIN crm.contacts c ON c.id = t.contact_id
      LEFT JOIN crm.companies co ON co.id = crm.current_record('company', t.company_id)
      LEFT JOIN crm.leads l ON l.id = t.lead_id
      LEFT JOIN crm.deals dl ON dl.id = coalesce(t.deal_id, l.deal_id)), '[]'));
$$;

-- Both arms over the same window, from day 0 to the end of working day 20. Every assigned company
-- stays in its arm, whatever was sent. Definitions: docs/operator-guide.md.
CREATE OR REPLACE FUNCTION crm.cold_pilot_report(p_pilot UUID DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.cold_pilots%ROWTYPE; out JSONB; v_now TIMESTAMPTZ := crm.cold_now();
BEGIN
  SELECT * INTO k FROM crm.cold_pilots WHERE p_pilot IS NULL OR id = p_pilot ORDER BY started_at DESC LIMIT 1;
  IF k.id IS NULL THEN RETURN NULL; END IF;
  WITH a AS (   -- companies merged since then count once, in the arm that came first
    SELECT DISTINCT ON (co) * FROM (SELECT x.*, crm.current_record('company', x.company_id) AS co FROM crm.cold_pilot_assignments x WHERE x.pilot_id = k.id) y
     ORDER BY co, assigned_at, company_id
  ),
  th AS (SELECT a.co, t.* FROM a JOIN crm.cold_threads t ON crm.current_record('company', t.company_id) = a.co),
  opp AS (  -- a deal belongs to the first company that pursued it
    SELECT DISTINCT ON (d.id) th.co, d.* FROM th JOIN crm.deals d ON d.id = th.deal_id OR d.lead_id = th.lead_id ORDER BY d.id, th.created_at
  ),
  act AS (
    SELECT DISTINCT a.co, x.id, x.kind, x.direction, x.buyer_signal, x.occurred_at,
           (l.status IN ('qualified', 'converted') OR EXISTS (SELECT 1 FROM opp WHERE opp.co = a.co AND opp.stage <> 'New')) IS TRUE AS qualified
      FROM a JOIN th ON th.co = a.co LEFT JOIN crm.leads l ON l.id = th.lead_id
      JOIN crm.activities x ON (x.lead_id = th.lead_id OR x.contact_id = th.contact_id OR x.deal_id IN (SELECT id FROM opp WHERE opp.co = a.co))
     WHERE x.occurred_at >= a.day0_at AND x.occurred_at < least(a.window_end, v_now) AND x.visibility <> 'draft'
  ),
  ev AS (SELECT DISTINCT a.co, e.kind, e.id, e.provider_message_id FROM a JOIN th ON th.co = a.co JOIN crm.cold_mail_events e ON e.thread_id = th.id
          WHERE e.occurred_at >= a.day0_at AND e.occurred_at < a.window_end),
  sent AS (SELECT a.co, d.cold_step, count(*) AS n FROM a JOIN th ON th.co = a.co JOIN crm.sales_drafts d ON d.cold_thread_id = th.id
             JOIN crm.draft_send_attempts s ON s.draft_id = d.id AND s.state = 'accepted' AND s.finalized_at >= a.day0_at AND s.finalized_at < a.window_end GROUP BY 1, 2),
  c AS (
    SELECT a.arm, a.co, a.window_end <= v_now AS done, a.calendar_known,
           EXISTS (SELECT 1 FROM act WHERE act.co = a.co AND direction = 'inbound' AND buyer_signal = 'positive') AS positive,
           EXISTS (SELECT 1 FROM act WHERE act.co = a.co AND kind = 'meeting' AND qualified) AS met,
           (SELECT count(*) FROM act WHERE act.co = a.co AND kind = 'meeting' AND qualified) AS meetings,
           EXISTS (SELECT 1 FROM act WHERE act.co = a.co AND direction = 'inbound') AS replied,
           EXISTS (SELECT 1 FROM act WHERE act.co = a.co AND buyer_signal = 'opt_out') AS opted_out,
           EXISTS (SELECT 1 FROM ev WHERE ev.co = a.co AND kind = 'complaint') AS complained,
           EXISTS (SELECT 1 FROM ev WHERE ev.co = a.co AND kind = 'bounce') AS bounced,
           EXISTS (SELECT 1 FROM th WHERE th.co = a.co AND th.late_reply_at IS NOT NULL) AS late,
           EXISTS (SELECT 1 FROM th WHERE th.co = a.co AND th.day10_outcome = 'skipped' AND th.assessment IS NOT NULL) AS skipped,
           coalesce((SELECT sum(n) FROM sent WHERE sent.co = a.co), 0) AS emails,
           coalesce((SELECT sum(n) FROM sent WHERE sent.co = a.co AND cold_step = 'day10'), 0) AS seconds,
           (SELECT count(*) FROM opp WHERE opp.co = a.co AND opp.created_at < a.window_end) AS opportunities,
           (SELECT count(*) FROM opp WHERE opp.co = a.co AND stage = 'Won' AND stage_changed_at < a.window_end) AS won,
           (SELECT count(*) FROM opp WHERE opp.co = a.co AND stage = 'Won' AND stage_changed_at >= a.window_end) AS won_later,
           -- Missing data: an answer nobody classified, a send nobody settled, a win without an amount.
           (EXISTS (SELECT 1 FROM ev WHERE ev.co = a.co AND kind = 'reply' AND NOT EXISTS
                     (SELECT 1 FROM act WHERE act.co = a.co AND direction = 'inbound' AND buyer_signal IS NOT NULL AND buyer_signal <> 'ambiguous'))
            OR EXISTS (SELECT 1 FROM act WHERE act.co = a.co AND direction = 'inbound' AND buyer_signal IS NULL)
            OR EXISTS (SELECT 1 FROM th WHERE th.co = a.co AND crm.cold_open_send(th.id))
            OR EXISTS (SELECT 1 FROM opp WHERE opp.co = a.co AND stage = 'Won' AND value IS NULL)) AS incomplete
      FROM a
  ),
  money AS (
    SELECT a.arm, opp.currency, sum(opp.value) FILTER (WHERE opp.stage_changed_at < a.window_end) AS inside, sum(opp.value) FILTER (WHERE opp.stage_changed_at >= a.window_end) AS later
      FROM a JOIN opp ON opp.co = a.co WHERE opp.stage = 'Won' AND opp.value IS NOT NULL GROUP BY 1, 2
  )
  SELECT jsonb_object_agg(g.arm, (
    SELECT jsonb_build_object(
      'assigned', count(c.co), 'observed', count(*) FILTER (WHERE done), 'pending', count(*) FILTER (WHERE NOT done),
      -- Rates compare finished windows only. Raw counts cover every assigned company so far.
      'observed_positive', count(*) FILTER (WHERE done AND positive), 'observed_met', count(*) FILTER (WHERE done AND met),
      'positive', count(*) FILTER (WHERE positive), 'met', count(*) FILTER (WHERE met), 'meetings', coalesce(sum(meetings), 0),
      'replied', count(*) FILTER (WHERE replied), 'late_replies', count(*) FILTER (WHERE late),
      'emails', coalesce(sum(emails), 0), 'second_follow_ups', coalesce(sum(seconds), 0),
      'without_second_follow_up', count(*) FILTER (WHERE c.co IS NOT NULL AND seconds = 0), 'skipped', count(*) FILTER (WHERE skipped),
      'opportunities', coalesce(sum(opportunities), 0), 'won', coalesce(sum(won), 0), 'won_later', coalesce(sum(won_later), 0),
      'won_value', (SELECT coalesce(jsonb_object_agg(coalesce(currency, 'none'), inside) FILTER (WHERE inside IS NOT NULL), '{}') FROM money WHERE money.arm = g.arm),
      'won_value_later', (SELECT coalesce(jsonb_object_agg(coalesce(currency, 'none'), later) FILTER (WHERE later IS NOT NULL), '{}') FROM money WHERE money.arm = g.arm),
      'opt_outs', count(*) FILTER (WHERE opted_out), 'complaints', count(*) FILTER (WHERE complained), 'bounces', count(*) FILTER (WHERE bounced),
      'incomplete', count(*) FILTER (WHERE incomplete), 'calendar_unknown', count(*) FILTER (WHERE NOT calendar_known))
      FROM (SELECT 1) one LEFT JOIN c ON c.arm = g.arm)) INTO out
    FROM (VALUES ('A'), ('B')) g(arm);
  RETURN jsonb_build_object('pilot', to_jsonb(k), 'arms', out, 'generated_at', v_now,
    -- Reached day 10 during the pilot and were never assigned, with why.
    'not_assigned', coalesce((SELECT jsonb_object_agg(why, n) FROM (
        SELECT CASE WHEN t.skip_reason LIKE 'left out of the pilot:%' THEN 'company identity unresolved' ELSE 'no useful second follow-up' END AS why, count(*) AS n
          FROM crm.cold_threads t WHERE t.segment = k.segment AND t.day4_outcome = 'accepted' AND t.day10_outcome = 'skipped' AND t.assessment IS NOT NULL
           AND (t.assessment->>'at')::TIMESTAMPTZ >= k.started_at AND (k.ended_at IS NULL OR (t.assessment->>'at')::TIMESTAMPTZ < k.ended_at)
           AND NOT EXISTS (SELECT 1 FROM crm.cold_pilot_assignments x WHERE crm.current_record('company', x.company_id) = crm.current_record('company', t.company_id))
         GROUP BY 1) z), '{}'),
    'merged_conflicts', (SELECT count(*) FROM (SELECT crm.current_record('company', company_id) FROM crm.cold_pilot_assignments WHERE pilot_id = k.id
                          GROUP BY 1 HAVING count(DISTINCT arm) > 1) m));
END;
$$;

-- True only while an admin has cold outreach switched on, so an agent service never tries it before.
CREATE OR REPLACE FUNCTION crm.capabilities()
RETURNS JSONB LANGUAGE sql STABLE AS $$
  SELECT '{"draft_send_phases": true, "website_intake": true}'::JSONB || jsonb_build_object('cold_follow_ups', crm.cold_enabled());
$$;

-- Archiving needs no agent, so it also runs here. It does nothing while switched off.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname = 'crm-cold-outreach';
    PERFORM cron.schedule('crm-cold-outreach', '*/15 * * * *', 'SELECT crm.run_cold_outreach()');
  END IF;
END $$;

-- ─────────────────────────────────────────
-- 9.9 · Access
-- Signed-in users read; every change goes through /api/v1/cold-outreach.
-- ─────────────────────────────────────────
DO $$
DECLARE t TEXT; fn RECORD;
BEGIN
  FOREACH t IN ARRAY ARRAY['cold_settings', 'cold_calendars', 'cold_holidays', 'cold_threads', 'cold_mail_events', 'cold_pilots', 'cold_pilot_assignments'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON crm.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON crm.%I TO authenticated, service_role', t);
    EXECUTE format('DROP POLICY IF EXISTS "%s: authenticated read" ON crm.%I', t, t);
    EXECUTE format('CREATE POLICY "%s: authenticated read" ON crm.%I FOR SELECT TO authenticated USING (true)', t, t);
  END LOOP;
  FOR fn IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p WHERE p.pronamespace = 'crm'::regnamespace
             AND (p.proname LIKE 'cold\_%' OR p.proname = ANY (ARRAY['propose_cold_outreach', 'run_cold_outreach', 'record_cold_mail', 'save_cold_settings',
                                                                    'save_cold_calendar', 'set_cold_pilot'])) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', fn.sig);
    -- The steps inside an operation (locking, closing, scheduling) are not for callers.
    IF fn.proname = ANY (ARRAY['propose_cold_outreach', 'run_cold_outreach', 'record_cold_mail', 'save_cold_settings', 'save_cold_calendar', 'set_cold_pilot',
                               'cold_action', 'cold_overview', 'cold_pilot_report', 'cold_enabled']) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', fn.sig);
    END IF;
    IF fn.proname = ANY (ARRAY['cold_overview', 'cold_pilot_report', 'cold_enabled']) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn.sig);
    END IF;
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';

COMMIT;
