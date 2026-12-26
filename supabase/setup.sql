-- ═════════════════════════════════════════════════════════════════════════════
-- ScaleJade CRM · complete database setup (tables + functions + RLS + seed data)
--
-- One file that builds the whole `crm` schema. Run it in the Supabase SQL Editor.
-- Safe to run on a NEW project or on one that already has older migrations:
-- every statement is idempotent, so running it again changes nothing.
--
-- Contents:
--   1. Core CRM          tags, companies, contacts, deals, user profiles, SMTP, templates, email drafts
--   2. Scheduled email   send-at columns + pg_cron job (needs Vault secrets, see Part 2)
--   3. Branding          company name + logo (seed: 'CRM')
--   4. Nav preferences   per-user sidebar tabs
--   5. Sales core        team members (seed: admin only), leads, evidence, activities,
--                        follow-ups, draft revisions, approvals, proposals, assessments,
--                        audit log, event outbox, rules and RPCs for /api/v1
--   6. Integrations      provider accounts (encrypted credentials), agent tools + grants,
--                        tool runs with budget reservation, prospecting profiles + runs
--   7. Commercial CRM    opportunity classification, value status, funnel, contracts, invoices,
--                        receipts, earned revenue (admin only), partners and founder capacity
--
-- An existing database can take Part 7 alone: supabase/upgrades/001-commercial-crm.sql.
--
-- After running: set ADMIN_EMAIL / ADMIN_PASSWORD in the app env. The admin login is
-- created and linked to the `admin` team member on the first /api/v1 call.
-- ═════════════════════════════════════════════════════════════════════════════

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 1 · Core CRM
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────
-- Create & expose the crm schema
-- ─────────────────────────────────────────
CREATE SCHEMA IF NOT EXISTS crm;

GRANT USAGE ON SCHEMA crm TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA crm GRANT ALL ON TABLES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA crm GRANT ALL ON SEQUENCES TO anon, authenticated, service_role;
ALTER DEFAULT PRIVILEGES IN SCHEMA crm GRANT ALL ON ROUTINES TO anon, authenticated, service_role;

-- ─────────────────────────────────────────
-- TAGS
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.tags (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name       TEXT NOT NULL,
  color      TEXT NOT NULL DEFAULT '#6366f1',
  user_id    UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.tags ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "tags: authenticated full access" ON crm.tags;
CREATE POLICY "tags: authenticated full access"
  ON crm.tags FOR ALL
  USING  (auth.role() = 'authenticated')
  WITH CHECK (auth.role() = 'authenticated');

-- ─────────────────────────────────────────
-- COMPANIES
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.companies (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name        TEXT NOT NULL,
  domain      TEXT,
  country     TEXT,
  industry    TEXT,
  description TEXT,
  email       TEXT,
  phone       TEXT,
  user_id     UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at  TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.companies ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "companies: authenticated full access" ON crm.companies;
CREATE POLICY "companies: authenticated full access"
  ON crm.companies FOR ALL
  USING  (auth.role() = 'authenticated')
  WITH CHECK (auth.role() = 'authenticated');

-- ─────────────────────────────────────────
-- CONTACTS
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.contacts (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  full_name          TEXT NOT NULL,
  email              TEXT NOT NULL,
  contact_number     TEXT,
  linkedin_url       TEXT,
  notes              TEXT,
  company_id         UUID REFERENCES crm.companies(id) ON DELETE SET NULL,
  user_id            UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  last_contacted_at  TIMESTAMPTZ,
  created_at         TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.contacts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "contacts: authenticated full access" ON crm.contacts;
CREATE POLICY "contacts: authenticated full access"
  ON crm.contacts FOR ALL
  USING  (auth.role() = 'authenticated')
  WITH CHECK (auth.role() = 'authenticated');

-- ─────────────────────────────────────────
-- CONTACT_TAGS  (join table)
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.contact_tags (
  contact_id UUID NOT NULL REFERENCES crm.contacts(id) ON DELETE CASCADE,
  tag_id     UUID NOT NULL REFERENCES crm.tags(id)    ON DELETE CASCADE,
  PRIMARY KEY (contact_id, tag_id)
);

ALTER TABLE crm.contact_tags ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "contact_tags: authenticated full access" ON crm.contact_tags;
CREATE POLICY "contact_tags: authenticated full access"
  ON crm.contact_tags FOR ALL
  USING  (auth.role() = 'authenticated')
  WITH CHECK (auth.role() = 'authenticated');

-- ─────────────────────────────────────────
-- DEALS
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.deals (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  title      TEXT NOT NULL,
  value      NUMERIC DEFAULT 0,
  stage      TEXT NOT NULL DEFAULT 'Lead'
               CHECK (stage IN ('Lead','Discovery','Proposal','Negotiation','Won','Lost')),
  notes      TEXT,
  contact_id UUID REFERENCES crm.contacts(id) ON DELETE CASCADE,
  user_id    UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.deals ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "deals: authenticated full access" ON crm.deals;
CREATE POLICY "deals: authenticated full access"
  ON crm.deals FOR ALL
  USING  (auth.role() = 'authenticated')
  WITH CHECK (auth.role() = 'authenticated');

-- ─────────────────────────────────────────
-- USER PROFILES  (mirror of auth.users)
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.user_profiles (
  id         UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  email      TEXT NOT NULL,
  created_at TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.user_profiles ENABLE ROW LEVEL SECURITY;

-- All authenticated users can see the list
DROP POLICY IF EXISTS "user_profiles: authenticated read all" ON crm.user_profiles;
CREATE POLICY "user_profiles: authenticated read all"
  ON crm.user_profiles FOR SELECT
  USING (auth.role() = 'authenticated');

-- Auto-create profile on signup
CREATE OR REPLACE FUNCTION crm.handle_new_user()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER AS $$
BEGIN
  INSERT INTO crm.user_profiles (id, email, created_at)
  VALUES (NEW.id, NEW.email, NEW.created_at)
  ON CONFLICT (id) DO NOTHING;
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS on_auth_user_created ON auth.users;
CREATE TRIGGER on_auth_user_created
  AFTER INSERT ON auth.users
  FOR EACH ROW EXECUTE FUNCTION crm.handle_new_user();

-- ─────────────────────────────────────────
-- SMTP CONFIGS  (per user — personal credentials)
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.smtp_configs (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    UUID NOT NULL UNIQUE REFERENCES auth.users(id) ON DELETE CASCADE,
  host       TEXT NOT NULL DEFAULT '',
  port       INTEGER NOT NULL DEFAULT 587,
  secure     BOOLEAN NOT NULL DEFAULT false,
  username   TEXT NOT NULL DEFAULT '',
  password   TEXT NOT NULL DEFAULT '',
  from_name  TEXT NOT NULL DEFAULT '',
  from_email TEXT NOT NULL DEFAULT '',
  created_at TIMESTAMPTZ DEFAULT now(),
  updated_at TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.smtp_configs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "smtp_configs: owner full access" ON crm.smtp_configs;
CREATE POLICY "smtp_configs: owner full access"
  ON crm.smtp_configs FOR ALL
  USING  (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- ─────────────────────────────────────────
-- EMAIL TEMPLATES
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.email_templates (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name         TEXT NOT NULL,
  subject      TEXT NOT NULL DEFAULT '',
  html_content TEXT NOT NULL DEFAULT '',
  user_id      UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  created_at   TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.email_templates ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "email_templates: authenticated full access" ON crm.email_templates;
CREATE POLICY "email_templates: authenticated full access"
  ON crm.email_templates FOR ALL
  USING  (auth.role() = 'authenticated')
  WITH CHECK (auth.role() = 'authenticated');

-- ─────────────────────────────────────────
-- EMAIL DRAFTS  (per user — private)
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.email_drafts (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id    UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  subject    TEXT NOT NULL DEFAULT '',
  body       TEXT NOT NULL DEFAULT '',
  is_html    BOOLEAN NOT NULL DEFAULT false,
  recipients JSONB NOT NULL DEFAULT '[]',
  created_at TIMESTAMPTZ DEFAULT now(),
  updated_at TIMESTAMPTZ DEFAULT now()
);

ALTER TABLE crm.email_drafts ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "email_drafts: owner full access" ON crm.email_drafts;
CREATE POLICY "email_drafts: owner full access"
  ON crm.email_drafts FOR ALL
  USING  (auth.uid() = user_id)
  WITH CHECK (auth.uid() = user_id);

-- ─────────────────────────────────────────
-- INDEXES
-- ─────────────────────────────────────────
CREATE INDEX IF NOT EXISTS tags_user_id_idx ON crm.tags(user_id);
CREATE INDEX IF NOT EXISTS companies_user_id_idx ON crm.companies(user_id);
CREATE INDEX IF NOT EXISTS contacts_user_id_idx ON crm.contacts(user_id);
CREATE INDEX IF NOT EXISTS contacts_company_id_idx ON crm.contacts(company_id);
CREATE INDEX IF NOT EXISTS deals_user_id_idx ON crm.deals(user_id);
CREATE INDEX IF NOT EXISTS deals_stage_idx ON crm.deals(stage);
CREATE INDEX IF NOT EXISTS email_templates_user_id_idx ON crm.email_templates(user_id);
CREATE INDEX IF NOT EXISTS smtp_configs_user_id_idx ON crm.smtp_configs(user_id);
CREATE INDEX IF NOT EXISTS email_drafts_user_id_idx ON crm.email_drafts(user_id);

-- ─────────────────────────────────────────
-- BACKFILL existing auth users into profiles
-- ─────────────────────────────────────────
INSERT INTO crm.user_profiles (id, email, created_at)
SELECT id, email, created_at FROM auth.users
ON CONFLICT (id) DO NOTHING;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 2 · Scheduled email sending
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────────────────────────────────────────
-- Scheduled email sending
--
-- Adds a "send at" time + status to email_drafts, then wires up pg_cron + pg_net
-- to invoke the `process-scheduled-emails` edge function once a minute. The edge
-- function claims any draft whose scheduled_at has passed and sends it.
-- ─────────────────────────────────────────────────────────────────────────────

-- 1. Schema ───────────────────────────────────────────────────────────────────
ALTER TABLE crm.email_drafts
  ADD COLUMN IF NOT EXISTS status       TEXT NOT NULL DEFAULT 'draft'
    CHECK (status IN ('draft', 'scheduled', 'sending', 'sent', 'failed')),
  ADD COLUMN IF NOT EXISTS scheduled_at TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS last_error   TEXT;

-- Fast lookup of the drafts the worker needs each tick.
CREATE INDEX IF NOT EXISTS email_drafts_due_idx
  ON crm.email_drafts (scheduled_at)
  WHERE status = 'scheduled';

-- (RLS is unchanged — the existing "owner full access" policy already lets a user
--  set status/scheduled_at on their own drafts. The worker uses the service role,
--  which bypasses RLS.)


-- 2. Extensions + cron job ──────────────────────────────────────────────────
-- pg_cron + pg_net call the `process-scheduled-emails` edge function every minute.
-- Needs two Vault secrets, created ONCE (fill in real values):
--   select vault.create_secret('https://<project-ref>.supabase.co', 'project_url');
--   select vault.create_secret('<A_LONG_RANDOM_STRING>',           'cron_secret');
-- and the same secret on the edge function:  supabase secrets set CRON_SECRET=<...>
-- Skipped automatically where pg_cron / pg_net are not available.
DO $setup$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_cron') THEN
    CREATE EXTENSION IF NOT EXISTS pg_cron;
  END IF;
  IF EXISTS (SELECT 1 FROM pg_available_extensions WHERE name = 'pg_net') THEN
    CREATE EXTENSION IF NOT EXISTS pg_net;
  END IF;

  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron')
     AND EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_net') THEN
    PERFORM cron.schedule(
      'process-scheduled-emails',
      '* * * * *',
      $job$
      select net.http_post(
        url     := (select decrypted_secret from vault.decrypted_secrets where name = 'project_url')
                   || '/functions/v1/process-scheduled-emails',
        headers := jsonb_build_object(
          'Content-Type',  'application/json',
          'x-cron-secret', (select decrypted_secret from vault.decrypted_secrets where name = 'cron_secret')
        ),
        body    := '{}'::jsonb
      );
      $job$
    );
  END IF;
END $setup$;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 3 · Branding (seeded)
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────────────────────────────────────────
-- App branding (company name + logo)
--
-- A single global row holds the workspace's company name and logo. It's shown in
-- the sidebar, the mobile nav, and the (unauthenticated) login screen, so the row
-- is PUBLICLY READABLE. Authenticated users can update it from Settings.
-- The logo is stored inline as a base64 data URL, so no storage bucket is needed
-- and the login page can render it without a session.
-- ─────────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS crm.branding (
  -- Singleton: the CHECK + default pin every row to id = true.
  id           BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),
  company_name TEXT NOT NULL DEFAULT 'CRM',
  logo_url     TEXT,
  updated_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Seed the default row.
INSERT INTO crm.branding (id, company_name) VALUES (true, 'CRM')
  ON CONFLICT (id) DO NOTHING;

ALTER TABLE crm.branding ENABLE ROW LEVEL SECURITY;

-- Anyone (including the login screen) may read branding.
DROP POLICY IF EXISTS "branding: public read" ON crm.branding;
CREATE POLICY "branding: public read"
  ON crm.branding FOR SELECT
  USING (true);

-- Signed-in users may update it.
DROP POLICY IF EXISTS "branding: authenticated update" ON crm.branding;
CREATE POLICY "branding: authenticated update"
  ON crm.branding FOR UPDATE TO authenticated
  USING (true) WITH CHECK (true);

-- Grants (RLS still applies on top of these).
GRANT USAGE ON SCHEMA crm TO anon;
GRANT SELECT ON crm.branding TO anon;
GRANT SELECT, UPDATE ON crm.branding TO authenticated;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 4 · Sidebar navigation preferences
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────────────────────────────────────────
-- Sidebar navigation preferences (per user)
--
-- One row per user. `tabs` is a jsonb map of nav key -> boolean visibility,
-- e.g. {"pipeline": false, "storage": false}. A missing key means VISIBLE, so
-- every tab defaults to shown (true) and newly added tabs appear automatically.
-- The Settings tab itself can never be hidden (enforced in the UI) so users
-- can always get back here.
-- ─────────────────────────────────────────────────────────────────────────────

CREATE TABLE IF NOT EXISTS crm.nav_prefs (
  user_id    UUID PRIMARY KEY REFERENCES auth.users(id) ON DELETE CASCADE,
  tabs       JSONB NOT NULL DEFAULT '{}'::jsonb,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

ALTER TABLE crm.nav_prefs ENABLE ROW LEVEL SECURITY;

DROP POLICY IF EXISTS "nav_prefs: own read" ON crm.nav_prefs;
CREATE POLICY "nav_prefs: own read"
  ON crm.nav_prefs FOR SELECT TO authenticated
  USING (user_id = auth.uid());

DROP POLICY IF EXISTS "nav_prefs: own insert" ON crm.nav_prefs;
CREATE POLICY "nav_prefs: own insert"
  ON crm.nav_prefs FOR INSERT TO authenticated
  WITH CHECK (user_id = auth.uid());

DROP POLICY IF EXISTS "nav_prefs: own update" ON crm.nav_prefs;
CREATE POLICY "nav_prefs: own update"
  ON crm.nav_prefs FOR UPDATE TO authenticated
  USING (user_id = auth.uid()) WITH CHECK (user_id = auth.uid());

GRANT SELECT, INSERT, UPDATE ON crm.nav_prefs TO authenticated;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 5 · Sales core for the AI sales team (seeded)
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────────────────────────────────────────
-- 005 · Sales core (ScaleJade AI sales team brief, P0 · Phase 2)
--
-- Adds the records the agent service needs to run one sales cycle end to end:
--   team members, richer companies/contacts, leads + evidence, duplicate review,
--   deal owner/currency/version/stage history, participants, unified activities,
--   follow-ups, immutable draft revisions + approvals, proposals, technical and
--   commercial assessments, audit log, event outbox and idempotency keys.
--
-- Rules enforced in the database (not only in the API) so neither the UI nor an
-- agent can bypass them:
--   * only a team member with can_approve may decide an approval
--   * a new draft revision expires every approval of older revisions
--   * approving or sending a draft is refused while any recipient is suppressed
--   * an inbound buyer message pauses open outreach follow-ups for that buyer
--   * stage changes are recorded with time in stage
--   * domain events are written to the outbox in the same transaction
-- Timestamps are UTC (timestamptz). Money is NUMERIC + ISO 4217 currency code.
-- ─────────────────────────────────────────────────────────────────────────────

-- ═════════════════════════════════════════
-- TEAM MEMBERS (the admin + the five AI roles)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.team_members (
  key           TEXT PRIMARY KEY,                       -- 'admin', 'nadia', ...
  display_name  TEXT NOT NULL,
  title         TEXT NOT NULL,
  kind          TEXT NOT NULL CHECK (kind IN ('human', 'agent')),
  runtime       TEXT CHECK (runtime IN ('codex', 'claude_code')),
  can_approve   BOOLEAN NOT NULL DEFAULT false,
  auth_user_id  UUID UNIQUE REFERENCES auth.users(id) ON DELETE SET NULL,
  lark_user_id  TEXT UNIQUE,
  time_zone     TEXT NOT NULL DEFAULT 'Asia/Jakarta',
  active        BOOLEAN NOT NULL DEFAULT true,
  CHECK (NOT can_approve OR kind = 'human')              -- an agent can never approve
);

-- Only the admin is seeded. It is linked to the ADMIN_EMAIL account on the first API call
-- (lib/admin.ts) and is the only approver.
INSERT INTO crm.team_members (key, display_name, title, kind, runtime, can_approve)
VALUES ('admin', 'Admin', 'Founder', 'human', NULL, true)
ON CONFLICT (key) DO NOTHING;

-- Add the AI agents yourself (kind 'agent', can_approve false), e.g.:
--   INSERT INTO crm.team_members (key, display_name, title, kind, runtime)
--   VALUES ('raka', 'Raka Wijaya', 'Business Development Representative', 'agent', 'codex');
-- The rules use these keys when the rows exist: 'raka' (sourced leads, cold outreach),
-- 'adrian' (inbound leads, positive replies), 'clara' (may resolve duplicates, default
-- reminder owner). If a key is missing the rule leaves the owner unset or uses 'admin'.

-- ═════════════════════════════════════════
-- ROLES (managed by an admin in Settings → Users)
--   admin  : human, can_approve, manages roles and agents
--   member : human, uses the CRM, cannot approve
--   agent  : AI role used by the agent service (X-Actor); never an approver
-- team_members is read-only for signed-in users; changes go through these
-- functions, which check that the caller is an active admin.
-- ═════════════════════════════════════════
-- Set by the app when an admin bans a login (the ban itself is applied in Supabase Auth).
ALTER TABLE crm.user_profiles ADD COLUMN IF NOT EXISTS banned_at TIMESTAMPTZ;

CREATE OR REPLACE FUNCTION crm.is_admin(p_uid UUID DEFAULT auth.uid())
RETURNS BOOLEAN LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT p_uid IS NOT NULL AND EXISTS (
    SELECT 1 FROM crm.team_members
     WHERE auth_user_id = p_uid AND kind = 'human' AND can_approve AND active);
$$;

-- Set a signed-in user's role: 'admin', 'member' or 'none' (removes them from the team).
CREATE OR REPLACE FUNCTION crm.set_user_role(p_user UUID, p_role TEXT, p_display_name TEXT DEFAULT NULL, p_title TEXT DEFAULT NULL)
RETURNS crm.team_members LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  m       crm.team_members%ROWTYPE;
  v_email TEXT;
  v_base  TEXT;
  v_key   TEXT;
  n       INTEGER := 1;
  v_actor TEXT;
BEGIN
  IF NOT crm.is_admin() THEN
    RAISE EXCEPTION 'only an admin can change roles' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_role NOT IN ('admin', 'member', 'none') THEN
    RAISE EXCEPTION 'role must be admin, member or none' USING ERRCODE = 'check_violation';
  END IF;
  SELECT key INTO v_actor FROM crm.team_members WHERE auth_user_id = auth.uid();
  SELECT email INTO v_email FROM crm.user_profiles WHERE id = p_user;
  IF v_email IS NULL THEN RAISE EXCEPTION 'user not found' USING ERRCODE = 'no_data_found'; END IF;
  IF p_role <> 'none' AND EXISTS (SELECT 1 FROM crm.user_profiles WHERE id = p_user AND banned_at IS NOT NULL) THEN
    RAISE EXCEPTION 'this user is banned; unban them first' USING ERRCODE = 'check_violation';
  END IF;

  SELECT * INTO m FROM crm.team_members WHERE auth_user_id = p_user FOR UPDATE;

  -- Never leave the CRM without an admin.
  IF m.key IS NOT NULL AND m.can_approve AND m.active AND p_role <> 'admin'
     AND (SELECT count(*) FROM crm.team_members
           WHERE kind = 'human' AND can_approve AND active AND auth_user_id IS NOT NULL) <= 1 THEN
    RAISE EXCEPTION 'cannot remove the last admin; make someone else admin first' USING ERRCODE = 'check_violation';
  END IF;

  IF m.key IS NULL THEN
    IF p_role = 'none' THEN RETURN NULL; END IF;
    v_base := trim(BOTH '_' FROM regexp_replace(lower(split_part(v_email, '@', 1)), '[^a-z0-9]+', '_', 'g'));
    IF v_base !~ '^[a-z]' THEN v_base := 'user_' || v_base; END IF;
    v_key := v_base;
    WHILE EXISTS (SELECT 1 FROM crm.team_members WHERE key = v_key) LOOP
      n := n + 1; v_key := v_base || '_' || n;
    END LOOP;
    INSERT INTO crm.team_members (key, display_name, title, kind, can_approve, auth_user_id, active)
    VALUES (v_key, coalesce(nullif(trim(p_display_name), ''), split_part(v_email, '@', 1)),
            coalesce(nullif(trim(p_title), ''), CASE p_role WHEN 'admin' THEN 'Admin' ELSE 'Member' END),
            'human', p_role = 'admin', p_user, true)
    RETURNING * INTO m;
  ELSE
    UPDATE crm.team_members SET
      can_approve  = (p_role = 'admin'),
      active       = (p_role <> 'none'),
      display_name = coalesce(nullif(trim(p_display_name), ''), display_name),
      title        = coalesce(nullif(trim(p_title), ''), title)
    WHERE key = m.key
    RETURNING * INTO m;
  END IF;

  INSERT INTO crm.audit_log (actor, initiator, entity, entity_id, action, changes)
  VALUES (coalesce(v_actor, 'user:' || auth.uid()), v_actor, 'team_member', m.key, 'set_role',
          jsonb_build_object('user_id', p_user, 'email', v_email, 'role', p_role,
                             'display_name', m.display_name, 'title', m.title));
  RETURN m;
END;
$$;

-- Add or edit an AI agent. Keys are permanent (records reference them); deactivate instead of deleting.
CREATE OR REPLACE FUNCTION crm.upsert_agent(p_key TEXT, p_display_name TEXT, p_title TEXT, p_runtime TEXT, p_active BOOLEAN DEFAULT true)
RETURNS crm.team_members LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  m       crm.team_members%ROWTYPE;
  v_actor TEXT;
BEGIN
  IF NOT crm.is_admin() THEN
    RAISE EXCEPTION 'only an admin can manage agents' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_key IS NULL OR p_key !~ '^[a-z][a-z0-9_-]{1,40}$' THEN
    RAISE EXCEPTION 'agent key must be lowercase letters, digits, - or _ (e.g. raka)' USING ERRCODE = 'check_violation';
  END IF;
  IF nullif(trim(p_display_name), '') IS NULL OR nullif(trim(p_title), '') IS NULL THEN
    RAISE EXCEPTION 'name and title are required' USING ERRCODE = 'check_violation';
  END IF;
  IF EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_key AND kind <> 'agent') THEN
    RAISE EXCEPTION 'key % belongs to a person' , p_key USING ERRCODE = 'check_violation';
  END IF;
  SELECT key INTO v_actor FROM crm.team_members WHERE auth_user_id = auth.uid();

  INSERT INTO crm.team_members (key, display_name, title, kind, runtime, can_approve, active)
  VALUES (p_key, trim(p_display_name), trim(p_title), 'agent', nullif(p_runtime, ''), false, coalesce(p_active, true))
  ON CONFLICT (key) DO UPDATE SET
    display_name = EXCLUDED.display_name, title = EXCLUDED.title,
    runtime = EXCLUDED.runtime, active = EXCLUDED.active
  RETURNING * INTO m;

  INSERT INTO crm.audit_log (actor, initiator, entity, entity_id, action, changes)
  VALUES (coalesce(v_actor, 'user:' || auth.uid()), v_actor, 'team_member', m.key, 'upsert_agent', to_jsonb(m));
  RETURN m;
END;
$$;

-- Returns the key if that team member exists and is active, else NULL.
CREATE OR REPLACE FUNCTION crm.member(p_key TEXT)
RETURNS TEXT LANGUAGE sql STABLE AS $$
  SELECT key FROM crm.team_members WHERE key = p_key AND active;
$$;

-- The RPCs below take the acting team member as a parameter because the API calls them with
-- the service role. A signed-in user calling one directly may only act as themselves, so
-- nobody can pass p_actor = 'admin' to mark a deal Won.
CREATE OR REPLACE FUNCTION crm.assert_actor(p_actor TEXT)
RETURNS VOID LANGUAGE plpgsql STABLE AS $$
BEGIN
  IF auth.uid() IS NOT NULL AND NOT EXISTS (
    SELECT 1 FROM crm.team_members WHERE key = p_actor AND auth_user_id = auth.uid() AND active
  ) THEN
    RAISE EXCEPTION 'you cannot act as %', p_actor USING ERRCODE = 'insufficient_privilege';
  END IF;
END;
$$;

-- ═════════════════════════════════════════
-- COMPANIES / CONTACTS · extra fields
-- ═════════════════════════════════════════
ALTER TABLE crm.companies
  ADD COLUMN IF NOT EXISTS normalized_domain TEXT
    GENERATED ALWAYS AS (
      NULLIF(regexp_replace(lower(trim(coalesce(domain, ''))), '^(https?://)?(www\.)?([^/]+).*$', '\3'), '')
    ) STORED;
CREATE INDEX IF NOT EXISTS companies_normalized_domain_idx ON crm.companies (normalized_domain);

ALTER TABLE crm.contacts
  ADD COLUMN IF NOT EXISTS job_title         TEXT,
  ADD COLUMN IF NOT EXISTS email_verified    BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS phone_e164        TEXT CHECK (phone_e164 IS NULL OR phone_e164 ~ '^\+[1-9][0-9]{6,14}$'),
  ADD COLUMN IF NOT EXISTS whatsapp_id       TEXT,
  ADD COLUMN IF NOT EXISTS preferred_channel TEXT CHECK (preferred_channel IN ('email', 'whatsapp', 'phone', 'linkedin', 'other')),
  ADD COLUMN IF NOT EXISTS language          TEXT,
  ADD COLUMN IF NOT EXISTS time_zone         TEXT,
  -- Suppression (opt-out). Scope 'all' blocks every channel; otherwise one channel.
  ADD COLUMN IF NOT EXISTS do_not_contact    BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS dnc_scope         TEXT CHECK (dnc_scope IN ('all', 'email', 'whatsapp', 'phone', 'linkedin')),
  ADD COLUMN IF NOT EXISTS dnc_reason        TEXT,
  ADD COLUMN IF NOT EXISTS dnc_at            TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS normalized_email  TEXT GENERATED ALWAYS AS (lower(trim(email))) STORED;

CREATE INDEX IF NOT EXISTS contacts_normalized_email_idx ON crm.contacts (normalized_email);
CREATE INDEX IF NOT EXISTS contacts_phone_e164_idx       ON crm.contacts (phone_e164);
CREATE INDEX IF NOT EXISTS contacts_whatsapp_id_idx      ON crm.contacts (whatsapp_id);

-- Is this contact blocked for this channel?
CREATE OR REPLACE FUNCTION crm.contact_suppressed(p_contact UUID, p_channel TEXT)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
  SELECT EXISTS (
    SELECT 1 FROM crm.contacts
    WHERE id = p_contact AND do_not_contact
      AND (dnc_scope IS NULL OR dnc_scope = 'all' OR dnc_scope = p_channel)
  );
$$;

-- ═════════════════════════════════════════
-- DUPLICATE REVIEW (flag only — never auto-merge on a shared domain)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.duplicate_reviews (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  entity       TEXT NOT NULL CHECK (entity IN ('contact', 'company', 'lead')),
  record_a     UUID NOT NULL,
  record_b     UUID NOT NULL,
  match_reasons TEXT[] NOT NULL DEFAULT '{}',
  status       TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'merged', 'distinct')),
  flagged_by   TEXT REFERENCES crm.team_members(key),
  decided_by   TEXT REFERENCES crm.team_members(key),
  decided_at   TIMESTAMPTZ,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (record_a < record_b),                         -- store each pair once, in order
  UNIQUE (entity, record_a, record_b)
);

-- ═════════════════════════════════════════
-- DEALS · owner, currency, version, lifecycle stages
-- ═════════════════════════════════════════
ALTER TABLE crm.deals DROP CONSTRAINT IF EXISTS deals_stage_check;
UPDATE crm.deals SET stage = 'New'           WHERE stage = 'Lead';
UPDATE crm.deals SET stage = 'Proposal sent' WHERE stage = 'Proposal';
ALTER TABLE crm.deals ALTER COLUMN stage SET DEFAULT 'New';
ALTER TABLE crm.deals ADD CONSTRAINT deals_stage_check CHECK (stage IN (
  'New', 'Qualified', 'Contacted', 'Discovery', 'Solution review',
  'Proposal sent', 'Negotiation', 'Won', 'Lost'
));

ALTER TABLE crm.deals
  ADD COLUMN IF NOT EXISTS company_id       UUID REFERENCES crm.companies(id) ON DELETE SET NULL,
  ADD COLUMN IF NOT EXISTS owner            TEXT REFERENCES crm.team_members(key),
  ADD COLUMN IF NOT EXISTS currency         CHAR(3) NOT NULL DEFAULT 'USD' CHECK (currency ~ '^[A-Z]{3}$'),
  ADD COLUMN IF NOT EXISTS source           TEXT,
  ADD COLUMN IF NOT EXISTS next_action      TEXT,
  ADD COLUMN IF NOT EXISTS next_review_at   TIMESTAMPTZ,
  ADD COLUMN IF NOT EXISTS waiting_reason   TEXT,
  ADD COLUMN IF NOT EXISTS forecast_status  TEXT NOT NULL DEFAULT 'active'
    CHECK (forecast_status IN ('active', 'monitor', 'disqualified', 'do_not_contact')),
  ADD COLUMN IF NOT EXISTS closed_reason    TEXT,
  ADD COLUMN IF NOT EXISTS stage_changed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  ADD COLUMN IF NOT EXISTS version          INTEGER NOT NULL DEFAULT 1,
  ADD COLUMN IF NOT EXISTS updated_at       TIMESTAMPTZ NOT NULL DEFAULT now();

-- `value` stays as the estimated amount. It is never booked revenue; proposals
-- hold quoted amounts and only a Won stage confirmed by the admin counts.
COMMENT ON COLUMN crm.deals.value IS 'Estimated value in deals.currency. Not booked revenue.';

ALTER TABLE crm.deals ALTER COLUMN value TYPE NUMERIC(18, 2);

CREATE INDEX IF NOT EXISTS deals_owner_idx      ON crm.deals (owner);
CREATE INDEX IF NOT EXISTS deals_company_idx    ON crm.deals (company_id);
CREATE INDEX IF NOT EXISTS deals_next_review_idx ON crm.deals (next_review_at);

CREATE TABLE IF NOT EXISTS crm.deal_stage_history (
  id           BIGSERIAL PRIMARY KEY,
  deal_id      UUID NOT NULL REFERENCES crm.deals(id) ON DELETE CASCADE,
  from_stage   TEXT,
  to_stage     TEXT NOT NULL,
  changed_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  seconds_in_previous_stage BIGINT
);
CREATE INDEX IF NOT EXISTS deal_stage_history_deal_idx ON crm.deal_stage_history (deal_id, changed_at);

CREATE TABLE IF NOT EXISTS crm.deal_participants (
  deal_id    UUID NOT NULL REFERENCES crm.deals(id) ON DELETE CASCADE,
  contact_id UUID NOT NULL REFERENCES crm.contacts(id) ON DELETE CASCADE,
  role       TEXT,                                       -- 'CTO', 'procurement', ...
  is_primary BOOLEAN NOT NULL DEFAULT false,
  added_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (deal_id, contact_id)
);

-- Existing single contact becomes the primary participant.
INSERT INTO crm.deal_participants (deal_id, contact_id, is_primary)
SELECT id, contact_id, true FROM crm.deals WHERE contact_id IS NOT NULL
ON CONFLICT DO NOTHING;

-- ═════════════════════════════════════════
-- LEADS + EVIDENCE + QUALIFICATION
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.leads (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id             UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  title               TEXT NOT NULL,
  company_id          UUID REFERENCES crm.companies(id) ON DELETE SET NULL,
  contact_id          UUID REFERENCES crm.contacts(id) ON DELETE SET NULL,
  owner               TEXT REFERENCES crm.team_members(key),
  -- Source
  source_type         TEXT NOT NULL CHECK (source_type IN
                        ('manual', 'event', 'forwarded_brief', 'import', 'inbound', 'marketplace',
                         'procurement', 'community', 'referral', 'other')),
  source_name         TEXT NOT NULL,                     -- 'upwork', 'gebiz', 'luma', 'manual' ...
  source_external_id  TEXT,                              -- listing id, notice no., message id
  source_url          TEXT,
  source_published_at TIMESTAMPTZ,
  captured_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  source_excerpt      TEXT,
  source_owner        TEXT,                              -- who supplied it
  -- Qualification
  project             TEXT,
  geography           TEXT,
  buyer_role          TEXT,
  vendor_intent       TEXT NOT NULL DEFAULT 'unknown'
                        CHECK (vendor_intent IN ('explicit', 'inferred', 'none', 'unknown')),
  technical_fit       TEXT,
  procurement_route   TEXT,
  eligibility         TEXT,
  deadline_at         TIMESTAMPTZ,
  unknowns            TEXT[] NOT NULL DEFAULT '{}',
  decision            TEXT CHECK (decision IN ('pursue', 'research', 'monitor', 'skip')),
  decision_reason     TEXT,
  status              TEXT NOT NULL DEFAULT 'new'
                        CHECK (status IN ('new', 'qualifying', 'qualified', 'monitor', 'skipped', 'converted')),
  deal_id             UUID REFERENCES crm.deals(id) ON DELETE SET NULL,
  version             INTEGER NOT NULL DEFAULT 1,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (decision IS NULL OR decision_reason IS NOT NULL)
);

-- Re-importing the same listing never creates a second lead. A second project at
-- the same company has a different external id (or none) and stays distinct.
CREATE UNIQUE INDEX IF NOT EXISTS leads_source_dedupe_idx
  ON crm.leads (user_id, source_name, source_external_id)
  WHERE source_external_id IS NOT NULL;
-- One lead per listing page and named project: see leads_source_url_project_idx in Part 8.
CREATE INDEX IF NOT EXISTS leads_company_idx ON crm.leads (company_id);
CREATE INDEX IF NOT EXISTS leads_status_idx  ON crm.leads (status);

ALTER TABLE crm.deals ADD COLUMN IF NOT EXISTS lead_id UUID REFERENCES crm.leads(id) ON DELETE SET NULL;

-- Prospecting fields (integration work order §8). `opportunity_key` merges the same
-- opportunity found by different sources into one lead; a different project at the
-- same company gets a different key and stays separate.
ALTER TABLE crm.companies ADD COLUMN IF NOT EXISTS size_range TEXT;
ALTER TABLE crm.leads
  ADD COLUMN IF NOT EXISTS origin              TEXT NOT NULL DEFAULT 'manual'
    CHECK (origin IN ('discovered', 'imported', 'manual', 'inbound')),
  ADD COLUMN IF NOT EXISTS opportunity_key     TEXT,
  ADD COLUMN IF NOT EXISTS company_size        TEXT,
  ADD COLUMN IF NOT EXISTS decision_maker_name TEXT,
  ADD COLUMN IF NOT EXISTS buying_signals      TEXT[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS inferred_needs      TEXT[] NOT NULL DEFAULT '{}',
  ADD COLUMN IF NOT EXISTS relevant_service    TEXT,
  ADD COLUMN IF NOT EXISTS qualification_score INTEGER CHECK (qualification_score BETWEEN 0 AND 100),
  ADD COLUMN IF NOT EXISTS score_reasoning     TEXT,
  ADD COLUMN IF NOT EXISTS recommended_action  TEXT,
  ADD COLUMN IF NOT EXISTS prospecting_run_id  UUID,
  ADD COLUMN IF NOT EXISTS tool_run_id         UUID;
-- 'discovery' = found by a prospecting tool (Apollo, Apify, ...): merged per company across sources.
ALTER TABLE crm.leads DROP CONSTRAINT IF EXISTS leads_source_type_check;
ALTER TABLE crm.leads ADD CONSTRAINT leads_source_type_check CHECK (source_type IN
  ('manual', 'event', 'forwarded_brief', 'import', 'inbound', 'marketplace',
   'procurement', 'community', 'referral', 'discovery', 'other'));
CREATE UNIQUE INDEX IF NOT EXISTS leads_opportunity_key_idx
  ON crm.leads (user_id, opportunity_key) WHERE opportunity_key IS NOT NULL;

CREATE TABLE IF NOT EXISTS crm.lead_evidence (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  lead_id      UUID NOT NULL REFERENCES crm.leads(id) ON DELETE CASCADE,
  kind         TEXT NOT NULL CHECK (kind IN
                 ('vendor_request', 'buyer_brief', 'tender_notice', 'job_post', 'news',
                  'directory', 'event_note', 'conversation', 'other')),
  strength     TEXT NOT NULL DEFAULT 'weak' CHECK (strength IN ('strong', 'medium', 'weak')),
  url          TEXT,
  excerpt      TEXT,
  published_at TIMESTAMPTZ,
  captured_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  captured_by  TEXT REFERENCES crm.team_members(key),
  note         TEXT
);
CREATE INDEX IF NOT EXISTS lead_evidence_lead_idx ON crm.lead_evidence (lead_id);
-- Which source produced this evidence (provider + its record id), so one lead can hold
-- evidence from several sources.
ALTER TABLE crm.lead_evidence
  ADD COLUMN IF NOT EXISTS source_name      TEXT,
  ADD COLUMN IF NOT EXISTS source_record_id TEXT,
  ADD COLUMN IF NOT EXISTS simulated        BOOLEAN NOT NULL DEFAULT false;

-- A hiring post / directory match alone can never mark vendor intent explicit.
CREATE OR REPLACE FUNCTION crm.check_lead_vendor_intent()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.vendor_intent = 'explicit' AND NOT EXISTS (
    SELECT 1 FROM crm.lead_evidence
    WHERE lead_id = NEW.id AND kind IN ('vendor_request', 'buyer_brief', 'tender_notice', 'conversation')
  ) THEN
    RAISE EXCEPTION 'explicit vendor intent needs vendor_request, buyer_brief, tender_notice or conversation evidence'
      USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS leads_explicit_intent_evidence ON crm.leads;
CREATE CONSTRAINT TRIGGER leads_explicit_intent_evidence
  AFTER INSERT OR UPDATE OF vendor_intent ON crm.leads
  DEFERRABLE INITIALLY DEFERRED
  FOR EACH ROW EXECUTE FUNCTION crm.check_lead_vendor_intent();

-- ═════════════════════════════════════════
-- ACTIVITIES (unified timeline)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.activities (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id             UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  deal_id             UUID REFERENCES crm.deals(id) ON DELETE CASCADE,
  lead_id             UUID REFERENCES crm.leads(id) ON DELETE CASCADE,
  contact_id          UUID REFERENCES crm.contacts(id) ON DELETE SET NULL,
  kind                TEXT NOT NULL CHECK (kind IN
                        ('email', 'whatsapp', 'meeting', 'call', 'note', 'document',
                         'assignment', 'approval', 'status_change', 'other')),
  direction           TEXT NOT NULL DEFAULT 'internal' CHECK (direction IN ('inbound', 'outbound', 'internal')),
  -- internal note vs. draft vs. message actually delivered to / received from buyer
  visibility          TEXT NOT NULL DEFAULT 'internal' CHECK (visibility IN ('internal', 'draft', 'delivered')),
  -- Buyer intent read from an inbound message; drives pausing / ownership changes.
  buyer_signal        TEXT CHECK (buyer_signal IN
                        ('positive', 'neutral', 'ambiguous', 'rejection', 'opt_out', 'reconnect_later')),
  occurred_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  subject             TEXT,
  body                TEXT,
  provider            TEXT,                               -- 'gmail', 'whatsapp', 'manual'
  provider_account    TEXT,
  provider_message_id TEXT,
  actor               TEXT REFERENCES crm.team_members(key),
  task_ref            TEXT,                               -- agent-service task id
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (deal_id IS NOT NULL OR lead_id IS NOT NULL OR contact_id IS NOT NULL)
);
CREATE UNIQUE INDEX IF NOT EXISTS activities_provider_dedupe_idx
  ON crm.activities (provider_account, provider_message_id)
  WHERE provider_message_id IS NOT NULL;
-- Date the buyer asked to be contacted again (with buyer_signal 'reconnect_later').
ALTER TABLE crm.activities ADD COLUMN IF NOT EXISTS reconnect_at TIMESTAMPTZ;
CREATE INDEX IF NOT EXISTS activities_deal_idx    ON crm.activities (deal_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS activities_lead_idx    ON crm.activities (lead_id, occurred_at DESC);
CREATE INDEX IF NOT EXISTS activities_contact_idx ON crm.activities (contact_id, occurred_at DESC);

-- ═════════════════════════════════════════
-- FOLLOW-UPS (sales actions; execution tasks live in the agent service)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.follow_ups (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id             UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  deal_id             UUID REFERENCES crm.deals(id) ON DELETE CASCADE,
  lead_id             UUID REFERENCES crm.leads(id) ON DELETE CASCADE,
  contact_id          UUID REFERENCES crm.contacts(id) ON DELETE SET NULL,
  action              TEXT NOT NULL,
  kind                TEXT NOT NULL DEFAULT 'reply' CHECK (kind IN ('outreach', 'reply', 'internal', 'reminder')),
  owner               TEXT NOT NULL REFERENCES crm.team_members(key),
  due_at              TIMESTAMPTZ NOT NULL,
  time_zone           TEXT NOT NULL DEFAULT 'Asia/Jakarta',
  status              TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'paused', 'done', 'cancelled')),
  draft_id            UUID,                                -- FK added after drafts
  completion_evidence TEXT,
  status_reason       TEXT,
  escalated_at        TIMESTAMPTZ,
  task_ref            TEXT,
  version             INTEGER NOT NULL DEFAULT 1,
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (deal_id IS NOT NULL OR lead_id IS NOT NULL OR contact_id IS NOT NULL),
  CHECK (status <> 'done' OR completion_evidence IS NOT NULL),
  CHECK (status NOT IN ('cancelled', 'paused') OR status_reason IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS follow_ups_open_due_idx ON crm.follow_ups (due_at) WHERE status = 'open';
CREATE INDEX IF NOT EXISTS follow_ups_deal_idx     ON crm.follow_ups (deal_id);
CREATE INDEX IF NOT EXISTS follow_ups_contact_idx  ON crm.follow_ups (contact_id);

-- ═════════════════════════════════════════
-- DRAFTS (immutable revisions) + APPROVALS
-- Separate from crm.email_drafts (the bulk mailer), which is left untouched.
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.sales_drafts (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id          UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  deal_id          UUID REFERENCES crm.deals(id) ON DELETE CASCADE,
  lead_id          UUID REFERENCES crm.leads(id) ON DELETE CASCADE,
  owner            TEXT NOT NULL REFERENCES crm.team_members(key),
  purpose          TEXT,                                  -- 'first contact', 'reply to CTO' ...
  status           TEXT NOT NULL DEFAULT 'draft' CHECK (status IN
                     ('draft', 'pending_approval', 'approved', 'changes_requested',
                      'rejected', 'sent', 'cancelled')),
  current_revision INTEGER NOT NULL DEFAULT 0,
  sent_at          TIMESTAMPTZ,
  sent_revision    INTEGER,
  version          INTEGER NOT NULL DEFAULT 1,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (deal_id IS NOT NULL OR lead_id IS NOT NULL)
);
CREATE INDEX IF NOT EXISTS sales_drafts_deal_idx   ON crm.sales_drafts (deal_id);
CREATE INDEX IF NOT EXISTS sales_drafts_status_idx ON crm.sales_drafts (status);

ALTER TABLE crm.follow_ups DROP CONSTRAINT IF EXISTS follow_ups_draft_id_fkey;
ALTER TABLE crm.follow_ups
  ADD CONSTRAINT follow_ups_draft_id_fkey FOREIGN KEY (draft_id) REFERENCES crm.sales_drafts(id) ON DELETE SET NULL;

CREATE TABLE IF NOT EXISTS crm.sales_draft_revisions (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  draft_id         UUID NOT NULL REFERENCES crm.sales_drafts(id) ON DELETE CASCADE,
  revision         INTEGER NOT NULL,
  channel          TEXT NOT NULL CHECK (channel IN ('email', 'whatsapp', 'linkedin', 'marketplace', 'other')),
  -- [{ "contact_id": uuid|null, "address": "cto@acme.com", "name": "..." }]
  recipients       JSONB NOT NULL CHECK (jsonb_typeof(recipients) = 'array' AND jsonb_array_length(recipients) > 0),
  subject          TEXT,
  body             TEXT NOT NULL,
  attachments      JSONB NOT NULL DEFAULT '[]' CHECK (jsonb_typeof(attachments) = 'array'),
  -- { "currency": "SGD", "amount": "12000.00", "delivery_date": "2027-02-01", "scope": "..." }
  commercial_terms JSONB,
  change_note      TEXT,
  created_by       TEXT NOT NULL REFERENCES crm.team_members(key),
  task_ref         TEXT,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (draft_id, revision)
);

CREATE TABLE IF NOT EXISTS crm.proposals (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id         UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  deal_id         UUID NOT NULL REFERENCES crm.deals(id) ON DELETE CASCADE,
  revision        INTEGER NOT NULL,
  currency        CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  amount          NUMERIC(18, 2),
  scope           TEXT NOT NULL,
  assumptions     TEXT[] NOT NULL DEFAULT '{}',
  exclusions      TEXT[] NOT NULL DEFAULT '{}',
  milestones      JSONB NOT NULL DEFAULT '[]',
  delivery_date   DATE,
  document_url    TEXT,
  status          TEXT NOT NULL DEFAULT 'draft' CHECK (status IN
                    ('draft', 'pending_approval', 'approved', 'sent', 'superseded', 'rejected')),
  created_by      TEXT NOT NULL REFERENCES crm.team_members(key),
  sent_at         TIMESTAMPTZ,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (deal_id, revision)
);

CREATE TABLE IF NOT EXISTS crm.approvals (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id       UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  draft_id      UUID REFERENCES crm.sales_drafts(id) ON DELETE CASCADE,
  proposal_id   UUID REFERENCES crm.proposals(id) ON DELETE CASCADE,
  revision      INTEGER NOT NULL,                        -- exact revision being approved
  status        TEXT NOT NULL DEFAULT 'pending' CHECK (status IN
                  ('pending', 'approved', 'changes_requested', 'rejected', 'expired')),
  requested_by  TEXT NOT NULL REFERENCES crm.team_members(key),
  requested_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  decided_by    TEXT REFERENCES crm.team_members(key),
  decided_via   TEXT CHECK (decided_via IN ('crm', 'lark')),
  decided_at    TIMESTAMPTZ,
  comment       TEXT,
  expired_reason TEXT,
  CHECK ((draft_id IS NULL) <> (proposal_id IS NULL)),
  CHECK (status IN ('pending', 'expired') OR (decided_by IS NOT NULL AND decided_at IS NOT NULL))
);
-- At most one live approval request per target revision.
CREATE UNIQUE INDEX IF NOT EXISTS approvals_one_pending_draft_idx
  ON crm.approvals (draft_id, revision) WHERE status = 'pending' AND draft_id IS NOT NULL;
CREATE UNIQUE INDEX IF NOT EXISTS approvals_one_pending_proposal_idx
  ON crm.approvals (proposal_id) WHERE status = 'pending' AND proposal_id IS NOT NULL;

-- Revisions are immutable: a change is always a new revision.
CREATE OR REPLACE FUNCTION crm.forbid_update()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  RAISE EXCEPTION '% rows are immutable; create a new revision', TG_TABLE_NAME
    USING ERRCODE = 'check_violation';
END;
$$;
DROP TRIGGER IF EXISTS sales_draft_revisions_immutable ON crm.sales_draft_revisions;
CREATE TRIGGER sales_draft_revisions_immutable
  BEFORE UPDATE ON crm.sales_draft_revisions
  FOR EACH ROW EXECUTE FUNCTION crm.forbid_update();

-- A new revision moves the draft forward and expires every approval of older revisions.
CREATE OR REPLACE FUNCTION crm.on_draft_revision()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id FOR UPDATE;
  IF d.status IN ('sent', 'cancelled') THEN
    RAISE EXCEPTION 'draft % is %; start a new draft', d.id, d.status USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.revision <> d.current_revision + 1 THEN
    RAISE EXCEPTION 'expected revision %, got %', d.current_revision + 1, NEW.revision
      USING ERRCODE = 'PT409';
  END IF;

  UPDATE crm.approvals
     SET status = 'expired', expired_reason = 'superseded by revision ' || NEW.revision
   WHERE draft_id = NEW.draft_id AND revision < NEW.revision AND status IN ('pending', 'approved');

  UPDATE crm.sales_drafts
     SET current_revision = NEW.revision, status = 'draft'
   WHERE id = NEW.draft_id;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS sales_draft_revisions_before_insert ON crm.sales_draft_revisions;
CREATE TRIGGER sales_draft_revisions_before_insert
  BEFORE INSERT ON crm.sales_draft_revisions
  FOR EACH ROW EXECUTE FUNCTION crm.on_draft_revision();

-- Why a draft revision cannot be approved/sent right now (NULL = OK).
CREATE OR REPLACE FUNCTION crm.draft_revision_block_reason(p_draft UUID, p_revision INTEGER)
RETURNS TEXT LANGUAGE plpgsql STABLE AS $$
DECLARE
  r   crm.sales_draft_revisions%ROWTYPE;
  rec JSONB;
  cid UUID;
  v_blocked BOOLEAN;
BEGIN
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = p_draft AND revision = p_revision;
  IF NOT FOUND THEN RETURN 'revision not found'; END IF;
  FOR rec IN SELECT * FROM jsonb_array_elements(r.recipients) LOOP
    cid := NULLIF(rec->>'contact_id', '')::UUID;
    IF cid IS NULL THEN
      SELECT id INTO cid FROM crm.contacts WHERE normalized_email = lower(trim(rec->>'address')) LIMIT 1;
    END IF;
    IF cid IS NOT NULL AND crm.contact_suppressed(cid, r.channel) THEN
      RETURN 'recipient ' || coalesce(rec->>'address', cid::TEXT) || ' has opted out';
    END IF;
    -- A LinkedIn or marketplace handle matches no contact by email. Fall back to the people on
    -- this opportunity, so an opt-out there still blocks the send.
    IF cid IS NULL AND r.channel <> 'email' THEN
      SELECT EXISTS (
        SELECT 1 FROM crm.sales_drafts sd
          LEFT JOIN crm.deals d ON d.id = sd.deal_id
          LEFT JOIN crm.leads l ON l.id = coalesce(sd.lead_id, d.lead_id)
         WHERE sd.id = p_draft
           AND (crm.contact_suppressed(d.contact_id, r.channel) OR crm.contact_suppressed(l.contact_id, r.channel))
      ) INTO v_blocked;
      IF v_blocked THEN
        RETURN 'the contact on this opportunity has opted out; link the recipient to a contact';
      END IF;
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;

-- Approval decisions: only a human approver, only the current revision, never twice.
CREATE OR REPLACE FUNCTION crm.check_approval_decision()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
  approver crm.team_members%ROWTYPE;
  cur_rev  INTEGER;
  reason   TEXT;
BEGIN
  IF OLD.status = NEW.status THEN RETURN NEW; END IF;
  IF NEW.status = 'expired' THEN RETURN NEW; END IF;
  IF OLD.status <> 'pending' THEN
    RAISE EXCEPTION 'approval already %', OLD.status USING ERRCODE = 'check_violation';
  END IF;

  SELECT * INTO approver FROM crm.team_members WHERE key = NEW.decided_by;
  IF NOT FOUND OR NOT approver.can_approve OR approver.kind <> 'human' OR NOT approver.active THEN
    RAISE EXCEPTION '% may not decide approvals', NEW.decided_by USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF NEW.draft_id IS NOT NULL THEN
    SELECT current_revision INTO cur_rev FROM crm.sales_drafts WHERE id = NEW.draft_id FOR UPDATE;
    IF cur_rev <> NEW.revision THEN
      RAISE EXCEPTION 'approval targets revision % but draft is at revision %', NEW.revision, cur_rev
        USING ERRCODE = 'PT409';
    END IF;
    IF NEW.status = 'approved' THEN
      reason := crm.draft_revision_block_reason(NEW.draft_id, NEW.revision);
      IF reason IS NOT NULL THEN
        RAISE EXCEPTION 'cannot approve: %', reason USING ERRCODE = 'check_violation';
      END IF;
    END IF;
    UPDATE crm.sales_drafts SET status = CASE NEW.status
        WHEN 'approved' THEN 'approved'
        WHEN 'rejected' THEN 'rejected'
        ELSE 'changes_requested' END
     WHERE id = NEW.draft_id;
  ELSE
    UPDATE crm.proposals SET status = CASE NEW.status
        WHEN 'approved' THEN 'approved'
        WHEN 'rejected' THEN 'rejected'
        ELSE 'draft' END
     WHERE id = NEW.proposal_id;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS approvals_decision_check ON crm.approvals;
CREATE TRIGGER approvals_decision_check
  BEFORE UPDATE OF status ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.check_approval_decision();

-- Requests can only be created by the API; approvals are never inserted pre-decided.
CREATE OR REPLACE FUNCTION crm.check_approval_insert()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.status <> 'pending' OR NEW.decided_by IS NOT NULL THEN
    RAISE EXCEPTION 'approvals start as pending' USING ERRCODE = 'check_violation';
  END IF;
  IF NEW.draft_id IS NOT NULL THEN
    UPDATE crm.sales_drafts SET status = 'pending_approval'
     WHERE id = NEW.draft_id AND current_revision = NEW.revision AND status IN ('draft', 'changes_requested');
    IF NOT FOUND THEN
      RAISE EXCEPTION 'draft is not at revision % or not awaiting approval', NEW.revision
        USING ERRCODE = 'PT409';
    END IF;
  ELSE
    UPDATE crm.proposals SET status = 'pending_approval' WHERE id = NEW.proposal_id AND status = 'draft';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS approvals_insert_check ON crm.approvals;
CREATE TRIGGER approvals_insert_check
  BEFORE INSERT ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.check_approval_insert();

-- ═════════════════════════════════════════
-- TECHNICAL / COMMERCIAL ASSESSMENTS
-- Each item: { "statement": "...", "basis": "buyer_confirmed" | "estimate" | "unknown", "source": "..." }
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.deal_assessments (
  id                UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id           UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  deal_id           UUID NOT NULL REFERENCES crm.deals(id) ON DELETE CASCADE,
  kind              TEXT NOT NULL CHECK (kind IN ('technical', 'commercial')),
  revision          INTEGER NOT NULL,
  requirements      JSONB NOT NULL DEFAULT '[]',
  assumptions       JSONB NOT NULL DEFAULT '[]',
  exclusions        JSONB NOT NULL DEFAULT '[]',
  risks             JSONB NOT NULL DEFAULT '[]',
  dependencies      JSONB NOT NULL DEFAULT '[]',
  open_questions    JSONB NOT NULL DEFAULT '[]',
  effort_range      TEXT,
  feasibility       TEXT CHECK (feasibility IN ('feasible', 'feasible_with_conditions', 'not_feasible', 'unknown')),
  -- Commercial: NULL means unknown, never zero.
  budget_amount     NUMERIC(18, 2),
  budget_currency   CHAR(3) CHECK (budget_currency ~ '^[A-Z]{3}$'),
  budget_basis      TEXT CHECK (budget_basis IN ('buyer_confirmed', 'estimate')),
  decision_maker    TEXT,
  procurement_steps TEXT,
  timeline          TEXT,
  summary           TEXT,
  created_by        TEXT NOT NULL REFERENCES crm.team_members(key),
  task_ref          TEXT,
  created_at        TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (deal_id, kind, revision),
  CHECK ((budget_amount IS NULL) = (budget_currency IS NULL)),
  CHECK (budget_amount IS NULL OR budget_basis IS NOT NULL)
);
DROP TRIGGER IF EXISTS deal_assessments_immutable ON crm.deal_assessments;
CREATE TRIGGER deal_assessments_immutable
  BEFORE UPDATE ON crm.deal_assessments
  FOR EACH ROW EXECUTE FUNCTION crm.forbid_update();

-- ═════════════════════════════════════════
-- AUDIT LOG
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.audit_log (
  id          BIGSERIAL PRIMARY KEY,
  occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  actor       TEXT NOT NULL,          -- team member key, or 'user:<uuid>' for UI edits
  initiator   TEXT,                   -- who asked (e.g. 'admin' via Lark)
  task_ref    TEXT,
  entity      TEXT NOT NULL,
  entity_id   TEXT NOT NULL,
  action      TEXT NOT NULL,
  changes     JSONB,
  reason      TEXT
);
CREATE INDEX IF NOT EXISTS audit_log_entity_idx ON crm.audit_log (entity, entity_id, occurred_at DESC);

-- ═════════════════════════════════════════
-- EVENT OUTBOX (written in the same transaction as the change)
-- Envelopes never contain customer message bodies.
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.outbox_events (
  id             BIGSERIAL PRIMARY KEY,
  event_id       UUID NOT NULL UNIQUE DEFAULT gen_random_uuid(),
  type           TEXT NOT NULL,
  schema_version INTEGER NOT NULL DEFAULT 1,
  occurred_at    TIMESTAMPTZ NOT NULL DEFAULT now(),
  deal_id        UUID,
  lead_id        UUID,
  record_version INTEGER,
  data           JSONB NOT NULL DEFAULT '{}',
  correlation_id TEXT,
  delivered_at   TIMESTAMPTZ,
  attempts       INTEGER NOT NULL DEFAULT 0,
  next_attempt_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  last_error     TEXT
);
CREATE INDEX IF NOT EXISTS outbox_pending_idx ON crm.outbox_events (next_attempt_at) WHERE delivered_at IS NULL;

CREATE OR REPLACE FUNCTION crm.emit(
  p_type TEXT, p_deal UUID, p_lead UUID, p_version INTEGER, p_data JSONB, p_correlation TEXT
) RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  INSERT INTO crm.outbox_events (type, deal_id, lead_id, record_version, data, correlation_id)
  VALUES (p_type, p_deal, p_lead, p_version, coalesce(p_data, '{}'::jsonb), p_correlation);
$$;

-- ═════════════════════════════════════════
-- IDEMPOTENCY KEYS (writes from the agent service)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.idempotency_keys (
  key          TEXT PRIMARY KEY,
  route        TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  status_code  INTEGER,
  response     JSONB,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ═════════════════════════════════════════
-- TRIGGERS: versions, stage history, events, pausing outreach
-- ═════════════════════════════════════════
CREATE OR REPLACE FUNCTION crm.bump_version()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  NEW.version    := OLD.version + 1;
  NEW.updated_at := now();
  RETURN NEW;
END;
$$;

DROP TRIGGER IF EXISTS deals_bump_version ON crm.deals;
CREATE TRIGGER deals_bump_version BEFORE UPDATE ON crm.deals
  FOR EACH ROW EXECUTE FUNCTION crm.bump_version();
DROP TRIGGER IF EXISTS leads_bump_version ON crm.leads;
CREATE TRIGGER leads_bump_version BEFORE UPDATE ON crm.leads
  FOR EACH ROW EXECUTE FUNCTION crm.bump_version();
DROP TRIGGER IF EXISTS follow_ups_bump_version ON crm.follow_ups;
CREATE TRIGGER follow_ups_bump_version BEFORE UPDATE ON crm.follow_ups
  FOR EACH ROW EXECUTE FUNCTION crm.bump_version();
DROP TRIGGER IF EXISTS sales_drafts_bump_version ON crm.sales_drafts;
CREATE TRIGGER sales_drafts_bump_version BEFORE UPDATE ON crm.sales_drafts
  FOR EACH ROW EXECUTE FUNCTION crm.bump_version();

-- Conflicts (stale version or revision) use SQLSTATE PT409, which PostgREST answers as HTTP 409.
-- Never raise 40001 (serialization_failure) here: PostgREST retries it forever.

-- Deal changes: stage history + events.
-- Lifecycle entry evidence (brief §4 Lifecycle). Applies to UI edits and API calls alike.
--   Won            only the admin (UI login with can_approve, or change_deal by an approver)
--   reopen Won/Lost only the admin
--   Lost           needs closed_reason
--   Contacted      needs a delivered outgoing message, a submission, or a meeting
--   Proposal sent  needs a proposal confirmed sent
-- Warm inquiries may enter Discovery directly; other moves are free.
CREATE OR REPLACE FUNCTION crm.check_deal_stage()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
  approver BOOLEAN;
BEGIN
  IF TG_OP = 'UPDATE' AND NEW.stage IS NOT DISTINCT FROM OLD.stage THEN RETURN NEW; END IF;
  approver := coalesce(current_setting('crm.approver', true), '') = 'on'
           OR EXISTS (SELECT 1 FROM crm.team_members
                      WHERE auth_user_id = auth.uid() AND can_approve AND active);

  IF NEW.stage = 'Won' AND NOT approver THEN
    RAISE EXCEPTION 'only the admin can mark a deal Won' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF TG_OP = 'UPDATE' AND OLD.stage IN ('Won', 'Lost') AND NOT approver THEN
    RAISE EXCEPTION 'reopening a closed deal needs the admin' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF NEW.stage = 'Lost' AND NEW.closed_reason IS NULL THEN
    RAISE EXCEPTION 'a Lost deal needs closed_reason' USING ERRCODE = 'check_violation';
  END IF;
  IF TG_OP = 'UPDATE' THEN
    IF NEW.stage = 'Contacted' AND NOT EXISTS (
      SELECT 1 FROM crm.activities
       WHERE (deal_id = NEW.id OR (NEW.lead_id IS NOT NULL AND lead_id = NEW.lead_id))
         AND ((direction = 'outbound' AND visibility = 'delivered') OR kind = 'meeting')
    ) THEN
      RAISE EXCEPTION 'Contacted needs a confirmed outgoing message, submission or meeting on the timeline'
        USING ERRCODE = 'check_violation';
    END IF;
    IF NEW.stage = 'Proposal sent' AND NOT EXISTS (
      SELECT 1 FROM crm.proposals WHERE deal_id = NEW.id AND status = 'sent'
    ) THEN
      RAISE EXCEPTION 'Proposal sent needs an approved proposal confirmed as sent' USING ERRCODE = 'check_violation';
    END IF;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS deals_check_stage ON crm.deals;
CREATE TRIGGER deals_check_stage BEFORE INSERT OR UPDATE OF stage ON crm.deals
  FOR EACH ROW EXECUTE FUNCTION crm.check_deal_stage();

-- A won deal gets a delivery handoff: scope, exclusions, contacts, milestones and open risks.
CREATE OR REPLACE FUNCTION crm.create_delivery_handoff(p_deal crm.deals)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
  p     crm.proposals%ROWTYPE;
  risks JSONB;
BEGIN
  SELECT * INTO p FROM crm.proposals
   WHERE deal_id = p_deal.id AND status IN ('sent', 'approved') ORDER BY revision DESC LIMIT 1;
  SELECT coalesce(a.risks, '[]') || coalesce(a.open_questions, '[]') INTO risks
    FROM crm.deal_assessments a WHERE a.deal_id = p_deal.id AND a.kind = 'technical'
   ORDER BY a.revision DESC LIMIT 1;

  INSERT INTO crm.delivery_handoffs (deal_id, user_id, proposal_id, scope, assumptions, exclusions,
                                     milestones, delivery_date, contacts, open_risks)
  VALUES (p_deal.id, p_deal.user_id, p.id, p.scope, coalesce(p.assumptions, '{}'), coalesce(p.exclusions, '{}'),
          coalesce(p.milestones, '[]'), p.delivery_date,
          (SELECT coalesce(jsonb_agg(jsonb_build_object(
                    'contact_id', c.id, 'name', c.full_name, 'email', c.email,
                    'role', coalesce(dp.role, c.job_title), 'primary', dp.is_primary)), '[]')
             FROM crm.deal_participants dp JOIN crm.contacts c ON c.id = dp.contact_id
            WHERE dp.deal_id = p_deal.id),
          coalesce(risks, '[]'))
  ON CONFLICT (deal_id) DO NOTHING;
  IF FOUND THEN
    PERFORM crm.emit('deal.handoff_ready', p_deal.id, p_deal.lead_id, p_deal.version,
                     jsonb_build_object('proposal_id', p.id), NULL);
  END IF;
END;
$$;

CREATE OR REPLACE FUNCTION crm.on_deal_change()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    INSERT INTO crm.deal_stage_history (deal_id, from_stage, to_stage) VALUES (NEW.id, NULL, NEW.stage);
    PERFORM crm.emit('deal.created', NEW.id, NEW.lead_id, NEW.version, jsonb_build_object('stage', NEW.stage, 'owner', NEW.owner), NULL);
    IF NEW.stage = 'Won' THEN PERFORM crm.create_delivery_handoff(NEW); END IF;
    RETURN NEW;
  END IF;
  IF NEW.stage IS DISTINCT FROM OLD.stage AND NEW.stage IN ('Won', 'Lost') THEN
    UPDATE crm.follow_ups SET status = 'cancelled', status_reason = 'deal ' || lower(NEW.stage)
     WHERE deal_id = NEW.id AND status IN ('open', 'paused') AND kind IN ('outreach', 'reminder');
    IF NEW.stage = 'Won' THEN PERFORM crm.create_delivery_handoff(NEW); END IF;
  END IF;
  IF NEW.stage IS DISTINCT FROM OLD.stage THEN
    INSERT INTO crm.deal_stage_history (deal_id, from_stage, to_stage, seconds_in_previous_stage)
    VALUES (NEW.id, OLD.stage, NEW.stage, extract(epoch FROM now() - OLD.stage_changed_at)::BIGINT);
    PERFORM crm.emit(CASE WHEN NEW.stage IN ('Won', 'Lost') THEN 'deal.closed' ELSE 'deal.stage_changed' END,
                     NEW.id, NEW.lead_id, NEW.version,
                     jsonb_build_object('from', OLD.stage, 'to', NEW.stage), NULL);
  END IF;
  IF NEW.owner IS DISTINCT FROM OLD.owner THEN
    PERFORM crm.emit('deal.owner_changed', NEW.id, NEW.lead_id, NEW.version,
                     jsonb_build_object('from', OLD.owner, 'to', NEW.owner), NULL);
  END IF;
  RETURN NEW;
END;
$$;
CREATE OR REPLACE FUNCTION crm.deal_stage_timestamp()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.stage IS DISTINCT FROM OLD.stage THEN NEW.stage_changed_at := now(); END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS deals_stage_timestamp ON crm.deals;
CREATE TRIGGER deals_stage_timestamp BEFORE UPDATE OF stage ON crm.deals
  FOR EACH ROW EXECUTE FUNCTION crm.deal_stage_timestamp();
DROP TRIGGER IF EXISTS deals_after_change ON crm.deals;
CREATE TRIGGER deals_after_change AFTER INSERT OR UPDATE ON crm.deals
  FOR EACH ROW EXECUTE FUNCTION crm.on_deal_change();

-- Leads: event on creation.
CREATE OR REPLACE FUNCTION crm.on_lead_insert()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  PERFORM crm.emit('lead.created', NULL, NEW.id, NEW.version,
                   jsonb_build_object('source_name', NEW.source_name, 'source_type', NEW.source_type, 'owner', NEW.owner,
                                      'contact_suppressed', coalesce((SELECT do_not_contact FROM crm.contacts WHERE id = NEW.contact_id), false)), NULL);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS leads_after_insert ON crm.leads;
CREATE TRIGGER leads_after_insert AFTER INSERT ON crm.leads
  FOR EACH ROW EXECUTE FUNCTION crm.on_lead_insert();

-- Inbound buyer message (brief §3 operating rules), all in the same transaction:
--   any reply        → pause open outreach for that buyer on every channel ('ambiguous' stays paused for review)
--   positive         → conversation moves to Adrian, Raka's pending follow-ups are cancelled,
--                      an early-stage deal moves to Discovery
--   rejection        → deal closes as Lost with the reason (a lead is skipped)
--   reconnect_later  → dated reminder for the owner (reconnect_at, default +30 days)
--   opt_out          → contact suppressed; outreach and reply follow-ups cancelled
CREATE OR REPLACE FUNCTION crm.on_activity_insert()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
  d         crm.deals%ROWTYPE;
  v_owner   TEXT;
  v_contact UUID := NEW.contact_id;
BEGIN
  IF NEW.direction = 'inbound' AND NEW.kind IN ('email', 'whatsapp', 'call', 'meeting', 'other') THEN
    UPDATE crm.follow_ups
       SET status = 'paused',
           status_reason = 'buyer replied via ' || NEW.kind || ' at ' || NEW.occurred_at
     WHERE status = 'open' AND kind = 'outreach'
       AND ( (NEW.deal_id    IS NOT NULL AND deal_id    = NEW.deal_id)
          OR (NEW.lead_id    IS NOT NULL AND lead_id    = NEW.lead_id)
          OR (NEW.contact_id IS NOT NULL AND contact_id = NEW.contact_id) );

    IF NEW.buyer_signal = 'opt_out' THEN
      -- A marketplace or LinkedIn opt-out may arrive without a contact: use the opportunity's.
      IF v_contact IS NULL THEN
        SELECT coalesce(dl.contact_id, l.contact_id) INTO v_contact
          FROM (SELECT NEW.deal_id AS deal_id, NEW.lead_id AS lead_id) x
          LEFT JOIN crm.deals dl ON dl.id = x.deal_id
          LEFT JOIN crm.leads l ON l.id = coalesce(x.lead_id, dl.lead_id);
      END IF;
      -- contacts_suppressed trigger cancels follow-ups and emits contact.suppressed.
      -- A second opt-out from someone suppressed on one channel only widens to every channel.
      UPDATE crm.contacts
         SET dnc_scope = CASE WHEN do_not_contact THEN 'all' ELSE coalesce(dnc_scope, 'all') END,
             do_not_contact = true,
             dnc_reason = 'opt-out received (activity ' || NEW.id || ')', dnc_at = now()
       WHERE id = v_contact AND (NOT do_not_contact OR (dnc_scope <> 'all' AND dnc_scope IS DISTINCT FROM NEW.channel));
    END IF;

    IF NEW.deal_id IS NOT NULL THEN
      SELECT * INTO d FROM crm.deals WHERE id = NEW.deal_id FOR UPDATE;
    END IF;

    IF NEW.buyer_signal = 'positive' THEN
      v_owner := coalesce(crm.member('adrian'), d.owner);
      IF d.id IS NOT NULL AND d.stage NOT IN ('Won', 'Lost') THEN
        UPDATE crm.deals
           SET owner = v_owner,
               stage = CASE WHEN stage IN ('New', 'Qualified', 'Contacted') THEN 'Discovery' ELSE stage END
         WHERE id = d.id AND (owner IS DISTINCT FROM v_owner OR stage IN ('New', 'Qualified', 'Contacted'));
        IF FOUND THEN
          INSERT INTO crm.audit_log (actor, task_ref, entity, entity_id, action, changes, reason)
          VALUES ('system', NEW.task_ref, 'deal', d.id::TEXT, 'handoff',
                  jsonb_build_object('owner', jsonb_build_object('from', d.owner, 'to', v_owner)),
                  'positive buyer reply (activity ' || NEW.id || ')');
        END IF;
      ELSIF NEW.lead_id IS NOT NULL THEN
        UPDATE crm.leads SET owner = v_owner WHERE id = NEW.lead_id AND v_owner IS NOT NULL AND owner IS DISTINCT FROM v_owner;
      END IF;
      UPDATE crm.follow_ups
         SET status = 'cancelled', status_reason = 'positive reply: conversation handed to adrian'
       WHERE owner = 'raka' AND status IN ('open', 'paused')
         AND ( (NEW.deal_id    IS NOT NULL AND deal_id    = NEW.deal_id)
            OR (NEW.lead_id    IS NOT NULL AND lead_id    = NEW.lead_id)
            OR (NEW.contact_id IS NOT NULL AND contact_id = NEW.contact_id) );

    ELSIF NEW.buyer_signal = 'rejection' THEN
      IF d.id IS NOT NULL AND d.stage NOT IN ('Won', 'Lost') THEN
        UPDATE crm.deals SET stage = 'Lost', closed_reason = coalesce(closed_reason, 'buyer declined (activity ' || NEW.id || ')')
         WHERE id = d.id;
      ELSIF NEW.lead_id IS NOT NULL THEN
        UPDATE crm.leads SET status = 'skipped', decision = 'skip',
               decision_reason = 'buyer declined (activity ' || NEW.id || ')'
         WHERE id = NEW.lead_id AND status <> 'converted';
      END IF;

    ELSIF NEW.buyer_signal = 'reconnect_later' THEN
      v_owner := coalesce(d.owner, (SELECT owner FROM crm.leads WHERE id = NEW.lead_id), crm.member('clara'), 'admin');
      INSERT INTO crm.follow_ups (user_id, deal_id, lead_id, contact_id, action, kind, owner, due_at, task_ref)
      VALUES (NEW.user_id, NEW.deal_id, NEW.lead_id, NEW.contact_id,
              'Reconnect: buyer asked to follow up later', 'reminder', v_owner,
              coalesce(NEW.reconnect_at, now() + interval '30 days'), NEW.task_ref);
    END IF;

    PERFORM crm.emit('buyer.replied', NEW.deal_id, NEW.lead_id,
                     (SELECT version FROM crm.deals WHERE id = NEW.deal_id),
                     jsonb_build_object('activity_id', NEW.id,
                                        -- unchanged for existing kinds; LinkedIn and marketplace replies are
                                        -- stored as kind 'other' and now name their channel
                                        'channel', CASE WHEN NEW.kind = 'other' THEN coalesce(NEW.channel, 'other') ELSE NEW.kind END,
                                        'buyer_signal', NEW.buyer_signal),
                     NEW.task_ref);
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS activities_after_insert ON crm.activities;
CREATE TRIGGER activities_after_insert AFTER INSERT ON crm.activities
  FOR EACH ROW EXECUTE FUNCTION crm.on_activity_insert();

-- Manually setting do_not_contact also cancels outreach and emits an event.
CREATE OR REPLACE FUNCTION crm.on_contact_suppressed()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF NEW.do_not_contact AND NOT OLD.do_not_contact THEN
    NEW.dnc_at := coalesce(NEW.dnc_at, now());
    UPDATE crm.follow_ups SET status = 'cancelled', status_reason = 'contact opted out'
     WHERE contact_id = NEW.id AND status IN ('open', 'paused') AND kind IN ('outreach', 'reply');
    PERFORM crm.emit('contact.suppressed', NULL, NULL, NULL, jsonb_build_object('contact_id', NEW.id), NULL);
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS contacts_suppressed ON crm.contacts;
CREATE TRIGGER contacts_suppressed BEFORE UPDATE OF do_not_contact ON crm.contacts
  FOR EACH ROW EXECUTE FUNCTION crm.on_contact_suppressed();

-- Follow-up events.
CREATE OR REPLACE FUNCTION crm.on_follow_up_change()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    PERFORM crm.emit('follow_up.created', NEW.deal_id, NEW.lead_id, NEW.version,
                     jsonb_build_object('follow_up_id', NEW.id, 'owner', NEW.owner, 'due_at', NEW.due_at), NEW.task_ref);
  ELSIF NEW.status IS DISTINCT FROM OLD.status OR NEW.due_at IS DISTINCT FROM OLD.due_at OR NEW.owner IS DISTINCT FROM OLD.owner THEN
    PERFORM crm.emit('follow_up.updated', NEW.deal_id, NEW.lead_id, NEW.version,
                     jsonb_build_object('follow_up_id', NEW.id, 'status', NEW.status, 'owner', NEW.owner, 'due_at', NEW.due_at),
                     NEW.task_ref);
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS follow_ups_after_change ON crm.follow_ups;
CREATE TRIGGER follow_ups_after_change AFTER INSERT OR UPDATE ON crm.follow_ups
  FOR EACH ROW EXECUTE FUNCTION crm.on_follow_up_change();

-- Draft revision + approval events.
CREATE OR REPLACE FUNCTION crm.on_draft_revision_event()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE d crm.sales_drafts%ROWTYPE;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id;
  PERFORM crm.emit('draft.revised', d.deal_id, d.lead_id, NULL,
                   jsonb_build_object('draft_id', NEW.draft_id, 'revision', NEW.revision, 'created_by', NEW.created_by),
                   NEW.task_ref);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS sales_draft_revisions_event ON crm.sales_draft_revisions;
CREATE TRIGGER sales_draft_revisions_event AFTER INSERT ON crm.sales_draft_revisions
  FOR EACH ROW EXECUTE FUNCTION crm.on_draft_revision_event();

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
                                      'revision', NEW.revision, 'status', NEW.status, 'decided_by', NEW.decided_by),
                   NULL);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS approvals_after_change ON crm.approvals;
CREATE TRIGGER approvals_after_change AFTER INSERT OR UPDATE OF status ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.on_approval_change();

-- ═════════════════════════════════════════
-- RPC: change a deal atomically (stage / owner / next action) with version check.
-- A transfer to a new owner can cancel the previous owner's outreach in the
-- same transaction (e.g. Raka → Adrian on a positive reply).
-- ═════════════════════════════════════════
CREATE OR REPLACE FUNCTION crm.change_deal(
  p_deal_id          UUID,
  p_expected_version INTEGER,
  p_actor            TEXT,
  p_initiator        TEXT,
  p_task_ref         TEXT,
  p_reason           TEXT,
  p_patch            JSONB,
  p_cancel_previous_owner_outreach BOOLEAN DEFAULT false
) RETURNS crm.deals LANGUAGE plpgsql AS $$
DECLARE
  d        crm.deals%ROWTYPE;
  result   crm.deals%ROWTYPE;
  allowed  TEXT[] := ARRAY['stage', 'owner', 'next_action', 'next_review_at', 'waiting_reason',
                           'forecast_status', 'closed_reason', 'value', 'currency', 'title', 'company_id', 'source',
                           'value_status', 'buyer_type', 'market_country', 'market_time_zone', 'service',
                           'secondary_capabilities', 'engagement_type', 'acquisition_channel', 'commercial_brief',
                           'loss_category', 'scope_confirmed_activity_id', 'repeat_of_deal_id'];
  k        TEXT;
  actor_m  crm.team_members%ROWTYPE;
BEGIN
  PERFORM crm.assert_actor(p_actor);
  SELECT * INTO d FROM crm.deals WHERE id = p_deal_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deal not found' USING ERRCODE = 'no_data_found'; END IF;
  IF d.version <> p_expected_version THEN
    RAISE EXCEPTION 'version conflict: expected %, current %', p_expected_version, d.version
      USING ERRCODE = 'PT409';
  END IF;

  FOR k IN SELECT jsonb_object_keys(p_patch) LOOP
    IF NOT k = ANY (allowed) THEN
      RAISE EXCEPTION 'field % cannot be changed here', k USING ERRCODE = 'check_violation';
    END IF;
  END LOOP;

  -- Stage rules live in crm.check_deal_stage(); tell it whether this actor is an approver.
  SELECT * INTO actor_m FROM crm.team_members WHERE key = p_actor;
  PERFORM set_config('crm.approver', CASE WHEN coalesce(actor_m.can_approve, false) AND actor_m.kind = 'human'
                                          THEN 'on' ELSE 'off' END, true);

  UPDATE crm.deals SET
    stage           = coalesce(p_patch->>'stage', stage),
    owner           = CASE WHEN p_patch ? 'owner' THEN p_patch->>'owner' ELSE owner END,
    next_action     = CASE WHEN p_patch ? 'next_action' THEN p_patch->>'next_action' ELSE next_action END,
    next_review_at  = CASE WHEN p_patch ? 'next_review_at' THEN (p_patch->>'next_review_at')::TIMESTAMPTZ ELSE next_review_at END,
    waiting_reason  = CASE WHEN p_patch ? 'waiting_reason' THEN p_patch->>'waiting_reason' ELSE waiting_reason END,
    forecast_status = coalesce(p_patch->>'forecast_status', forecast_status),
    closed_reason   = CASE WHEN p_patch ? 'closed_reason' THEN p_patch->>'closed_reason'
                           WHEN p_patch->>'stage' = 'Lost' AND closed_reason IS NULL THEN p_reason
                           ELSE closed_reason END,
    value           = CASE WHEN p_patch ? 'value' THEN (p_patch->>'value')::NUMERIC ELSE value END,
    currency        = CASE WHEN p_patch ? 'currency' THEN p_patch->>'currency' ELSE currency END,
    title           = coalesce(p_patch->>'title', title),
    company_id      = CASE WHEN p_patch ? 'company_id' THEN (p_patch->>'company_id')::UUID ELSE company_id END,
    source          = CASE WHEN p_patch ? 'source' THEN p_patch->>'source' ELSE source END,
    value_status    = coalesce(p_patch->>'value_status', value_status),
    buyer_type      = CASE WHEN p_patch ? 'buyer_type' THEN p_patch->>'buyer_type' ELSE buyer_type END,
    market_country  = CASE WHEN p_patch ? 'market_country' THEN p_patch->>'market_country' ELSE market_country END,
    market_time_zone = CASE WHEN p_patch ? 'market_time_zone' THEN p_patch->>'market_time_zone' ELSE market_time_zone END,
    service         = CASE WHEN p_patch ? 'service' THEN p_patch->>'service' ELSE service END,
    secondary_capabilities = CASE WHEN p_patch ? 'secondary_capabilities'
                                  THEN crm.text_list(p_patch->'secondary_capabilities') ELSE secondary_capabilities END,
    engagement_type = CASE WHEN p_patch ? 'engagement_type' THEN p_patch->>'engagement_type' ELSE engagement_type END,
    acquisition_channel = CASE WHEN p_patch ? 'acquisition_channel' THEN p_patch->>'acquisition_channel' ELSE acquisition_channel END,
    -- merged key by key; a null value removes the key
    commercial_brief = CASE WHEN p_patch ? 'commercial_brief'
                            THEN jsonb_strip_nulls(commercial_brief || (p_patch->'commercial_brief')) ELSE commercial_brief END,
    loss_category   = CASE WHEN p_patch ? 'loss_category' THEN p_patch->>'loss_category' ELSE loss_category END,
    scope_confirmed_activity_id = CASE WHEN p_patch ? 'scope_confirmed_activity_id'
                                       THEN (p_patch->>'scope_confirmed_activity_id')::UUID ELSE scope_confirmed_activity_id END,
    repeat_of_deal_id = CASE WHEN p_patch ? 'repeat_of_deal_id' THEN (p_patch->>'repeat_of_deal_id')::UUID ELSE repeat_of_deal_id END
  WHERE id = p_deal_id
  RETURNING * INTO result;

  IF p_cancel_previous_owner_outreach AND d.owner IS NOT NULL AND result.owner IS DISTINCT FROM d.owner THEN
    UPDATE crm.follow_ups
       SET status = 'cancelled', status_reason = 'ownership moved to ' || result.owner
     WHERE deal_id = p_deal_id AND owner = d.owner AND kind = 'outreach' AND status IN ('open', 'paused');
  END IF;

  INSERT INTO crm.audit_log (actor, initiator, task_ref, entity, entity_id, action, changes, reason)
  VALUES (p_actor, p_initiator, p_task_ref, 'deal', p_deal_id::TEXT, 'update',
          jsonb_build_object('before', (SELECT jsonb_object_agg(key, to_jsonb(d) -> key) FROM jsonb_object_keys(p_patch) AS key),
                             'after',  (SELECT jsonb_object_agg(key, to_jsonb(result) -> key) FROM jsonb_object_keys(p_patch) AS key)),
          p_reason);
  PERFORM set_config('crm.approver', 'off', true);
  RETURN result;
END;
$$;

-- RPC: confirm that the admin sent an approved draft manually. Closes linked follow-ups.
CREATE OR REPLACE FUNCTION crm.confirm_draft_sent(
  p_draft_id UUID, p_revision INTEGER, p_actor TEXT, p_sent_at TIMESTAMPTZ,
  p_provider_account TEXT, p_provider_message_id TEXT
) RETURNS crm.sales_drafts LANGUAGE plpgsql AS $$
DECLARE
  d   crm.sales_drafts%ROWTYPE;
  why TEXT;
  v_activity UUID;
BEGIN
  PERFORM crm.assert_actor(p_actor);
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'draft not found' USING ERRCODE = 'no_data_found'; END IF;
  IF d.status = 'sent' AND d.sent_revision = p_revision THEN RETURN d; END IF;  -- idempotent
  IF d.status <> 'approved' OR d.current_revision <> p_revision THEN
    RAISE EXCEPTION 'only the approved current revision can be marked sent (status %, revision %)',
      d.status, d.current_revision USING ERRCODE = 'check_violation';
  END IF;
  IF NOT EXISTS (SELECT 1 FROM crm.approvals WHERE draft_id = p_draft_id AND revision = p_revision AND status = 'approved') THEN
    RAISE EXCEPTION 'no approval for revision %', p_revision USING ERRCODE = 'check_violation';
  END IF;
  why := crm.draft_revision_block_reason(p_draft_id, p_revision);
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;

  v_activity := crm.record_draft_sent(p_draft_id, p_revision, p_actor, p_sent_at, 'manual', p_provider_account, p_provider_message_id);
  -- The person says it went out, so an automated attempt left open for this revision is settled too.
  UPDATE crm.draft_send_attempts SET state = 'accepted', activity_id = v_activity, finalized_at = now(), resolved_by = p_actor
   WHERE draft_id = p_draft_id AND revision = p_revision AND state IN ('reserved', 'uncertain');
  PERFORM crm.close_send_check(id, 'confirmed as sent by ' || p_actor) FROM crm.draft_send_attempts
   WHERE draft_id = p_draft_id AND revision = p_revision;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft_id;
  RETURN d;
END;
$$;

-- RPC: capture a lead with its evidence in one transaction. Deduplicates by
--   1. source + external id (or source URL + named project), 2. opportunity key (company
--   domain + project), 3. records merged away in duplicate review.
-- A matching lead gets the new evidence instead of a duplicate lead. `company` and
-- `contact` objects are matched by normalized domain / email or created. A company without a
-- domain cannot be matched, so it is only created together with a new lead.
CREATE OR REPLACE FUNCTION crm.capture_lead(p_user UUID, p_actor TEXT, p_lead JSONB, p_evidence JSONB)
RETURNS TABLE (lead_id UUID, created BOOLEAN) LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
  v_id      UUID;
  v_ext     TEXT := NULLIF(p_lead->>'source_external_id', '');
  v_url     TEXT := NULLIF(p_lead->>'source_url', '');
  v_created BOOLEAN := false;
  v_company UUID := NULLIF(p_lead->>'company_id', '')::UUID;
  v_contact UUID := NULLIF(p_lead->>'contact_id', '')::UUID;
  c         JSONB := p_lead->'company';
  k         JSONB := p_lead->'contact';
  v_domain  TEXT;
  v_email   TEXT;
  v_opp     TEXT := NULLIF(p_lead->>'opportunity_key', '');
  v_sim     BOOLEAN := false;
  v_run     UUID := NULLIF(p_lead->>'tool_run_id', '')::UUID;
  v_project TEXT := crm.project_key(p_lead->>'project');
BEGIN
  PERFORM crm.assert_actor(p_actor);
  IF v_run IS NOT NULL THEN SELECT simulated INTO v_sim FROM crm.tool_runs WHERE id = v_run; END IF;

  -- Company: match by normalized domain.
  IF c IS NOT NULL THEN
    v_domain := NULLIF(regexp_replace(lower(trim(coalesce(c->>'domain', ''))), '^(https?://)?(www\.)?([^/]+).*$', '\3'), '');
  END IF;
  IF v_company IS NULL AND v_domain IS NOT NULL THEN
    SELECT id INTO v_company FROM crm.companies WHERE normalized_domain = v_domain ORDER BY created_at LIMIT 1;
  END IF;
  IF v_domain IS NULL AND v_company IS NOT NULL THEN
    SELECT normalized_domain INTO v_domain FROM crm.companies WHERE id = v_company;
  END IF;

  -- Same opportunity = same company domain + same named project. Discovered prospects
  -- without a project are one opportunity per company (merged across sources); other
  -- sources without a project (listings, tenders, briefs) stay one lead per source record.
  IF v_opp IS NULL AND v_domain IS NOT NULL THEN
    IF v_project <> '' THEN
      v_opp := v_domain || '|' || v_project;
    ELSIF p_lead->>'source_type' = 'discovery' THEN
      v_opp := v_domain || '|';
    END IF;
  END IF;

  PERFORM pg_advisory_xact_lock(hashtext('lead:' || p_user || ':' ||
    coalesce(v_opp, coalesce(p_lead->>'source_name', '') || ':' || coalesce(v_ext, v_url, gen_random_uuid()::TEXT))));

  IF v_ext IS NOT NULL THEN
    SELECT id INTO v_id FROM crm.leads
     WHERE user_id = p_user AND source_name = p_lead->>'source_name' AND source_external_id = v_ext;
  ELSIF v_url IS NOT NULL THEN
    SELECT id INTO v_id FROM crm.leads
     WHERE user_id = p_user AND source_url = v_url AND source_external_id IS NULL
       -- Two named projects on one listing page are two leads. Without a name, the page decides.
       AND (v_project = '' OR crm.project_key(project) IN ('', v_project))
     ORDER BY (crm.project_key(project) = v_project) DESC, captured_at LIMIT 1;
  END IF;
  IF v_id IS NULL AND v_opp IS NOT NULL THEN
    SELECT id INTO v_id FROM crm.leads WHERE user_id = p_user AND opportunity_key = v_opp;
  END IF;
  -- A lead merged away in duplicate review still resolves to the lead it was merged into.
  IF v_id IS NULL AND (v_ext IS NOT NULL OR v_url IS NOT NULL) THEN
    SELECT kept_id INTO v_id FROM crm.record_aliases
     WHERE entity = 'lead' AND snapshot->>'user_id' = p_user::TEXT
       AND ( (v_ext IS NOT NULL AND snapshot->>'source_name' = p_lead->>'source_name' AND snapshot->>'source_external_id' = v_ext)
          OR (v_ext IS NULL AND snapshot->>'source_url' = v_url
              AND (v_project = '' OR crm.project_key(snapshot->>'project') IN ('', v_project))) )
     LIMIT 1;
  END IF;

  IF v_id IS NOT NULL THEN
    -- The page was captured without a project name before: name it, so the next one stays separate.
    UPDATE crm.leads SET project = p_lead->>'project'
     WHERE id = v_id AND v_project <> '' AND crm.project_key(project) = '' AND status <> 'converted';
    SELECT coalesce(v_company, company_id) INTO v_company FROM crm.leads WHERE id = v_id;
  ELSIF v_company IS NULL AND nullif(c->>'name', '') IS NOT NULL THEN
    INSERT INTO crm.companies (name, domain, country, industry, size_range, user_id)
    VALUES (c->>'name', v_domain, c->>'country', c->>'industry', c->>'size', p_user)
    RETURNING id INTO v_company;
  END IF;

  -- Contact: match by normalized email (or a merged-away alias), else create when an email is known.
  v_email := NULLIF(lower(trim(coalesce(k->>'email', ''))), '');
  IF v_contact IS NULL AND v_email IS NOT NULL THEN
    SELECT id INTO v_contact FROM crm.contacts WHERE normalized_email = v_email ORDER BY created_at LIMIT 1;
    IF v_contact IS NULL THEN
      SELECT kept_id INTO v_contact FROM crm.record_aliases
       WHERE entity = 'contact' AND snapshot->>'normalized_email' = v_email LIMIT 1;
    END IF;
    IF v_contact IS NULL THEN
      INSERT INTO crm.contacts (full_name, email, job_title, linkedin_url, company_id, email_verified, user_id)
      VALUES (coalesce(nullif(k->>'name', ''), split_part(v_email, '@', 1)), v_email, k->>'title', k->>'linkedin_url',
              v_company, coalesce(k->>'email_status', '') IN ('verified', 'valid'), p_user)
      RETURNING id INTO v_contact;
    END IF;
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO crm.leads (
      user_id, title, company_id, contact_id, owner, source_type, source_name, source_external_id,
      source_url, source_published_at, captured_at, source_excerpt, source_owner, project, geography,
      buyer_role, vendor_intent, technical_fit, procurement_route, eligibility, deadline_at, unknowns,
      decision, decision_reason, status, origin, opportunity_key, company_size, decision_maker_name,
      buying_signals, inferred_needs, relevant_service, qualification_score, score_reasoning,
      recommended_action, prospecting_run_id, tool_run_id,
      buyer_type, market_country, market_time_zone, service, secondary_capabilities, engagement_type,
      acquisition_channel, commercial_brief, agent_objective_ref)
    VALUES (
      p_user, p_lead->>'title', v_company, v_contact,
      -- Inbound project inquiries go straight to Adrian; everything else starts with Raka.
      coalesce(p_lead->>'owner', crm.member(CASE WHEN p_lead->>'source_type' IN ('inbound', 'referral') THEN 'adrian' ELSE 'raka' END)),
      p_lead->>'source_type', p_lead->>'source_name', v_ext,
      v_url, (p_lead->>'source_published_at')::TIMESTAMPTZ, coalesce((p_lead->>'captured_at')::TIMESTAMPTZ, now()),
      p_lead->>'source_excerpt', p_lead->>'source_owner', p_lead->>'project', p_lead->>'geography',
      coalesce(p_lead->>'buyer_role', k->>'title'), coalesce(p_lead->>'vendor_intent', 'unknown'), p_lead->>'technical_fit',
      p_lead->>'procurement_route', p_lead->>'eligibility', (p_lead->>'deadline_at')::TIMESTAMPTZ,
      coalesce(ARRAY(SELECT jsonb_array_elements_text(p_lead->'unknowns')), '{}'),
      p_lead->>'decision', p_lead->>'decision_reason',
      CASE p_lead->>'decision' WHEN 'pursue' THEN 'qualified' WHEN 'monitor' THEN 'monitor'
                               WHEN 'skip' THEN 'skipped' WHEN 'research' THEN 'qualifying' ELSE 'new' END,
      coalesce(p_lead->>'origin', CASE WHEN p_lead->>'source_type' = 'import' THEN 'imported'
                                       WHEN p_lead->>'source_type' IN ('inbound', 'referral') THEN 'inbound'
                                       WHEN v_run IS NOT NULL THEN 'discovered' ELSE 'manual' END),
      v_opp, coalesce(p_lead->>'company_size', c->>'size'), coalesce(p_lead->>'decision_maker_name', k->>'name'),
      coalesce(ARRAY(SELECT jsonb_array_elements_text(p_lead->'buying_signals')), '{}'),
      coalesce(ARRAY(SELECT jsonb_array_elements_text(p_lead->'inferred_needs')), '{}'),
      p_lead->>'relevant_service', (p_lead->>'qualification_score')::INTEGER, p_lead->>'score_reasoning',
      p_lead->>'recommended_action', NULLIF(p_lead->>'prospecting_run_id', '')::UUID, v_run,
      p_lead->>'buyer_type', p_lead->>'market_country', p_lead->>'market_time_zone', p_lead->>'service',
      crm.text_list(p_lead->'secondary_capabilities'), p_lead->>'engagement_type',
      coalesce(p_lead->>'acquisition_channel', crm.acquisition_from_source(p_lead->>'source_type', p_lead->>'source_name')),
      jsonb_strip_nulls(coalesce(p_lead->'commercial_brief', '{}')), nullif(p_lead->>'agent_objective_ref', ''))
    RETURNING id INTO v_id;
    v_created := true;
  END IF;

  INSERT INTO crm.lead_evidence (lead_id, kind, strength, url, excerpt, published_at, captured_by, note,
                                 source_name, source_record_id, simulated)
  SELECT v_id, e.kind, coalesce(e.strength, 'weak'), e.url, e.excerpt, e.published_at, crm.member(p_actor), e.note,
         coalesce(e.source_name, p_lead->>'source_name'), coalesce(e.source_record_id, v_ext), coalesce(v_sim, false)
    FROM jsonb_to_recordset(coalesce(p_evidence, '[]'::jsonb))
         AS e(kind TEXT, strength TEXT, url TEXT, excerpt TEXT, published_at TIMESTAMPTZ, note TEXT,
              source_name TEXT, source_record_id TEXT)
   WHERE NOT EXISTS (
     SELECT 1 FROM crm.lead_evidence x
      WHERE x.lead_id = v_id AND x.kind = e.kind
        AND x.url IS NOT DISTINCT FROM e.url AND x.excerpt IS NOT DISTINCT FROM e.excerpt
        AND x.source_record_id IS NOT DISTINCT FROM coalesce(e.source_record_id, v_ext));

  -- Link the provider results this lead came from.
  IF v_run IS NOT NULL THEN
    UPDATE crm.tool_run_results SET lead_id = v_id
     WHERE run_id = v_run AND lead_id IS NULL
       AND source_item_id IN (SELECT coalesce(e->>'source_record_id', v_ext) FROM jsonb_array_elements(coalesce(p_evidence, '[]')) e
                              UNION SELECT v_ext);
  END IF;

  IF v_created THEN
    INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
    VALUES (p_actor, 'lead', v_id::TEXT, 'create', p_lead);
  END IF;
  RETURN QUERY SELECT v_id, v_created;
END;
$$;

-- RPC: convert a lead into a deal. Activities, follow-ups and drafts recorded
-- against the lead are carried forward to the deal (lead_id is kept).
CREATE OR REPLACE FUNCTION crm.convert_lead(
  p_lead_id UUID, p_expected_version INTEGER, p_actor TEXT, p_task_ref TEXT, p_deal JSONB
) RETURNS crm.deals LANGUAGE plpgsql AS $$
DECLARE
  l crm.leads%ROWTYPE;
  d crm.deals%ROWTYPE;
BEGIN
  PERFORM crm.assert_actor(p_actor);
  SELECT * INTO l FROM crm.leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'lead not found' USING ERRCODE = 'no_data_found'; END IF;
  IF l.version <> p_expected_version THEN
    RAISE EXCEPTION 'version conflict: expected %, current %', p_expected_version, l.version
      USING ERRCODE = 'PT409';
  END IF;
  IF l.deal_id IS NOT NULL THEN
    SELECT * INTO d FROM crm.deals WHERE id = l.deal_id;
    RETURN d;                                   -- already converted: idempotent
  END IF;

  INSERT INTO crm.deals (title, value, stage, notes, contact_id, user_id, company_id, owner, currency,
                         source, lead_id, next_action, next_review_at, value_status,
                         buyer_type, market_country, market_time_zone, service, secondary_capabilities,
                         engagement_type, acquisition_channel, commercial_brief)
  -- No amount given means unpriced: value and currency stay empty (see crm.normalize_deal).
  VALUES (coalesce(p_deal->>'title', l.title), (p_deal->>'value')::NUMERIC,
          coalesce(p_deal->>'stage', CASE WHEN l.source_type IN ('inbound', 'referral') OR l.vendor_intent = 'explicit'
                                          THEN 'Discovery' ELSE 'Qualified' END),
          p_deal->>'notes', l.contact_id, l.user_id, l.company_id,
          coalesce(p_deal->>'owner', l.owner, crm.member(p_actor)), p_deal->>'currency',
          l.source_name, l.id, p_deal->>'next_action', (p_deal->>'next_review_at')::TIMESTAMPTZ, p_deal->>'value_status',
          coalesce(p_deal->>'buyer_type', l.buyer_type), coalesce(p_deal->>'market_country', l.market_country),
          coalesce(p_deal->>'market_time_zone', l.market_time_zone), coalesce(p_deal->>'service', l.service),
          CASE WHEN p_deal ? 'secondary_capabilities' THEN crm.text_list(p_deal->'secondary_capabilities') ELSE l.secondary_capabilities END,
          coalesce(p_deal->>'engagement_type', l.engagement_type), coalesce(p_deal->>'acquisition_channel', l.acquisition_channel),
          jsonb_strip_nulls(l.commercial_brief || coalesce(p_deal->'commercial_brief', '{}')))
  RETURNING * INTO d;

  IF l.contact_id IS NOT NULL THEN
    INSERT INTO crm.deal_participants (deal_id, contact_id, role, is_primary)
    VALUES (d.id, l.contact_id, l.buyer_role, true) ON CONFLICT DO NOTHING;
  END IF;

  UPDATE crm.activities   SET deal_id = d.id WHERE lead_id = l.id AND deal_id IS NULL;
  UPDATE crm.follow_ups   SET deal_id = d.id WHERE lead_id = l.id AND deal_id IS NULL;
  UPDATE crm.sales_drafts SET deal_id = d.id WHERE lead_id = l.id AND deal_id IS NULL;
  UPDATE crm.leads SET deal_id = d.id, status = 'converted' WHERE id = l.id;

  INSERT INTO crm.audit_log (actor, task_ref, entity, entity_id, action, changes)
  VALUES (p_actor, p_task_ref, 'lead', l.id::TEXT, 'convert', jsonb_build_object('deal_id', d.id));
  RETURN d;
END;
$$;

-- ═════════════════════════════════════════
-- DELIVERY HANDOFF (created when a deal is Won)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.delivery_handoffs (
  id            UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  deal_id       UUID NOT NULL UNIQUE REFERENCES crm.deals(id) ON DELETE CASCADE,
  user_id       UUID NOT NULL REFERENCES auth.users(id) ON DELETE CASCADE,
  proposal_id   UUID REFERENCES crm.proposals(id) ON DELETE SET NULL,
  scope         TEXT,
  assumptions   TEXT[] NOT NULL DEFAULT '{}',
  exclusions    TEXT[] NOT NULL DEFAULT '{}',
  milestones    JSONB NOT NULL DEFAULT '[]',
  delivery_date DATE,
  contacts      JSONB NOT NULL DEFAULT '[]',
  open_risks    JSONB NOT NULL DEFAULT '[]',
  status        TEXT NOT NULL DEFAULT 'open' CHECK (status IN ('open', 'accepted')),
  created_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- ═════════════════════════════════════════
-- RECORD ALIASES (original ids and fields of records merged in duplicate review)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.record_aliases (
  id         BIGSERIAL PRIMARY KEY,
  entity     TEXT NOT NULL CHECK (entity IN ('contact', 'company', 'lead')),
  kept_id    UUID NOT NULL,
  merged_id  UUID NOT NULL,
  snapshot   JSONB NOT NULL,                 -- the merged record exactly as it was
  merged_by  TEXT NOT NULL,
  review_id  UUID,
  merged_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (entity, merged_id)
);
CREATE INDEX IF NOT EXISTS record_aliases_kept_idx  ON crm.record_aliases (entity, kept_id);
CREATE INDEX IF NOT EXISTS record_aliases_email_idx ON crm.record_aliases ((snapshot->>'normalized_email')) WHERE entity = 'contact';
CREATE INDEX IF NOT EXISTS record_aliases_phone_idx ON crm.record_aliases ((snapshot->>'phone_e164')) WHERE entity = 'contact';

-- RPC: decide a duplicate review. 'distinct' keeps both. 'merged' keeps p_keep, moves
-- every reference from the other record to it, stores the other record in
-- record_aliases (original id + fields), then deletes it. Only the admin or Clara.
CREATE OR REPLACE FUNCTION crm.resolve_duplicate(p_review_id UUID, p_decision TEXT, p_keep UUID, p_actor TEXT)
RETURNS crm.duplicate_reviews LANGUAGE plpgsql AS $$
DECLARE
  r      crm.duplicate_reviews%ROWTYPE;
  v_drop UUID;
  snap   JSONB;
BEGIN
  PERFORM crm.assert_actor(p_actor);
  SELECT * INTO r FROM crm.duplicate_reviews WHERE id = p_review_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'review not found' USING ERRCODE = 'no_data_found'; END IF;
  IF NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_actor AND active AND (can_approve OR key = 'clara')) THEN
    RAISE EXCEPTION '% may not resolve duplicates', p_actor USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_decision NOT IN ('merged', 'distinct') THEN
    RAISE EXCEPTION 'decision must be merged or distinct' USING ERRCODE = 'check_violation';
  END IF;
  IF r.status <> 'open' THEN
    IF r.status = p_decision THEN RETURN r; END IF;              -- repeated decision
    RAISE EXCEPTION 'review already %', r.status USING ERRCODE = 'check_violation';
  END IF;

  IF p_decision = 'merged' THEN
    IF p_keep IS NULL OR p_keep NOT IN (r.record_a, r.record_b) THEN
      RAISE EXCEPTION 'keep must be record_a or record_b' USING ERRCODE = 'check_violation';
    END IF;
    v_drop := CASE WHEN p_keep = r.record_a THEN r.record_b ELSE r.record_a END;

    IF r.entity = 'contact' THEN
      SELECT to_jsonb(c) INTO snap FROM crm.contacts c WHERE id = v_drop;
      IF snap IS NULL THEN RAISE EXCEPTION 'contact % no longer exists', v_drop USING ERRCODE = 'no_data_found'; END IF;
      UPDATE crm.deals      SET contact_id = p_keep WHERE contact_id = v_drop;
      INSERT INTO crm.deal_participants (deal_id, contact_id, role, is_primary, added_at)
        SELECT deal_id, p_keep, role, is_primary, added_at FROM crm.deal_participants WHERE contact_id = v_drop
        ON CONFLICT DO NOTHING;
      DELETE FROM crm.deal_participants WHERE contact_id = v_drop;
      UPDATE crm.activities SET contact_id = p_keep WHERE contact_id = v_drop;
      UPDATE crm.follow_ups SET contact_id = p_keep WHERE contact_id = v_drop;
      UPDATE crm.leads      SET contact_id = p_keep WHERE contact_id = v_drop;
      INSERT INTO crm.contact_tags (contact_id, tag_id)
        SELECT p_keep, tag_id FROM crm.contact_tags WHERE contact_id = v_drop ON CONFLICT DO NOTHING;
      -- Keep identifiers the kept record lacks, the latest contact time and the strictest suppression.
      UPDATE crm.contacts k SET
        phone_e164        = coalesce(k.phone_e164, d.phone_e164),
        whatsapp_id       = coalesce(k.whatsapp_id, d.whatsapp_id),
        job_title         = coalesce(k.job_title, d.job_title),
        linkedin_url      = coalesce(k.linkedin_url, d.linkedin_url),
        company_id        = coalesce(k.company_id, d.company_id),
        last_contacted_at = greatest(k.last_contacted_at, d.last_contacted_at),
        dnc_scope         = CASE WHEN k.do_not_contact AND d.do_not_contact AND k.dnc_scope IS DISTINCT FROM d.dnc_scope THEN 'all'
                                 WHEN k.do_not_contact THEN k.dnc_scope
                                 WHEN d.do_not_contact THEN d.dnc_scope END,
        dnc_reason        = coalesce(k.dnc_reason, d.dnc_reason),
        do_not_contact    = k.do_not_contact OR d.do_not_contact
      FROM crm.contacts d WHERE k.id = p_keep AND d.id = v_drop;
      DELETE FROM crm.duplicate_reviews WHERE id <> r.id AND entity = 'contact' AND v_drop IN (record_a, record_b);
      DELETE FROM crm.contacts WHERE id = v_drop;

    ELSIF r.entity = 'company' THEN
      SELECT to_jsonb(c) INTO snap FROM crm.companies c WHERE id = v_drop;
      IF snap IS NULL THEN RAISE EXCEPTION 'company % no longer exists', v_drop USING ERRCODE = 'no_data_found'; END IF;
      UPDATE crm.contacts SET company_id = p_keep WHERE company_id = v_drop;
      UPDATE crm.deals    SET company_id = p_keep WHERE company_id = v_drop;
      UPDATE crm.leads    SET company_id = p_keep WHERE company_id = v_drop;
      snap := snap || crm.merge_linked_records('company', p_keep, v_drop);   -- partner history
      DELETE FROM crm.duplicate_reviews WHERE id <> r.id AND entity = 'company' AND v_drop IN (record_a, record_b);
      DELETE FROM crm.companies WHERE id = v_drop;

    ELSE -- lead
      SELECT to_jsonb(l) INTO snap FROM crm.leads l WHERE id = v_drop;
      IF snap IS NULL THEN RAISE EXCEPTION 'lead % no longer exists', v_drop USING ERRCODE = 'no_data_found'; END IF;
      UPDATE crm.lead_evidence SET lead_id = p_keep WHERE lead_id = v_drop;
      UPDATE crm.activities    SET lead_id = p_keep WHERE lead_id = v_drop;
      UPDATE crm.follow_ups    SET lead_id = p_keep WHERE lead_id = v_drop;
      UPDATE crm.sales_drafts  SET lead_id = p_keep WHERE lead_id = v_drop;
      UPDATE crm.deals         SET lead_id = p_keep WHERE lead_id = v_drop;
      UPDATE crm.website_enquiries SET lead_id = p_keep WHERE lead_id = v_drop;
      UPDATE crm.leads k SET deal_id = coalesce(k.deal_id, d.deal_id)
        FROM crm.leads d WHERE k.id = p_keep AND d.id = v_drop;
      PERFORM crm.merge_linked_records('lead', p_keep, v_drop);              -- tracked hours and costs
      DELETE FROM crm.duplicate_reviews WHERE id <> r.id AND entity = 'lead' AND v_drop IN (record_a, record_b);
      DELETE FROM crm.leads WHERE id = v_drop;
    END IF;

    INSERT INTO crm.record_aliases (entity, kept_id, merged_id, snapshot, merged_by, review_id)
    VALUES (r.entity, p_keep, v_drop, snap, p_actor, r.id);
  END IF;

  UPDATE crm.duplicate_reviews SET status = p_decision, decided_by = p_actor, decided_at = now()
   WHERE id = r.id RETURNING * INTO r;
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
  VALUES (p_actor, r.entity, coalesce(p_keep, r.record_a)::TEXT, 'duplicate_' || p_decision,
          jsonb_build_object('review_id', r.id, 'kept', p_keep, 'merged', v_drop));
  PERFORM crm.emit('duplicate.resolved', NULL, NULL, NULL,
                   jsonb_build_object('review_id', r.id, 'entity', r.entity, 'decision', p_decision,
                                      'kept_id', p_keep, 'merged_id', v_drop), NULL);
  RETURN r;
END;
$$;

-- RPC: confirm the admin submitted an approved proposal revision. Logs the submission
-- on the timeline and moves an earlier-stage deal to 'Proposal sent'.
CREATE OR REPLACE FUNCTION crm.confirm_proposal_sent(p_proposal_id UUID, p_actor TEXT, p_sent_at TIMESTAMPTZ)
RETURNS crm.proposals LANGUAGE plpgsql AS $$
DECLARE
  p crm.proposals%ROWTYPE;
BEGIN
  PERFORM crm.assert_actor(p_actor);
  SELECT * INTO p FROM crm.proposals WHERE id = p_proposal_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'proposal not found' USING ERRCODE = 'no_data_found'; END IF;
  IF p.status = 'sent' THEN RETURN p; END IF;                    -- idempotent
  IF p.status <> 'approved' OR NOT EXISTS (
       SELECT 1 FROM crm.approvals WHERE proposal_id = p.id AND status = 'approved') THEN
    RAISE EXCEPTION 'only an approved proposal can be marked sent (status %)', p.status USING ERRCODE = 'check_violation';
  END IF;

  UPDATE crm.proposals SET status = 'sent', sent_at = coalesce(p_sent_at, now()) WHERE id = p.id RETURNING * INTO p;
  INSERT INTO crm.activities (user_id, deal_id, kind, direction, visibility, occurred_at, subject, provider, actor)
  VALUES (p.user_id, p.deal_id, 'document', 'outbound', 'delivered', p.sent_at,
          'Proposal revision ' || p.revision || ' submitted (' || p.currency || ' ' || coalesce(p.amount::TEXT, 'TBD') || ')',
          'manual', CASE WHEN EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_actor) THEN p_actor END);
  UPDATE crm.deals SET stage = 'Proposal sent'
   WHERE id = p.deal_id AND stage IN ('New', 'Qualified', 'Contacted', 'Discovery', 'Solution review');
  PERFORM crm.emit('proposal.sent', p.deal_id, NULL, NULL,
                   jsonb_build_object('proposal_id', p.id, 'revision', p.revision), NULL);
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
  VALUES (p_actor, 'proposal', p.id::TEXT, 'confirm_sent', jsonb_build_object('revision', p.revision));
  RETURN p;
END;
$$;

-- ═════════════════════════════════════════
-- AUDIT OF DASHBOARD EDITS
-- API writes are audited by the API (actor, initiator, task). Edits made by a signed-in
-- user through the dashboard are audited here with the changed fields.
-- ═════════════════════════════════════════
CREATE OR REPLACE FUNCTION crm.audit_user_change()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  uid    UUID := auth.uid();
  who    TEXT;
  before JSONB;
  after  JSONB;
  diff   JSONB;
  rec_id TEXT;
BEGIN
  IF uid IS NULL THEN RETURN NULL; END IF;     -- service role / API: audited elsewhere
  SELECT key INTO who FROM crm.team_members WHERE auth_user_id = uid;
  who := coalesce(who, 'user:' || uid);
  IF TG_OP = 'INSERT' THEN
    rec_id := NEW.id::TEXT; diff := to_jsonb(NEW);
  ELSIF TG_OP = 'DELETE' THEN
    rec_id := OLD.id::TEXT; diff := to_jsonb(OLD);
  ELSE
    rec_id := NEW.id::TEXT; before := to_jsonb(OLD); after := to_jsonb(NEW);
    SELECT jsonb_object_agg(k, jsonb_build_object('from', before -> k, 'to', after -> k)) INTO diff
      FROM jsonb_object_keys(after) AS k
     WHERE before -> k IS DISTINCT FROM after -> k AND k NOT IN ('version', 'updated_at', 'stage_changed_at');
    IF diff IS NULL THEN RETURN NULL; END IF;
  END IF;
  INSERT INTO crm.audit_log (actor, initiator, entity, entity_id, action, changes)
  VALUES (who, who, TG_TABLE_NAME, rec_id, lower(TG_OP), diff);
  RETURN NULL;
END;
$$;
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['companies', 'contacts', 'deals', 'leads', 'follow_ups', 'sales_drafts', 'proposals'] LOOP
    EXECUTE format('DROP TRIGGER IF EXISTS %I ON crm.%I', t || '_audit_user', t);
    EXECUTE format('CREATE TRIGGER %I AFTER INSERT OR UPDATE OR DELETE ON crm.%I FOR EACH ROW EXECUTE FUNCTION crm.audit_user_change()',
                   t || '_audit_user', t);
  END LOOP;
END $$;

-- ═════════════════════════════════════════
-- REPORTING (brief §4 Reporting)
-- Each metric returns its count AND the records behind it, so every number can be
-- opened. Leads are unique by source; proposals and wins count deals, not revisions.
-- Money is reported per currency and never summed across currencies.
-- ═════════════════════════════════════════
CREATE OR REPLACE FUNCTION crm.sales_report(p_from TIMESTAMPTZ DEFAULT NULL, p_to TIMESTAMPTZ DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
  f TIMESTAMPTZ := coalesce(p_from, '-infinity');
  t TIMESTAMPTZ := coalesce(p_to, 'infinity');
  out JSONB := '{}';
  rows JSONB;
BEGIN
  -- unique leads
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'lead', 'id', id, 'label', title) ORDER BY captured_at DESC), '[]')
    INTO rows FROM crm.leads WHERE captured_at BETWEEN f AND t;
  out := out || jsonb_build_object('unique_leads', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows));

  -- qualified conversations: deals that reached Discovery or later in the period
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title)), '[]') INTO rows
    FROM crm.deals d WHERE d.id IN (
      SELECT deal_id FROM crm.deal_stage_history
       WHERE to_stage IN ('Discovery', 'Solution review', 'Proposal sent', 'Negotiation', 'Won')
         AND changed_at BETWEEN f AND t);
  out := out || jsonb_build_object('qualified_conversations', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows));

  -- meetings held
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', a.deal_id, 'activity_id', a.id,
                                               'label', coalesce(a.subject, 'Meeting') || ' · ' || to_char(a.occurred_at, 'YYYY-MM-DD'))), '[]')
    INTO rows FROM crm.activities a
   WHERE a.kind = 'meeting' AND a.visibility <> 'draft' AND a.occurred_at BETWEEN f AND least(t, now());
  out := out || jsonb_build_object('meetings_held', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows));

  -- proposals sent (deals with at least one proposal submitted in the period)
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title)), '[]') INTO rows
    FROM crm.deals d WHERE d.id IN (SELECT deal_id FROM crm.proposals WHERE status = 'sent' AND sent_at BETWEEN f AND t);
  out := out || jsonb_build_object('proposals_sent', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows));

  -- wins / losses closed in the period (current stage)
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title, 'value_status', d.value_status,
                                               'currency', CASE WHEN d.value_status <> 'unknown' THEN d.currency END,
                                               'value', CASE WHEN d.value_status <> 'unknown' THEN d.value END)), '[]') INTO rows
    FROM crm.deals d WHERE d.stage = 'Won' AND d.stage_changed_at BETWEEN f AND t;
  out := out || jsonb_build_object('wins', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows,
    'value_by_currency', (SELECT coalesce(jsonb_object_agg(currency, total), '{}') FROM (
        SELECT currency, sum(value) total FROM crm.deals WHERE stage = 'Won' AND value_status <> 'unknown'
           AND stage_changed_at BETWEEN f AND t GROUP BY currency) x)));

  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title || ' — ' || coalesce(d.closed_reason, ''))), '[]')
    INTO rows FROM crm.deals d WHERE d.stage = 'Lost' AND d.stage_changed_at BETWEEN f AND t;
  out := out || jsonb_build_object('losses', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows));

  -- overdue actions (now, regardless of period)
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', CASE WHEN deal_id IS NOT NULL THEN 'deal' ELSE 'follow_up' END,
                                               'id', coalesce(deal_id, id), 'follow_up_id', id,
                                               'label', action || ' (' || owner || ')') ORDER BY due_at), '[]')
    INTO rows FROM crm.follow_ups WHERE status = 'open' AND due_at < now();
  out := out || jsonb_build_object('overdue_actions', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows));

  -- open pipeline value by currency (active forecast only; estimates, not booked revenue)
  -- Unpriced deals are counted, listed with a null value and never added to a total.
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title, 'value_status', d.value_status,
                                               'currency', CASE WHEN d.value_status <> 'unknown' THEN d.currency END,
                                               'value', CASE WHEN d.value_status <> 'unknown' THEN d.value END)), '[]') INTO rows
    FROM crm.deals d WHERE d.stage NOT IN ('Won', 'Lost') AND d.forecast_status = 'active';
  out := out || jsonb_build_object('open_pipeline', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows,
    'unpriced_count', (SELECT count(*) FROM crm.deals
                        WHERE stage NOT IN ('Won', 'Lost') AND forecast_status = 'active' AND value_status = 'unknown'),
    'value_by_currency', (SELECT coalesce(jsonb_object_agg(currency, total), '{}') FROM (
        SELECT currency, sum(value) total FROM crm.deals
         WHERE stage NOT IN ('Won', 'Lost') AND forecast_status = 'active' AND value_status <> 'unknown'
         GROUP BY currency) x)));

  -- of those, opportunities where a recorded buyer message or meeting confirms a current scope
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title, 'value_status', d.value_status,
                                               'activity_id', d.scope_confirmed_activity_id,
                                               'currency', CASE WHEN d.value_status <> 'unknown' THEN d.currency END,
                                               'value', CASE WHEN d.value_status <> 'unknown' THEN d.value END)), '[]') INTO rows
    FROM crm.deals d WHERE d.stage NOT IN ('Won', 'Lost') AND d.forecast_status = 'active'
     AND d.scope_confirmed_activity_id IS NOT NULL;
  out := out || jsonb_build_object('buyer_confirmed', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows,
    'value_by_currency', (SELECT coalesce(jsonb_object_agg(currency, total), '{}') FROM (
        SELECT currency, sum(value) total FROM crm.deals
         WHERE stage NOT IN ('Won', 'Lost') AND forecast_status = 'active' AND value_status <> 'unknown'
           AND scope_confirmed_activity_id IS NOT NULL GROUP BY currency) x)));

  RETURN out || jsonb_build_object('from', p_from, 'to', p_to, 'generated_at', now());
END;
$$;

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

-- Schedule every 15 minutes when pg_cron is available (enabled in Part 2).
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM pg_extension WHERE extname = 'pg_cron') THEN
    PERFORM cron.unschedule(jobid) FROM cron.job WHERE jobname = 'crm-escalate-overdue';
    PERFORM cron.schedule('crm-escalate-overdue', '*/15 * * * *', 'SELECT crm.escalate_overdue_follow_ups()');
  END IF;
END $$;

-- ═════════════════════════════════════════
-- ROW LEVEL SECURITY
-- Signed-in users may read everything (single-operator pilot). Writes to
-- approvals, audit, outbox and idempotency go only through the API (service role).
-- ═════════════════════════════════════════
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['leads', 'lead_evidence', 'duplicate_reviews', 'deal_stage_history',
                           'deal_participants', 'activities', 'follow_ups', 'sales_drafts',
                           'sales_draft_revisions', 'proposals', 'deal_assessments', 'delivery_handoffs'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS "%s: authenticated full access" ON crm.%I', t, t);
    EXECUTE format('CREATE POLICY "%s: authenticated full access" ON crm.%I FOR ALL TO authenticated USING (true) WITH CHECK (true)', t, t);
    EXECUTE format('GRANT SELECT, INSERT, UPDATE, DELETE ON crm.%I TO authenticated', t);
  END LOOP;

  FOREACH t IN ARRAY ARRAY['team_members', 'approvals', 'audit_log', 'outbox_events', 'record_aliases'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('DROP POLICY IF EXISTS "%s: authenticated read" ON crm.%I', t, t);
    EXECUTE format('CREATE POLICY "%s: authenticated read" ON crm.%I FOR SELECT TO authenticated USING (true)', t, t);
    EXECUTE format('GRANT SELECT ON crm.%I TO authenticated', t);
  END LOOP;

  ALTER TABLE crm.idempotency_keys ENABLE ROW LEVEL SECURITY;  -- no policy: service role only
END $$;

GRANT USAGE, SELECT ON SEQUENCE crm.deal_stage_history_id_seq TO authenticated;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 6 · Integrations, agent tools and autonomous prospecting
-- (ScaleJade integration work order)
--
-- The CRM owns provider credentials, grants, budgets and execution. Agents only see
-- tools they are granted, never credentials. Every table here is service-role only:
-- the dashboard reads and writes it through the admin API, which checks the admin
-- role, and agents go through /api/v1/agent-tools.
-- ═════════════════════════════════════════════════════════════════════════════

CREATE TABLE IF NOT EXISTS crm.integration_accounts (
  id                    UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  provider              TEXT NOT NULL CHECK (provider IN ('apify', 'apollo', 'instantly', 'hunter', 'google_maps', 'reddit')),
  label                 TEXT NOT NULL,
  -- 'simulated' accounts never call the provider; runs return the tool's test fixture.
  mode                  TEXT NOT NULL DEFAULT 'live' CHECK (mode IN ('live', 'simulated')),
  status                TEXT NOT NULL DEFAULT 'untested' CHECK (status IN ('untested', 'active', 'paused', 'error', 'removed')),
  masked_identifier     TEXT,
  plan                  TEXT,
  capabilities          JSONB NOT NULL DEFAULT '{}',   -- operation -> { available, reason }
  missing_scopes        TEXT[] NOT NULL DEFAULT '{}',
  last_test_at          TIMESTAMPTZ,
  last_test_ok          BOOLEAN,
  last_test_error_kind  TEXT,                           -- invalid_credentials | missing_entitlement | rate_limited | network | provider_error
  last_test_error       TEXT,
  budget_unit           TEXT CHECK (budget_unit IN ('USD', 'credits')),
  daily_budget          NUMERIC(18, 4) CHECK (daily_budget >= 0),
  monthly_budget        NUMERIC(18, 4) CHECK (monthly_budget >= 0),
  rate_limit_per_minute INTEGER CHECK (rate_limit_per_minute > 0),
  max_concurrency       INTEGER NOT NULL DEFAULT 2 CHECK (max_concurrency > 0),
  credential_set        BOOLEAN NOT NULL DEFAULT false,
  key_version           INTEGER,
  created_by            TEXT,
  created_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at            TIMESTAMPTZ NOT NULL DEFAULT now(),
  removed_at            TIMESTAMPTZ
);

-- Encrypted credentials (AES-256-GCM, key outside the database). Never returned by any API.
CREATE TABLE IF NOT EXISTS crm.integration_secrets (
  account_id  UUID PRIMARY KEY REFERENCES crm.integration_accounts(id) ON DELETE CASCADE,
  ciphertext  TEXT NOT NULL,
  key_version INTEGER NOT NULL,
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS crm.agent_tools (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account_id         UUID NOT NULL REFERENCES crm.integration_accounts(id),
  operation          TEXT NOT NULL,                     -- adapter operation, e.g. 'apify.run', 'apollo.search_companies'
  name               TEXT NOT NULL,
  description        TEXT NOT NULL,
  category           TEXT NOT NULL CHECK (category IN
                       ('company_discovery', 'contact_enrichment', 'technical_research', 'lead_qualification', 'list_access')),
  resource_kind      TEXT CHECK (resource_kind IN ('actor', 'task')),
  resource_id        TEXT,                              -- Apify Actor or saved task id
  input_schema       JSONB NOT NULL DEFAULT '{}',       -- what agents may supply (JSON Schema subset)
  defaults           JSONB NOT NULL DEFAULT '{}',       -- fixed inputs agents cannot change
  allowed_domains    TEXT[] NOT NULL DEFAULT '{}',      -- URLs in inputs must be on these hosts
  output_mapping     JSONB NOT NULL DEFAULT '{}',       -- normalized field -> dot path in a provider item
  max_results        INTEGER NOT NULL DEFAULT 50 CHECK (max_results BETWEEN 1 AND 5000),
  timeout_seconds    INTEGER NOT NULL DEFAULT 300 CHECK (timeout_seconds BETWEEN 10 AND 3600),
  max_concurrency    INTEGER NOT NULL DEFAULT 1 CHECK (max_concurrency > 0),
  cost_unit          TEXT NOT NULL DEFAULT 'USD' CHECK (cost_unit IN ('USD', 'credits')),
  cost_per_run       NUMERIC(18, 4) NOT NULL DEFAULT 0 CHECK (cost_per_run >= 0),
  cost_per_result    NUMERIC(18, 4) NOT NULL DEFAULT 0 CHECK (cost_per_result >= 0),
  max_cost_per_run   NUMERIC(18, 4) CHECK (max_cost_per_run >= 0),  -- hard cap reserved before dispatch
  daily_budget       NUMERIC(18, 4) CHECK (daily_budget >= 0),
  monthly_budget     NUMERIC(18, 4) CHECK (monthly_budget >= 0),
  simulation_fixture JSONB NOT NULL DEFAULT '[]',       -- provider-shaped items returned by simulated runs
  enabled            BOOLEAN NOT NULL DEFAULT false,
  created_by         TEXT,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS agent_tools_account_idx ON crm.agent_tools (account_id);

-- Which agent may use which tool, and which result fields it may read (NULL = all).
CREATE TABLE IF NOT EXISTS crm.tool_grants (
  tool_id        UUID NOT NULL REFERENCES crm.agent_tools(id) ON DELETE CASCADE,
  agent_key      TEXT NOT NULL,
  allowed_fields TEXT[],
  granted_by     TEXT,
  granted_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (tool_id, agent_key)
);

-- Each execution is also the spend ledger: active runs count their reservation,
-- finished runs their actual cost, per unit (USD and credits are never mixed).
CREATE TABLE IF NOT EXISTS crm.tool_runs (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  tool_id             UUID NOT NULL REFERENCES crm.agent_tools(id),
  account_id          UUID NOT NULL REFERENCES crm.integration_accounts(id),
  agent_key           TEXT NOT NULL,
  task_ref            TEXT,
  profile_id          UUID,
  prospecting_run_id  UUID,
  idempotency_key     TEXT NOT NULL,
  request_hash        TEXT NOT NULL,
  arguments           JSONB NOT NULL,
  simulated           BOOLEAN NOT NULL DEFAULT false,
  status              TEXT NOT NULL CHECK (status IN
                        ('reserved', 'launching', 'running', 'succeeded', 'partial', 'failed',
                         'cancelled', 'uncertain', 'blocked')),
  status_reason       TEXT,
  provider_run_id     TEXT,
  provider_status     TEXT,
  provider_dataset_id TEXT,
  cost_unit           TEXT NOT NULL CHECK (cost_unit IN ('USD', 'credits')),
  reserved_amount     NUMERIC(18, 4) NOT NULL DEFAULT 0,
  actual_amount       NUMERIC(18, 4),
  result_count        INTEGER NOT NULL DEFAULT 0,
  checkpoint          JSONB NOT NULL DEFAULT '{}',
  error_kind          TEXT,
  error               TEXT,                              -- sanitized, never contains credentials
  created_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  started_at          TIMESTAMPTZ,
  finished_at         TIMESTAMPTZ,
  updated_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (agent_key, idempotency_key)
);
CREATE INDEX IF NOT EXISTS tool_runs_tool_idx    ON crm.tool_runs (tool_id, created_at);
CREATE INDEX IF NOT EXISTS tool_runs_account_idx ON crm.tool_runs (account_id, created_at);
CREATE INDEX IF NOT EXISTS tool_runs_active_idx  ON crm.tool_runs (status) WHERE status IN ('reserved', 'launching', 'running');

CREATE TABLE IF NOT EXISTS crm.tool_run_results (
  id             BIGSERIAL PRIMARY KEY,
  run_id         UUID NOT NULL REFERENCES crm.tool_runs(id) ON DELETE CASCADE,
  source_item_id TEXT NOT NULL,
  item           JSONB NOT NULL,                         -- normalized candidate (company, contact, evidence, source)
  crm_match      JSONB NOT NULL DEFAULT '{}',            -- new | existing_company | existing_contact | existing_lead | suppressed
  lead_id        UUID REFERENCES crm.leads(id) ON DELETE SET NULL,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (run_id, source_item_id)
);

-- Default permissions (work order §9). Applied when a tool is created; admins edit them after.
CREATE OR REPLACE FUNCTION crm.default_tool_agents(p_category TEXT)
RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE p_category
    WHEN 'company_discovery'  THEN ARRAY['nadia', 'raka']
    WHEN 'contact_enrichment' THEN ARRAY['nadia', 'raka', 'adrian', 'clara']
    WHEN 'technical_research' THEN ARRAY['nadia', 'raka', 'maya']
    WHEN 'lead_qualification' THEN ARRAY['nadia', 'raka', 'maya', 'adrian']
    WHEN 'list_access'        THEN ARRAY['nadia', 'raka']
    ELSE ARRAY[]::TEXT[] END;
$$;

CREATE OR REPLACE FUNCTION crm.on_agent_tool_insert()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  INSERT INTO crm.tool_grants (tool_id, agent_key, granted_by)
  SELECT NEW.id, a, 'default' FROM unnest(crm.default_tool_agents(NEW.category)) AS a
  ON CONFLICT DO NOTHING;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS agent_tools_default_grants ON crm.agent_tools;
CREATE TRIGGER agent_tools_default_grants AFTER INSERT ON crm.agent_tools
  FOR EACH ROW EXECUTE FUNCTION crm.on_agent_tool_insert();

-- Spend committed in a period: reservations of active runs + actual cost of finished runs.
CREATE OR REPLACE FUNCTION crm.tool_spend(p_tool UUID, p_account UUID, p_unit TEXT, p_since TIMESTAMPTZ)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
  SELECT coalesce(sum(CASE WHEN status IN ('reserved', 'launching', 'running', 'uncertain')
                           THEN greatest(reserved_amount, coalesce(actual_amount, 0))
                           ELSE coalesce(actual_amount, 0) END), 0)
    FROM crm.tool_runs
   WHERE cost_unit = p_unit AND created_at >= p_since AND NOT simulated
     AND (p_tool IS NULL OR tool_id = p_tool) AND (p_account IS NULL OR account_id = p_account);
$$;

-- Reserve an execution atomically: recheck permission, enabled state, concurrency, rate
-- limit and budgets under a row lock, so concurrent requests can never overspend.
-- Same agent + idempotency key + payload returns the original run.
CREATE OR REPLACE FUNCTION crm.reserve_tool_run(
  p_tool UUID, p_agent TEXT, p_idem TEXT, p_hash TEXT, p_args JSONB, p_reserve NUMERIC,
  p_task TEXT, p_profile UUID, p_prospecting_run UUID
) RETURNS crm.tool_runs LANGUAGE plpgsql AS $$
DECLARE
  t     crm.agent_tools%ROWTYPE;
  a     crm.integration_accounts%ROWTYPE;
  r     crm.tool_runs%ROWTYPE;
  day0  TIMESTAMPTZ := date_trunc('day', now() AT TIME ZONE 'Asia/Jakarta') AT TIME ZONE 'Asia/Jakarta';
  mon0  TIMESTAMPTZ := date_trunc('month', now() AT TIME ZONE 'Asia/Jakarta') AT TIME ZONE 'Asia/Jakarta';
  sim   BOOLEAN;
BEGIN
  SELECT * INTO r FROM crm.tool_runs WHERE agent_key = p_agent AND idempotency_key = p_idem;
  IF FOUND THEN
    IF r.request_hash = p_hash THEN RETURN r; END IF;
    RAISE EXCEPTION 'idempotency key already used with a different request' USING ERRCODE = 'CB409';
  END IF;

  SELECT * INTO t FROM crm.agent_tools WHERE id = p_tool FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'tool not found' USING ERRCODE = 'P0002'; END IF;
  IF NOT EXISTS (SELECT 1 FROM crm.tool_grants WHERE tool_id = p_tool AND agent_key = p_agent)
     OR NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_agent AND kind = 'agent' AND active) THEN
    RAISE EXCEPTION 'agent % is not granted this tool', p_agent USING ERRCODE = 'CB403';
  END IF;
  SELECT * INTO a FROM crm.integration_accounts WHERE id = t.account_id FOR UPDATE;
  IF NOT t.enabled THEN RAISE EXCEPTION 'tool is disabled' USING ERRCODE = 'CB423'; END IF;
  IF a.status <> 'active' THEN
    RAISE EXCEPTION 'provider account is % (%)', a.status, a.label USING ERRCODE = 'CB423';
  END IF;
  sim := a.mode = 'simulated';

  IF (SELECT count(*) FROM crm.tool_runs WHERE tool_id = p_tool AND status IN ('reserved', 'launching', 'running')) >= t.max_concurrency
     OR (SELECT count(*) FROM crm.tool_runs WHERE account_id = a.id AND status IN ('reserved', 'launching', 'running')) >= a.max_concurrency THEN
    RAISE EXCEPTION 'concurrency limit reached; retry later' USING ERRCODE = 'CB429';
  END IF;
  IF a.rate_limit_per_minute IS NOT NULL AND
     (SELECT count(*) FROM crm.tool_runs WHERE account_id = a.id AND created_at > now() - interval '1 minute') >= a.rate_limit_per_minute THEN
    RAISE EXCEPTION 'rate limit reached; retry later' USING ERRCODE = 'CB429';
  END IF;

  IF NOT sim AND p_reserve IS NULL THEN
    RAISE EXCEPTION 'cost cannot be bounded for this tool; set a maximum cost per run' USING ERRCODE = 'CB402';
  END IF;
  IF NOT sim AND p_reserve > 0 THEN
    IF t.max_cost_per_run IS NOT NULL AND p_reserve > t.max_cost_per_run THEN
      RAISE EXCEPTION 'run would exceed the maximum cost per run' USING ERRCODE = 'CB402';
    END IF;
    IF t.daily_budget IS NOT NULL AND crm.tool_spend(p_tool, NULL, t.cost_unit, day0) + p_reserve > t.daily_budget THEN
      RAISE EXCEPTION 'tool daily budget exhausted' USING ERRCODE = 'CB402';
    END IF;
    IF t.monthly_budget IS NOT NULL AND crm.tool_spend(p_tool, NULL, t.cost_unit, mon0) + p_reserve > t.monthly_budget THEN
      RAISE EXCEPTION 'tool monthly budget exhausted' USING ERRCODE = 'CB402';
    END IF;
    IF a.budget_unit = t.cost_unit THEN
      IF a.daily_budget IS NOT NULL AND crm.tool_spend(NULL, a.id, t.cost_unit, day0) + p_reserve > a.daily_budget THEN
        RAISE EXCEPTION 'account daily budget exhausted' USING ERRCODE = 'CB402';
      END IF;
      IF a.monthly_budget IS NOT NULL AND crm.tool_spend(NULL, a.id, t.cost_unit, mon0) + p_reserve > a.monthly_budget THEN
        RAISE EXCEPTION 'account monthly budget exhausted' USING ERRCODE = 'CB402';
      END IF;
    END IF;
  END IF;

  INSERT INTO crm.tool_runs (tool_id, account_id, agent_key, task_ref, profile_id, prospecting_run_id,
                             idempotency_key, request_hash, arguments, simulated, status, cost_unit, reserved_amount)
  VALUES (p_tool, a.id, p_agent, p_task, p_profile, p_prospecting_run, p_idem, p_hash, p_args, sim, 'reserved',
          t.cost_unit, CASE WHEN sim THEN 0 ELSE coalesce(p_reserve, 0) END)
  RETURNING * INTO r;
  PERFORM crm.emit('tool_run.reserved', NULL, NULL, NULL,
                   jsonb_build_object('run_id', r.id, 'tool_id', p_tool, 'agent', p_agent, 'simulated', sim), p_task);
  RETURN r;
END;
$$;

-- ═════════════════════════════════════════
-- PROSPECTING PROFILES + RUNS (standing objectives)
-- ═════════════════════════════════════════
CREATE TABLE IF NOT EXISTS crm.prospecting_profiles (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name               TEXT NOT NULL,
  status             TEXT NOT NULL DEFAULT 'active' CHECK (status IN ('active', 'paused')),
  markets            TEXT[] NOT NULL DEFAULT '{}',
  industries         TEXT[] NOT NULL DEFAULT '{}',
  company_size_min   INTEGER CHECK (company_size_min >= 0),
  company_size_max   INTEGER CHECK (company_size_max >= 0),
  decision_makers    TEXT[] NOT NULL DEFAULT '{}',
  services           TEXT[] NOT NULL DEFAULT '{}',
  notes              TEXT,                               -- extra guidance for Raka
  discovery_goal     INTEGER NOT NULL DEFAULT 100 CHECK (discovery_goal > 0),
  qualification_goal INTEGER NOT NULL DEFAULT 20 CHECK (qualification_goal > 0),
  schedule_days      INTEGER[] NOT NULL DEFAULT '{1,2,3,4,5}',   -- ISO weekday: 1 = Monday
  schedule_time      TIME NOT NULL DEFAULT '08:00',
  time_zone          TEXT NOT NULL DEFAULT 'Asia/Jakarta',
  owner_key          TEXT NOT NULL DEFAULT 'raka',
  accountable_key    TEXT NOT NULL DEFAULT 'nadia',
  created_by         TEXT,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (company_size_max IS NULL OR company_size_min IS NULL OR company_size_max >= company_size_min)
);

CREATE TABLE IF NOT EXISTS crm.prospecting_runs (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  profile_id   UUID NOT NULL REFERENCES crm.prospecting_profiles(id) ON DELETE CASCADE,
  window_start TIMESTAMPTZ NOT NULL,                     -- one run per profile and time window
  trigger      TEXT NOT NULL CHECK (trigger IN ('schedule', 'manual')),
  status       TEXT NOT NULL DEFAULT 'queued' CHECK (status IN
                 ('queued', 'claimed', 'completed', 'partial', 'blocked', 'failed', 'cancelled')),
  claimed_by   TEXT,
  task_ref     TEXT,
  -- { sources_searched, unique_candidates, duplicates, qualified, spend: {USD, credits},
  --   shortfalls, failures, coverage_warnings, next_steps }
  summary      JSONB NOT NULL DEFAULT '{}',
  requested_by TEXT,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  claimed_at   TIMESTAMPTZ,
  finished_at  TIMESTAMPTZ,
  UNIQUE (profile_id, window_start)
);

-- Create the queued run for every active profile whose scheduled window has started
-- today (local time) and has no run yet. Safe to call repeatedly.
CREATE OR REPLACE FUNCTION crm.enqueue_due_prospecting(p_now TIMESTAMPTZ DEFAULT now())
RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE n INTEGER;
BEGIN
  INSERT INTO crm.prospecting_runs (profile_id, window_start, trigger, status)
  SELECT p.id, ((p_now AT TIME ZONE p.time_zone)::DATE + p.schedule_time) AT TIME ZONE p.time_zone, 'schedule', 'queued'
    FROM crm.prospecting_profiles p
   WHERE p.status = 'active'
     AND extract(isodow FROM (p_now AT TIME ZONE p.time_zone))::INTEGER = ANY (p.schedule_days)
     AND (p_now AT TIME ZONE p.time_zone)::TIME >= p.schedule_time
  ON CONFLICT (profile_id, window_start) DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  RETURN n;
END;
$$;

-- ═════════════════════════════════════════
-- ACCESS: integrations are service-role only (admin API and agent API enforce roles).
-- ═════════════════════════════════════════
DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['integration_accounts', 'integration_secrets', 'agent_tools', 'tool_grants',
                           'tool_runs', 'tool_run_results', 'prospecting_profiles', 'prospecting_runs'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON crm.%I FROM anon, authenticated', t);
  END LOOP;
END $$;

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 7 · Commercial CRM
--
--   7.1 Opportunity classification, value status, interaction channel
--   7.2 Sales funnel report
--   7.3 Partner relationships
--   7.4 Commercial records (admin only): estimates, contracts, milestones, invoices,
--       receipts, earned revenue, costs, hours, conversions, goals, scenarios
--   7.5 Commercial writes (one checked function per action, admin only)
--   7.6 Commercial reports (admin only)
--   7.7 Founder capacity (admin only)
--   7.8 Access
--
-- Everything is additive. New classifications are empty until someone sets them.
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────
-- 7.1 · Classification
-- Stable keys; the labels live in lib/commercial.ts. NULL means "not known yet".
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.text_list(p JSONB)
RETURNS TEXT[] LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE WHEN jsonb_typeof(p) = 'array'
              THEN ARRAY(SELECT trim(x) FROM jsonb_array_elements_text(p) AS x WHERE trim(x) <> '')
              ELSE '{}'::TEXT[] END;
$$;

-- The commercial brief holds the qualification prompts. Known keys only, text values only.
CREATE OR REPLACE FUNCTION crm.valid_commercial_brief(p JSONB)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE AS $$
  SELECT jsonb_typeof(p) = 'object' AND NOT EXISTS (
    SELECT 1 FROM jsonb_each(CASE WHEN jsonb_typeof(p) = 'object' THEN p ELSE '{}'::jsonb END) AS e(k, v)
     WHERE jsonb_typeof(v) <> 'string' OR length(v #>> '{}') > 2000 OR k <> ALL (ARRAY[
       'buyer_problem', 'proposed_deliverable', 'acceptance_criteria', 'buying_route', 'open_questions',
       'sponsor', 'budget_owner', 'funding_status', 'procurement_path', 'eligibility', 'existing_relationship', 'decision_deadline',
       'contracting_partner', 'end_customer', 'work_package', 'subcontracting_permission', 'payment_terms', 'repeat_potential',
       'remote_eligibility', 'submission_rules', 'payment_method', 'fees', 'expected_hours', 'follow_on_potential']));
$$;

-- Only what the source itself states. A prospecting tool finds companies we then approach.
CREATE OR REPLACE FUNCTION crm.acquisition_from_source(p_source_type TEXT, p_source_name TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN p_source_type IN ('referral', 'marketplace', 'procurement', 'event', 'community') THEN p_source_type
    WHEN p_source_type = 'inbound' AND lower(p_source_name) = 'website' THEN 'website'
    WHEN p_source_type = 'discovery' THEN 'outbound'
  END;
$$;

DO $$
DECLARE t TEXT;
BEGIN
  FOREACH t IN ARRAY ARRAY['leads', 'deals'] LOOP
    EXECUTE format($f$
      ALTER TABLE crm.%I
        ADD COLUMN IF NOT EXISTS buyer_type             TEXT,
        ADD COLUMN IF NOT EXISTS market_country         TEXT,
        ADD COLUMN IF NOT EXISTS market_time_zone       TEXT,
        ADD COLUMN IF NOT EXISTS service                TEXT,
        ADD COLUMN IF NOT EXISTS secondary_capabilities TEXT[] NOT NULL DEFAULT '{}',
        ADD COLUMN IF NOT EXISTS engagement_type        TEXT,
        ADD COLUMN IF NOT EXISTS acquisition_channel    TEXT,
        ADD COLUMN IF NOT EXISTS commercial_brief       JSONB NOT NULL DEFAULT '{}'
    $f$, t);
    EXECUTE format('ALTER TABLE crm.%I DROP CONSTRAINT IF EXISTS %I', t, t || '_classification_check');
    EXECUTE format($f$
      ALTER TABLE crm.%I ADD CONSTRAINT %I CHECK (
        (buyer_type IS NULL OR buyer_type IN ('institution', 'agency_integrator', 'direct_business'))
        AND (market_country IS NULL OR market_country ~ '^[A-Z]{2}$')
        AND (service IS NULL OR service IN ('enterprise_systems', 'applied_ai', 'data_integration', 'engineering_partnerships'))
        AND (engagement_type IS NULL OR engagement_type IN
              ('paid_assessment', 'proof_of_concept', 'fixed_scope', 'subcontracted', 'maintenance', 'monthly'))
        AND (acquisition_channel IS NULL OR acquisition_channel IN
              ('referral', 'website', 'linkedin', 'marketplace', 'procurement', 'event', 'community', 'outbound', 'other'))
        AND crm.valid_commercial_brief(commercial_brief))
    $f$, t, t || '_classification_check');
  END LOOP;
END $$;
COMMENT ON COLUMN crm.deals.buyer_type IS 'Who signs and pays for this opportunity, not the end customer.';
COMMENT ON COLUMN crm.deals.market_country IS 'ISO 3166-1 alpha-2 country of the contracting buyer. Never inferred from currency.';

ALTER TABLE crm.deals
  ADD COLUMN IF NOT EXISTS value_status  TEXT,
  ADD COLUMN IF NOT EXISTS value_review  BOOLEAN NOT NULL DEFAULT false,
  ADD COLUMN IF NOT EXISTS loss_category TEXT,
  -- The buyer message or meeting that confirms a current scope. No foreign key: a second
  -- deals/activities relationship would make existing `activities → deals` queries ambiguous.
  ADD COLUMN IF NOT EXISTS scope_confirmed_activity_id UUID,
  ADD COLUMN IF NOT EXISTS repeat_of_deal_id UUID REFERENCES crm.deals(id) ON DELETE SET NULL;

-- Existing deals: a positive amount was always an estimate. A zero could mean "free" or
-- "nobody entered it", so it is kept, shown as unpriced and flagged for review.
DO $$
BEGIN
  IF EXISTS (SELECT 1 FROM crm.deals WHERE value_status IS NULL) THEN
    ALTER TABLE crm.deals DISABLE TRIGGER USER;       -- keep version, updated_at and the audit log as they were
    UPDATE crm.deals
       SET value_status = CASE WHEN coalesce(value, 0) > 0 THEN 'internal_estimate' ELSE 'unknown' END,
           value_review = coalesce(value, 0) <= 0
     WHERE value_status IS NULL;
    ALTER TABLE crm.deals ENABLE TRIGGER USER;
  END IF;
END $$;
ALTER TABLE crm.deals
  ALTER COLUMN value_status SET NOT NULL,             -- filled by crm.normalize_deal when omitted
  ALTER COLUMN value DROP DEFAULT,
  ALTER COLUMN currency DROP DEFAULT,
  ALTER COLUMN currency DROP NOT NULL;
ALTER TABLE crm.deals DROP CONSTRAINT IF EXISTS deals_commercial_check;
ALTER TABLE crm.deals ADD CONSTRAINT deals_commercial_check CHECK (
  value_status IN ('unknown', 'internal_estimate', 'quoted', 'agreed')
  AND (value IS NULL OR value >= 0)
  AND (loss_category IS NULL OR loss_category IN
        ('no_response', 'budget_unavailable', 'price', 'no_current_need', 'incumbent', 'competitor',
         'procurement_ineligible', 'offshore_restriction', 'capacity', 'payment_risk', 'postponed', 'other'))
  AND repeat_of_deal_id IS DISTINCT FROM id) NOT VALID;
COMMENT ON COLUMN crm.deals.value IS 'ScaleJade''s fee in deals.currency on the basis in value_status. NULL when unpriced. Not booked revenue.';
CREATE INDEX IF NOT EXISTS deals_repeat_of_idx ON crm.deals (repeat_of_deal_id);

CREATE OR REPLACE FUNCTION crm.clean_classification()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  NEW.buyer_type          := nullif(nullif(trim(NEW.buyer_type), ''), 'unknown');
  NEW.service             := nullif(nullif(trim(NEW.service), ''), 'unknown');
  NEW.engagement_type     := nullif(nullif(trim(NEW.engagement_type), ''), 'unknown');
  NEW.acquisition_channel := nullif(nullif(trim(NEW.acquisition_channel), ''), 'unknown');
  NEW.market_country      := upper(nullif(nullif(trim(NEW.market_country), ''), 'unknown'));
  NEW.market_time_zone    := nullif(trim(NEW.market_time_zone), '');
  NEW.commercial_brief    := coalesce(NEW.commercial_brief, '{}');
  NEW.secondary_capabilities := coalesce(NEW.secondary_capabilities, '{}');
  IF NEW.market_time_zone IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM pg_timezone_names WHERE name = NEW.market_time_zone) THEN
    RAISE EXCEPTION 'unknown time zone %', NEW.market_time_zone USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS leads_clean_classification ON crm.leads;
CREATE TRIGGER leads_clean_classification BEFORE INSERT OR UPDATE ON crm.leads
  FOR EACH ROW EXECUTE FUNCTION crm.clean_classification();
DROP TRIGGER IF EXISTS deals_clean_classification ON crm.deals;
CREATE TRIGGER deals_clean_classification BEFORE INSERT OR UPDATE ON crm.deals
  FOR EACH ROW EXECUTE FUNCTION crm.clean_classification();

-- Value rules, for the dashboard and the API alike. Older clients that send only `value`
-- keep working: a positive amount becomes an internal estimate, zero or null means unpriced.
CREATE OR REPLACE FUNCTION crm.normalize_deal()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  IF TG_OP = 'INSERT' THEN
    NEW.value_status := coalesce(NEW.value_status,
                                 CASE WHEN coalesce(NEW.value, 0) > 0 THEN 'internal_estimate' ELSE 'unknown' END);
  ELSE
    NEW.value_status := coalesce(NEW.value_status, OLD.value_status);
    IF NEW.value IS DISTINCT FROM OLD.value AND NEW.value_status = OLD.value_status THEN
      IF coalesce(NEW.value, 0) = 0 THEN NEW.value_status := 'unknown';
      ELSIF OLD.value_status = 'unknown' THEN NEW.value_status := 'internal_estimate';
      END IF;
    END IF;
    IF NEW.value IS DISTINCT FROM OLD.value OR NEW.value_status <> OLD.value_status THEN
      NEW.value_review := false;
    END IF;
  END IF;
  NEW.currency := upper(nullif(trim(NEW.currency), ''));

  IF NEW.value_status = 'unknown' THEN
    IF NOT NEW.value_review THEN NEW.value := NULL; END IF;      -- a flagged historical zero is kept
  ELSIF NEW.value IS NULL THEN
    RAISE EXCEPTION 'a % value needs an amount', replace(NEW.value_status, '_', ' ') USING ERRCODE = 'check_violation';
  ELSIF NEW.currency IS NULL THEN
    RAISE EXCEPTION 'a priced deal needs an explicit currency' USING ERRCODE = 'check_violation';
  END IF;

  IF NEW.scope_confirmed_activity_id IS NOT NULL
     AND (TG_OP = 'INSERT' OR NEW.scope_confirmed_activity_id IS DISTINCT FROM OLD.scope_confirmed_activity_id)
     AND NOT EXISTS (
       SELECT 1 FROM crm.activities a
        WHERE a.id = NEW.scope_confirmed_activity_id
          AND (a.deal_id = NEW.id OR (NEW.lead_id IS NOT NULL AND a.lead_id = NEW.lead_id))
          AND (a.direction = 'inbound' OR a.kind = 'meeting') AND a.visibility <> 'draft'
          AND coalesce(a.buyer_signal, '') NOT IN ('rejection', 'opt_out')) THEN
    RAISE EXCEPTION 'buyer confirmation needs a buyer message or meeting recorded on this deal' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS deals_normalize ON crm.deals;
CREATE TRIGGER deals_normalize BEFORE INSERT OR UPDATE ON crm.deals
  FOR EACH ROW EXECUTE FUNCTION crm.normalize_deal();

-- Channel of one interaction, separate from how the opportunity was first acquired.
-- `kind` keeps its existing values, so LinkedIn and marketplace messages stay kind 'other'.
ALTER TABLE crm.activities ADD COLUMN IF NOT EXISTS channel TEXT;
ALTER TABLE crm.activities DROP CONSTRAINT IF EXISTS activities_channel_check;
ALTER TABLE crm.activities ADD CONSTRAINT activities_channel_check CHECK (channel IS NULL OR channel IN
  ('email', 'whatsapp', 'linkedin', 'marketplace', 'phone', 'meeting', 'other'));

CREATE OR REPLACE FUNCTION crm.normalize_activity()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  -- A reply logged against a lead that has since become a deal belongs to the deal.
  IF NEW.deal_id IS NULL AND NEW.lead_id IS NOT NULL THEN
    SELECT deal_id INTO NEW.deal_id FROM crm.leads WHERE id = NEW.lead_id;
  END IF;
  NEW.channel := coalesce(NEW.channel, CASE
    WHEN NEW.kind IN ('email', 'whatsapp', 'meeting') THEN NEW.kind
    WHEN NEW.kind = 'call' THEN 'phone'
    WHEN NEW.kind = 'other' AND lower(NEW.provider) IN ('linkedin', 'marketplace') THEN lower(NEW.provider) END);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS activities_normalize ON crm.activities;
CREATE TRIGGER activities_normalize BEFORE INSERT ON crm.activities
  FOR EACH ROW EXECUTE FUNCTION crm.normalize_activity();

CREATE OR REPLACE FUNCTION crm.on_activity_delete()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  UPDATE crm.deals SET scope_confirmed_activity_id = NULL WHERE scope_confirmed_activity_id = OLD.id;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS activities_after_delete ON crm.activities;
CREATE TRIGGER activities_after_delete AFTER DELETE ON crm.activities
  FOR EACH ROW EXECUTE FUNCTION crm.on_activity_delete();

-- ─────────────────────────────────────────
-- 7.2 · Sales funnel
-- One row per opportunity: a converted lead and its deal are the same opportunity.
-- ─────────────────────────────────────────
-- Profiles are service-role only; this returns just the name for grouping.
CREATE OR REPLACE FUNCTION crm.prospecting_profile_name(p_run UUID)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT p.name FROM crm.prospecting_runs r JOIN crm.prospecting_profiles p ON p.id = r.profile_id WHERE r.id = p_run;
$$;
REVOKE EXECUTE ON FUNCTION crm.prospecting_profile_name(UUID) FROM PUBLIC, anon;

CREATE OR REPLACE FUNCTION crm.opportunity_list(p_group_by TEXT)
RETURNS TABLE (opportunity_id UUID, deal_id UUID, lead_id UUID, title TEXT, group_key TEXT,
               stage TEXT, closed_at TIMESTAMPTZ, loss_category TEXT, enquiry_at TIMESTAMPTZ)
LANGUAGE plpgsql STABLE AS $$
BEGIN
  IF p_group_by NOT IN ('acquisition_channel', 'buyer_type', 'market_country', 'service', 'owner', 'profile') THEN
    RAISE EXCEPTION 'cannot group by %', p_group_by USING ERRCODE = 'check_violation';
  END IF;
  RETURN QUERY
  WITH o AS (
    SELECT d.id AS oid, d.id AS did, d.lead_id AS lid, d.title AS ttl, d.stage AS stg, d.stage_changed_at AS chg, d.loss_category AS lcat,
           d.acquisition_channel, d.buyer_type, d.market_country, d.service, d.owner
      FROM crm.deals d
    UNION ALL
    SELECT l.id, NULL, l.id, l.title, NULL, NULL, NULL,
           l.acquisition_channel, l.buyer_type, l.market_country, l.service, l.owner
      FROM crm.leads l
     WHERE NOT EXISTS (SELECT 1 FROM crm.deals d WHERE d.lead_id = l.id OR d.id = l.deal_id)
  )
  SELECT o.oid, o.did, o.lid, o.ttl,
         coalesce(CASE p_group_by
           WHEN 'acquisition_channel' THEN o.acquisition_channel WHEN 'buyer_type' THEN o.buyer_type
           WHEN 'market_country' THEN o.market_country WHEN 'service' THEN o.service WHEN 'owner' THEN o.owner
           ELSE crm.prospecting_profile_name(l.prospecting_run_id) END, 'unknown'),
         o.stg, o.chg, o.lcat,
         CASE WHEN l.source_type = 'inbound' THEN l.captured_at END
    FROM o LEFT JOIN crm.leads l ON l.id = o.lid
   -- Leads known only from simulated tool runs are tests.
   WHERE NOT (EXISTS (SELECT 1 FROM crm.lead_evidence e WHERE e.lead_id = o.lid AND e.simulated)
              AND NOT EXISTS (SELECT 1 FROM crm.lead_evidence e WHERE e.lead_id = o.lid AND NOT e.simulated));
END;
$$;

-- Cohort report. An opportunity enters the cohort on its first confirmed outbound message or
-- submitted bid; later outcomes count up to the cutoff. Buyers who wrote first are reported
-- under `inbound`, never as replies to an approach.
CREATE OR REPLACE FUNCTION crm.sales_funnel(
  p_from TIMESTAMPTZ DEFAULT NULL, p_to TIMESTAMPTZ DEFAULT NULL,
  p_group_by TEXT DEFAULT 'acquisition_channel', p_cutoff TIMESTAMPTZ DEFAULT NULL
) RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
  f     TIMESTAMPTZ := coalesce(p_from, '-infinity');
  t     TIMESTAMPTZ := coalesce(p_to, 'infinity');
  c     TIMESTAMPTZ := least(coalesce(p_cutoff, now()), now());
  v_out JSONB;
BEGIN
  WITH opp AS (SELECT * FROM crm.opportunity_list(p_group_by)),
  act AS (
    SELECT o.opportunity_id, a.kind, a.direction, a.visibility, a.buyer_signal, a.occurred_at
      FROM opp o JOIN crm.activities a ON a.deal_id = o.deal_id
     WHERE a.occurred_at <= c AND a.visibility <> 'draft'
    UNION ALL
    SELECT o.opportunity_id, a.kind, a.direction, a.visibility, a.buyer_signal, a.occurred_at
      -- not yet a deal: every message on the lead; converted: only those the first branch did not count
      FROM opp o JOIN crm.activities a ON a.lead_id = o.lead_id AND (o.deal_id IS NULL OR a.deal_id IS DISTINCT FROM o.deal_id)
     WHERE a.occurred_at <= c AND a.visibility <> 'draft'
  ),
  firsts AS (
    SELECT o.*,
           (SELECT min(a.occurred_at) FROM act a WHERE a.opportunity_id = o.opportunity_id
               AND a.direction = 'outbound' AND a.visibility = 'delivered'
               AND a.kind IN ('email', 'whatsapp', 'call', 'document', 'other')) AS approached_at,
           least(CASE WHEN o.enquiry_at <= c THEN o.enquiry_at END,
                 (SELECT min(a.occurred_at) FROM act a WHERE a.opportunity_id = o.opportunity_id
                     AND a.direction = 'inbound' AND a.kind IN ('email', 'whatsapp', 'call', 'meeting', 'other'))) AS inbound_at
      FROM opp o
  ),
  cohort AS (
    SELECT x.*, (x.approached_at IS NULL OR coalesce(x.inbound_at < x.approached_at, false)) AS is_inbound,
           CASE WHEN x.approached_at IS NULL OR x.inbound_at < x.approached_at THEN x.inbound_at ELSE x.approached_at END AS start_at
      FROM firsts x
  ),
  flagged AS (
    SELECT k.group_key, k.is_inbound,
           jsonb_build_object('type', CASE WHEN k.deal_id IS NULL THEN 'lead' ELSE 'deal' END,
                              'id', k.opportunity_id, 'label', k.title) AS rec,
           EXISTS (SELECT 1 FROM act a WHERE a.opportunity_id = k.opportunity_id AND a.direction = 'inbound'
                      AND a.kind IN ('email', 'whatsapp', 'call', 'meeting', 'other') AND a.occurred_at >= k.start_at) AS replied,
           EXISTS (SELECT 1 FROM act a WHERE a.opportunity_id = k.opportunity_id AND a.direction = 'inbound'
                      AND a.buyer_signal = 'positive' AND a.occurred_at >= k.start_at) AS positive,
           EXISTS (SELECT 1 FROM act a WHERE a.opportunity_id = k.opportunity_id AND a.kind = 'meeting'
                      AND a.occurred_at >= k.start_at) AS met,
           EXISTS (SELECT 1 FROM crm.proposals p WHERE p.deal_id = k.deal_id AND p.status IN ('sent', 'superseded')
                      AND p.sent_at <= c) AS proposed,
           (k.stage = 'Won' AND k.closed_at <= c) IS TRUE AS won,
           CASE WHEN k.stage = 'Lost' AND k.closed_at <= c THEN coalesce(k.loss_category, 'uncategorised') END AS lost
      FROM cohort k WHERE k.start_at BETWEEN f AND t
  ),
  summed AS (
    SELECT coalesce(group_key, '__total__') AS key, grouping(group_key) AS is_total, is_inbound,
           jsonb_build_object(
             'opportunities', jsonb_build_object('count', count(*), 'records', coalesce(jsonb_agg(rec), '[]')),
             'replied',   jsonb_build_object('count', count(*) FILTER (WHERE replied),  'records', coalesce(jsonb_agg(rec) FILTER (WHERE replied), '[]')),
             'positive',  jsonb_build_object('count', count(*) FILTER (WHERE positive), 'records', coalesce(jsonb_agg(rec) FILTER (WHERE positive), '[]')),
             'meetings',  jsonb_build_object('count', count(*) FILTER (WHERE met),      'records', coalesce(jsonb_agg(rec) FILTER (WHERE met), '[]')),
             'proposals', jsonb_build_object('count', count(*) FILTER (WHERE proposed), 'records', coalesce(jsonb_agg(rec) FILTER (WHERE proposed), '[]')),
             'wins',      jsonb_build_object('count', count(*) FILTER (WHERE won),      'records', coalesce(jsonb_agg(rec) FILTER (WHERE won), '[]')),
             'losses',    jsonb_build_object('count', count(lost), 'records',
                            coalesce(jsonb_agg(rec || jsonb_build_object('reason', lost)) FILTER (WHERE lost IS NOT NULL), '[]'))) AS body
      FROM flagged GROUP BY GROUPING SETS ((group_key, is_inbound), (is_inbound))
  )
  SELECT jsonb_build_object(
    'groups', coalesce((SELECT jsonb_agg(jsonb_build_object('key', g.key, 'approached', g.a, 'inbound', g.i)
                                         ORDER BY (g.key = 'unknown'), g.key)
                          FROM (SELECT key, (jsonb_agg(body) FILTER (WHERE NOT is_inbound))->0 AS a,
                                            (jsonb_agg(body) FILTER (WHERE is_inbound))->0 AS i
                                  FROM summed WHERE is_total = 0 GROUP BY key) g), '[]'),
    'total', jsonb_build_object('approached', (SELECT body FROM summed WHERE is_total = 1 AND NOT is_inbound),
                                'inbound',    (SELECT body FROM summed WHERE is_total = 1 AND is_inbound)))
    INTO v_out;
  RETURN v_out || jsonb_build_object('group_by', p_group_by, 'from', p_from, 'to', p_to, 'cutoff', c, 'generated_at', now());
END;
$$;

-- ─────────────────────────────────────────
-- 7.3 · Partner relationships
-- The status belongs to the relationship, so losing an opportunity never changes it.
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.partner_relationships (
  company_id     UUID PRIMARY KEY REFERENCES crm.companies(id) ON DELETE CASCADE,
  status         TEXT NOT NULL DEFAULT 'identified' CHECK (status IN
                   ('identified', 'introduced', 'capabilities_discussed', 'partnership_established',
                    'first_paid_engagement', 'repeat_partner')),
  owner          TEXT REFERENCES crm.team_members(key),
  next_check_in  DATE,
  permitted_work TEXT,
  notes          TEXT,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at     TIMESTAMPTZ NOT NULL DEFAULT now()
);
ALTER TABLE crm.partner_relationships ENABLE ROW LEVEL SECURITY;
DROP POLICY IF EXISTS "partner_relationships: authenticated full access" ON crm.partner_relationships;
CREATE POLICY "partner_relationships: authenticated full access" ON crm.partner_relationships
  FOR ALL TO authenticated USING (true) WITH CHECK (true);
REVOKE ALL ON crm.partner_relationships FROM anon;
GRANT SELECT, INSERT, UPDATE, DELETE ON crm.partner_relationships TO authenticated, service_role;

-- ─────────────────────────────────────────
-- 7.4 · Commercial records (admin only)
--
-- An internal management view, not an accounting ledger. Amounts exclude VAT. Business dates
-- are calendar dates in Asia/Jakarta; timestamps are UTC. Entries are never edited or deleted:
-- a correction is a new linked entry. Deals with a contract cannot be deleted.
-- Nothing here is written to the shared audit log or the event outbox.
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.jakarta_today()
RETURNS DATE LANGUAGE sql STABLE AS $$ SELECT (now() AT TIME ZONE 'Asia/Jakarta')::DATE $$;

CREATE TABLE IF NOT EXISTS crm.finance_settings (
  id                 BOOLEAN PRIMARY KEY DEFAULT true CHECK (id),
  reporting_currency CHAR(3) NOT NULL DEFAULT 'IDR' CHECK (reporting_currency ~ '^[A-Z]{3}$'),
  hourly_cost        NUMERIC(18, 2) CHECK (hourly_cost >= 0),          -- internal cost of a founder hour; NULL = not set
  hourly_currency    CHAR(3) CHECK (hourly_currency ~ '^[A-Z]{3}$'),
  updated_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK ((hourly_cost IS NULL) = (hourly_currency IS NULL))
);

CREATE TABLE IF NOT EXISTS crm.annual_goals (
  year       INTEGER PRIMARY KEY CHECK (year BETWEEN 2000 AND 2100),
  amount     NUMERIC(18, 2) NOT NULL CHECK (amount > 0),               -- earned services revenue
  currency   CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS crm.founders (
  id         UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  name       TEXT NOT NULL UNIQUE,
  active     BOOLEAN NOT NULL DEFAULT true,
  created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Quote assumptions. Each save is a new revision, so the first one stays available.
CREATE TABLE IF NOT EXISTS crm.deal_estimates (
  id                 UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  deal_id            UUID NOT NULL REFERENCES crm.deals(id) ON DELETE CASCADE,
  revision           INTEGER NOT NULL,
  currency           CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  fee                NUMERIC(18, 2) CHECK (fee >= 0),
  delivery_hours     NUMERIC(8, 2) CHECK (delivery_hours >= 0),
  sales_hours        NUMERIC(8, 2) CHECK (sales_hours >= 0),
  coordination_hours NUMERIC(8, 2) CHECK (coordination_hours >= 0),
  platform_fees      NUMERIC(18, 2) CHECK (platform_fees >= 0),
  other_expenses     NUMERIC(18, 2) CHECK (other_expenses >= 0),
  hourly_cost        NUMERIC(18, 2) CHECK (hourly_cost >= 0),          -- in `currency`; copied so later changes keep history
  payment_terms      TEXT,
  first_payment_on   DATE,
  repeat_potential   TEXT,
  note               TEXT,
  created_by         TEXT NOT NULL,
  created_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (deal_id, revision)
);

CREATE TABLE IF NOT EXISTS crm.contracts (
  id              UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  deal_id         UUID NOT NULL UNIQUE REFERENCES crm.deals(id) ON DELETE RESTRICT,
  title           TEXT NOT NULL,
  amount          NUMERIC(18, 2) NOT NULL CHECK (amount > 0),
  currency        CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  signed_on       DATE NOT NULL,
  reference       TEXT NOT NULL CHECK (trim(reference) <> ''),          -- order or agreement number / link
  notes           TEXT,
  costs_confirmed_at TIMESTAMPTZ,                                       -- "all direct costs are recorded"
  created_by      TEXT NOT NULL,
  created_at      TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS crm.contract_adjustments (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  contract_id  UUID NOT NULL REFERENCES crm.contracts(id) ON DELETE RESTRICT,
  amount       NUMERIC(18, 2) NOT NULL CHECK (amount <> 0),
  effective_on DATE NOT NULL,
  reference    TEXT NOT NULL CHECK (trim(reference) <> ''),
  reason       TEXT NOT NULL CHECK (trim(reason) <> ''),
  request_id   UUID UNIQUE,
  created_by   TEXT NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS crm.payment_milestones (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  contract_id UUID NOT NULL REFERENCES crm.contracts(id) ON DELETE RESTRICT,
  title       TEXT NOT NULL,
  amount      NUMERIC(18, 2) NOT NULL CHECK (amount > 0),
  expected_on DATE NOT NULL,
  cancelled_at TIMESTAMPTZ,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  updated_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS crm.invoices (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  contract_id  UUID NOT NULL REFERENCES crm.contracts(id) ON DELETE RESTRICT,
  milestone_id UUID REFERENCES crm.payment_milestones(id) ON DELETE RESTRICT,
  number       TEXT NOT NULL UNIQUE CHECK (trim(number) <> ''),
  amount       NUMERIC(18, 2) NOT NULL CHECK (amount > 0),
  status       TEXT NOT NULL DEFAULT 'draft' CHECK (status IN ('draft', 'issued', 'discarded')),
  issued_on    DATE,
  due_on       DATE,
  created_by   TEXT NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (status <> 'issued' OR (issued_on IS NOT NULL AND due_on >= issued_on))
);

CREATE TABLE IF NOT EXISTS crm.invoice_credits (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  invoice_id  UUID NOT NULL REFERENCES crm.invoices(id) ON DELETE RESTRICT,
  amount      NUMERIC(18, 2) NOT NULL CHECK (amount > 0),
  credited_on DATE NOT NULL,
  reference   TEXT NOT NULL CHECK (trim(reference) <> ''),
  reason      TEXT NOT NULL CHECK (trim(reason) <> ''),
  request_id  UUID UNIQUE,
  created_by  TEXT NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Money in (kind receipt) and back out (kind refund). `amount` is what reached or left the
-- account. A fee or tax withheld before settlement is recorded beside it, so the customer's
-- invoice can be settled in full while cash shows the net amount.
CREATE TABLE IF NOT EXISTS crm.receipts (
  id                   UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  contract_id          UUID NOT NULL REFERENCES crm.contracts(id) ON DELETE RESTRICT,
  kind                 TEXT NOT NULL DEFAULT 'receipt' CHECK (kind IN ('receipt', 'refund')),
  refund_of            UUID REFERENCES crm.receipts(id) ON DELETE RESTRICT,
  amount               NUMERIC(18, 2) NOT NULL CHECK (amount > 0),
  withheld_amount      NUMERIC(18, 2) NOT NULL DEFAULT 0 CHECK (withheld_amount >= 0),
  withheld_kind        TEXT CHECK (withheld_kind IN ('platform_fee', 'bank_fee', 'tax')),
  settled_on           DATE NOT NULL,
  settlement_account   TEXT NOT NULL CHECK (trim(settlement_account) <> ''),
  settlement_reference TEXT NOT NULL CHECK (trim(settlement_reference) <> ''),
  reason               TEXT,
  created_by           TEXT NOT NULL,
  created_at           TIMESTAMPTZ NOT NULL DEFAULT now(),
  UNIQUE (settlement_account, settlement_reference),
  CHECK ((kind = 'refund') = (refund_of IS NOT NULL)),
  CHECK (kind = 'receipt' OR withheld_amount = 0),
  CHECK ((withheld_amount = 0) = (withheld_kind IS NULL))
);

-- Applying a receipt to an invoice. A negative row reverses an earlier allocation.
CREATE TABLE IF NOT EXISTS crm.receipt_allocations (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  receipt_id   UUID NOT NULL REFERENCES crm.receipts(id) ON DELETE RESTRICT,
  invoice_id   UUID NOT NULL REFERENCES crm.invoices(id) ON DELETE RESTRICT,
  amount       NUMERIC(18, 2) NOT NULL CHECK (amount <> 0),
  reason       TEXT,
  request_id   UUID UNIQUE,
  created_by   TEXT NOT NULL,
  created_at   TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (amount > 0 OR reason IS NOT NULL)
);

-- Revenue is earned only when a person confirms completed work, with evidence.
CREATE TABLE IF NOT EXISTS crm.earned_entries (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  contract_id  UUID NOT NULL REFERENCES crm.contracts(id) ON DELETE RESTRICT,
  revenue_type TEXT NOT NULL DEFAULT 'services' CHECK (revenue_type IN ('services', 'product')),
  amount       NUMERIC(18, 2) NOT NULL CHECK (amount <> 0),
  earned_on    DATE NOT NULL,
  evidence     TEXT NOT NULL CHECK (trim(evidence) <> ''),
  corrects_id  UUID REFERENCES crm.earned_entries(id) ON DELETE RESTRICT,
  request_id   UUID UNIQUE,
  confirmed_by TEXT NOT NULL,
  confirmed_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (amount > 0 OR corrects_id IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS crm.cost_entries (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  deal_id     UUID REFERENCES crm.deals(id) ON DELETE RESTRICT,
  lead_id     UUID REFERENCES crm.leads(id) ON DELETE RESTRICT,
  -- acquisition: cost of winning work. The others are direct costs of delivering it.
  -- platform_fee is only for fees paid separately; a fee withheld from a receipt is counted there.
  kind        TEXT NOT NULL CHECK (kind IN ('acquisition', 'contractor', 'platform_fee', 'other_direct')),
  amount      NUMERIC(18, 2) NOT NULL CHECK (amount <> 0),
  currency    CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  incurred_on DATE NOT NULL,
  description TEXT NOT NULL CHECK (trim(description) <> ''),
  corrects_id UUID REFERENCES crm.cost_entries(id) ON DELETE RESTRICT,
  request_id  UUID UNIQUE,
  created_by  TEXT NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (deal_id IS NOT NULL OR lead_id IS NOT NULL),
  CHECK (amount > 0 OR corrects_id IS NOT NULL)
);

CREATE TABLE IF NOT EXISTS crm.time_entries (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  founder_id  UUID NOT NULL REFERENCES crm.founders(id) ON DELETE RESTRICT,
  deal_id     UUID REFERENCES crm.deals(id) ON DELETE RESTRICT,
  lead_id     UUID REFERENCES crm.leads(id) ON DELETE RESTRICT,
  kind        TEXT NOT NULL CHECK (kind IN ('sales', 'coordination', 'delivery')),
  hours       NUMERIC(6, 2) NOT NULL CHECK (hours <> 0 AND hours BETWEEN -200 AND 200),
  worked_on   DATE NOT NULL,
  note        TEXT,
  corrects_id UUID REFERENCES crm.time_entries(id) ON DELETE RESTRICT,
  request_id  UUID UNIQUE,
  created_by  TEXT NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (deal_id IS NOT NULL OR lead_id IS NOT NULL),
  CHECK (hours > 0 OR corrects_id IS NOT NULL)
);

-- One documented rate applied to one amount: 1 from_currency = rate to_currency.
-- A new conversion supersedes the previous one and keeps it.
CREATE TABLE IF NOT EXISTS crm.money_conversions (
  id               UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  entity           TEXT NOT NULL CHECK (entity IN ('contract', 'adjustment', 'milestone', 'invoice', 'receipt', 'earned')),
  entity_id        UUID NOT NULL,
  from_currency    CHAR(3) NOT NULL CHECK (from_currency ~ '^[A-Z]{3}$'),
  to_currency      CHAR(3) NOT NULL CHECK (to_currency ~ '^[A-Z]{3}$'),
  original_amount  NUMERIC(18, 2) NOT NULL,
  rate             NUMERIC(24, 10) NOT NULL CHECK (rate > 0),
  rate_date        DATE NOT NULL,
  source           TEXT NOT NULL CHECK (trim(source) <> ''),
  basis            TEXT NOT NULL CHECK (trim(basis) <> ''),
  converted_amount NUMERIC(18, 2) NOT NULL,
  superseded_at    TIMESTAMPTZ,
  created_by       TEXT NOT NULL,
  created_at       TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (from_currency <> to_currency)
);
CREATE UNIQUE INDEX IF NOT EXISTS money_conversions_current_idx
  ON crm.money_conversions (entity, entity_id, to_currency) WHERE superseded_at IS NULL;

-- A combined estimate for several opportunities whose split is unknown. Shown once, apart
-- from every actual total.
CREATE TABLE IF NOT EXISTS crm.planning_scenarios (
  id          UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  year        INTEGER NOT NULL CHECK (year BETWEEN 2000 AND 2100),
  name        TEXT NOT NULL CHECK (trim(name) <> ''),
  amount      NUMERIC(18, 2) NOT NULL CHECK (amount > 0),
  currency    CHAR(3) NOT NULL CHECK (currency ~ '^[A-Z]{3}$'),
  deal_ids    UUID[] NOT NULL DEFAULT '{}',
  note        TEXT,
  archived_at TIMESTAMPTZ,
  created_by  TEXT NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS crm.partner_terms (
  company_id UUID PRIMARY KEY REFERENCES crm.companies(id) ON DELETE CASCADE,
  terms      TEXT NOT NULL,
  updated_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS crm.finance_audit (
  id          BIGSERIAL PRIMARY KEY,
  occurred_at TIMESTAMPTZ NOT NULL DEFAULT now(),
  actor       TEXT NOT NULL,
  action      TEXT NOT NULL,
  deal_id     UUID,
  entity_id   TEXT,
  details     JSONB
);

-- Hours a founder has, from a Monday onwards, until the next row.
CREATE TABLE IF NOT EXISTS crm.founder_capacity (
  founder_id      UUID NOT NULL REFERENCES crm.founders(id) ON DELETE RESTRICT,
  from_week       DATE NOT NULL CHECK (extract(isodow FROM from_week) = 1),
  available_hours NUMERIC(5, 2) NOT NULL CHECK (available_hours BETWEEN 0 AND 100),
  sales_hours     NUMERIC(5, 2) NOT NULL DEFAULT 0 CHECK (sales_hours >= 0),
  admin_hours     NUMERIC(5, 2) NOT NULL DEFAULT 0 CHECK (admin_hours >= 0),
  other_hours     NUMERIC(5, 2) NOT NULL DEFAULT 0 CHECK (other_hours >= 0),
  updated_at      TIMESTAMPTZ NOT NULL DEFAULT now(),
  PRIMARY KEY (founder_id, from_week)
);

-- Planned delivery work. A contractor row is a cost to consider, never a commitment to hire.
CREATE TABLE IF NOT EXISTS crm.delivery_allocations (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  deal_id        UUID NOT NULL REFERENCES crm.deals(id) ON DELETE CASCADE,
  founder_id     UUID REFERENCES crm.founders(id) ON DELETE RESTRICT,
  contractor     TEXT,
  status         TEXT NOT NULL DEFAULT 'proposed' CHECK (status IN ('proposed', 'confirmed')),
  from_week      DATE NOT NULL CHECK (extract(isodow FROM from_week) = 1),
  to_week        DATE NOT NULL CHECK (extract(isodow FROM to_week) = 1),
  hours_per_week NUMERIC(5, 2) NOT NULL CHECK (hours_per_week > 0 AND hours_per_week <= 100),
  cost_amount    NUMERIC(18, 2) CHECK (cost_amount >= 0),
  cost_currency  CHAR(3) CHECK (cost_currency ~ '^[A-Z]{3}$'),
  note           TEXT,
  created_by     TEXT NOT NULL,
  created_at     TIMESTAMPTZ NOT NULL DEFAULT now(),
  CHECK (to_week >= from_week),
  CHECK ((founder_id IS NULL) <> (contractor IS NULL)),
  CHECK (cost_amount IS NULL OR (contractor IS NOT NULL AND cost_currency IS NOT NULL))
);

CREATE INDEX IF NOT EXISTS contract_adjustments_contract_idx ON crm.contract_adjustments (contract_id);
CREATE INDEX IF NOT EXISTS payment_milestones_contract_idx   ON crm.payment_milestones (contract_id);
CREATE INDEX IF NOT EXISTS invoices_contract_idx             ON crm.invoices (contract_id);
CREATE INDEX IF NOT EXISTS invoice_credits_invoice_idx       ON crm.invoice_credits (invoice_id);
CREATE INDEX IF NOT EXISTS receipts_contract_idx             ON crm.receipts (contract_id);
CREATE INDEX IF NOT EXISTS receipt_allocations_receipt_idx   ON crm.receipt_allocations (receipt_id);
CREATE INDEX IF NOT EXISTS receipt_allocations_invoice_idx   ON crm.receipt_allocations (invoice_id);
CREATE INDEX IF NOT EXISTS earned_entries_contract_idx       ON crm.earned_entries (contract_id);
CREATE INDEX IF NOT EXISTS cost_entries_deal_idx             ON crm.cost_entries (deal_id);
CREATE INDEX IF NOT EXISTS time_entries_deal_idx             ON crm.time_entries (deal_id);

-- ─────────────────────────────────────────
-- 7.5 · Commercial writes
-- Every function checks that a signed-in human admin is calling. The service role used by
-- /api/v1 has no signed-in user, so agents are refused here as well as by the grants in 7.8.
-- Repeating a call with the same request_id (or settlement reference) returns the first result.
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.require_admin()
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_key TEXT;
BEGIN
  SELECT key INTO v_key FROM crm.team_members
   WHERE auth_user_id = auth.uid() AND kind = 'human' AND can_approve AND active;
  IF v_key IS NULL THEN
    RAISE EXCEPTION 'only a signed-in admin can use commercial records' USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN v_key;
END;
$$;

-- Read a money amount: decimal, at most two places. NULL when absent.
CREATE OR REPLACE FUNCTION crm.money(p JSONB, p_key TEXT)
RETURNS NUMERIC LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE v NUMERIC := nullif(trim(p->>p_key), '')::NUMERIC;
BEGIN
  IF v <> round(v, 2) THEN
    RAISE EXCEPTION '% has more than two decimal places', p_key USING ERRCODE = 'check_violation';
  END IF;
  RETURN v;
END;
$$;

CREATE OR REPLACE FUNCTION crm.finance_log(p_action TEXT, p_deal UUID, p_entity TEXT, p_details JSONB)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  INSERT INTO crm.finance_audit (actor, action, deal_id, entity_id, details)
  VALUES (crm.require_admin(), p_action, p_deal, p_entity, p_details);
$$;

CREATE OR REPLACE FUNCTION crm.save_finance_settings(p JSONB)
RETURNS crm.finance_settings LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.finance_settings%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  INSERT INTO crm.finance_settings (id, reporting_currency, hourly_cost, hourly_currency)
  VALUES (true, upper(coalesce(p->>'reporting_currency', 'IDR')), crm.money(p, 'hourly_cost'),
          CASE WHEN crm.money(p, 'hourly_cost') IS NOT NULL THEN upper(p->>'hourly_currency') END)
  ON CONFLICT (id) DO UPDATE SET reporting_currency = EXCLUDED.reporting_currency, hourly_cost = EXCLUDED.hourly_cost,
    hourly_currency = EXCLUDED.hourly_currency, updated_at = now()
  RETURNING * INTO r;
  PERFORM crm.finance_log('settings', NULL, NULL, p);
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_annual_goal(p_year INTEGER, p_amount NUMERIC, p_currency TEXT)
RETURNS crm.annual_goals LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.annual_goals%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  INSERT INTO crm.annual_goals (year, amount, currency) VALUES (p_year, p_amount, upper(p_currency))
  ON CONFLICT (year) DO UPDATE SET amount = EXCLUDED.amount, currency = EXCLUDED.currency, updated_at = now()
  RETURNING * INTO r;
  PERFORM crm.finance_log('goal', NULL, p_year::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_estimate(p_deal UUID, p JSONB)
RETURNS crm.deal_estimates LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.deal_estimates%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  PERFORM 1 FROM crm.deals WHERE id = p_deal FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deal not found' USING ERRCODE = 'no_data_found'; END IF;
  INSERT INTO crm.deal_estimates (deal_id, revision, currency, fee, delivery_hours, sales_hours, coordination_hours,
                                  platform_fees, other_expenses, hourly_cost, payment_terms, first_payment_on,
                                  repeat_potential, note, created_by)
  VALUES (p_deal, (SELECT coalesce(max(revision), 0) + 1 FROM crm.deal_estimates WHERE deal_id = p_deal),
          upper(p->>'currency'), crm.money(p, 'fee'), crm.money(p, 'delivery_hours'), crm.money(p, 'sales_hours'),
          crm.money(p, 'coordination_hours'), crm.money(p, 'platform_fees'), crm.money(p, 'other_expenses'),
          crm.money(p, 'hourly_cost'), nullif(p->>'payment_terms', ''), nullif(p->>'first_payment_on', '')::DATE,
          nullif(p->>'repeat_potential', ''), nullif(p->>'note', ''), v_actor)
  RETURNING * INTO r;
  PERFORM crm.finance_log('estimate', p_deal, r.id::TEXT, jsonb_build_object('revision', r.revision));
  RETURN r;
END;
$$;

-- Lock a contract and return it. Every financial write goes through here, so totals are
-- checked one write at a time.
CREATE OR REPLACE FUNCTION crm.lock_contract(p_contract UUID)
RETURNS crm.contracts LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO k FROM crm.contracts WHERE id = p_contract FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'contract not found' USING ERRCODE = 'no_data_found'; END IF;
  RETURN k;
END;
$$;

-- Per-contract and per-invoice balances, shared by the checks and the reports.
CREATE OR REPLACE FUNCTION crm.contract_total(p_contract UUID)
RETURNS NUMERIC LANGUAGE sql STABLE AS $$
  SELECT k.amount + coalesce((SELECT sum(amount) FROM crm.contract_adjustments WHERE contract_id = k.id), 0)
    FROM crm.contracts k WHERE k.id = p_contract;
$$;

CREATE OR REPLACE FUNCTION crm.invoice_balances(p_contract UUID DEFAULT NULL)
RETURNS TABLE (invoice_id UUID, contract_id UUID, milestone_id UUID, status TEXT, net NUMERIC, applied NUMERIC, outstanding NUMERIC)
LANGUAGE sql STABLE AS $$
  SELECT i.id, i.contract_id, i.milestone_id, i.status, i.amount - x.credited, x.applied, i.amount - x.credited - x.applied
    FROM crm.invoices i
    CROSS JOIN LATERAL (SELECT
      coalesce((SELECT sum(c.amount) FROM crm.invoice_credits c WHERE c.invoice_id = i.id), 0) AS credited,
      coalesce((SELECT sum(a.amount) FROM crm.receipt_allocations a WHERE a.invoice_id = i.id), 0) AS applied) x
   WHERE p_contract IS NULL OR i.contract_id = p_contract;
$$;

CREATE OR REPLACE FUNCTION crm.receipt_balances(p_contract UUID DEFAULT NULL)
RETURNS TABLE (receipt_id UUID, contract_id UUID, refunded NUMERIC, allocated NUMERIC, unapplied NUMERIC)
LANGUAGE sql STABLE AS $$
  SELECT r.id, r.contract_id, x.refunded, x.allocated, r.amount + r.withheld_amount - x.refunded - x.allocated
    FROM crm.receipts r
    CROSS JOIN LATERAL (SELECT
      coalesce((SELECT sum(f.amount) FROM crm.receipts f WHERE f.refund_of = r.id), 0) AS refunded,
      coalesce((SELECT sum(a.amount) FROM crm.receipt_allocations a WHERE a.receipt_id = r.id), 0) AS allocated) x
   WHERE r.kind = 'receipt' AND (p_contract IS NULL OR r.contract_id = p_contract);
$$;

-- What is still expected per milestone. The billed part is replaced by the invoice balance.
-- An invoice not linked to a milestone reduces the earliest open ones, so nothing counts twice.
CREATE OR REPLACE FUNCTION crm.milestone_balances(p_contract UUID DEFAULT NULL)
RETURNS TABLE (milestone_id UUID, contract_id UUID, unbilled NUMERIC)
LANGUAGE sql STABLE AS $$
  WITH b AS (SELECT * FROM crm.invoice_balances(p_contract) WHERE status = 'issued'),
  m AS (
    SELECT m.id, m.contract_id, m.expected_on, m.created_at,
           greatest(m.amount - coalesce((SELECT sum(b.net) FROM b WHERE b.milestone_id = m.id), 0), 0) AS open_amount
      FROM crm.payment_milestones m
     WHERE m.cancelled_at IS NULL AND (p_contract IS NULL OR m.contract_id = p_contract)
  ),
  r AS (
    SELECT m.*, coalesce(sum(m.open_amount) OVER (PARTITION BY m.contract_id ORDER BY m.expected_on, m.created_at, m.id
                                                   ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS before,
           coalesce((SELECT sum(b.net) FROM b WHERE b.contract_id = m.contract_id AND b.milestone_id IS NULL), 0) AS loose
      FROM m
  )
  SELECT id, contract_id, open_amount - least(open_amount, greatest(loose - before, 0)) FROM r;
$$;

CREATE OR REPLACE FUNCTION crm.add_milestone(p_contract UUID, p JSONB)
RETURNS crm.payment_milestones LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE := crm.lock_contract(p_contract); r crm.payment_milestones%ROWTYPE;
BEGIN
  INSERT INTO crm.payment_milestones (contract_id, title, amount, expected_on)
  VALUES (k.id, coalesce(nullif(trim(p->>'title'), ''), 'Payment'), crm.money(p, 'amount'), (p->>'expected_on')::DATE)
  RETURNING * INTO r;
  IF (SELECT sum(amount) FROM crm.payment_milestones WHERE contract_id = k.id AND cancelled_at IS NULL) > crm.contract_total(k.id) THEN
    RAISE EXCEPTION 'payment milestones exceed the contract amount; record a contract adjustment first' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('milestone', k.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

-- Move the expected date, or cancel a milestone that has not been invoiced.
CREATE OR REPLACE FUNCTION crm.update_milestone(p_milestone UUID, p JSONB)
RETURNS crm.payment_milestones LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE; r crm.payment_milestones%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO r FROM crm.payment_milestones WHERE id = p_milestone;
  IF NOT FOUND THEN RAISE EXCEPTION 'milestone not found' USING ERRCODE = 'no_data_found'; END IF;
  k := crm.lock_contract(r.contract_id);
  IF (p->>'cancel')::BOOLEAN AND EXISTS (SELECT 1 FROM crm.invoice_balances(k.id) b
                                          WHERE b.milestone_id = r.id AND b.status <> 'discarded' AND b.net > 0) THEN
    RAISE EXCEPTION 'this milestone has an invoice; credit the invoice first' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('milestone_update', k.deal_id, r.id::TEXT, jsonb_build_object('before', to_jsonb(r), 'change', p));
  UPDATE crm.payment_milestones
     SET expected_on = coalesce(nullif(p->>'expected_on', '')::DATE, expected_on),
         cancelled_at = CASE WHEN (p->>'cancel')::BOOLEAN THEN now() ELSE cancelled_at END, updated_at = now()
   WHERE id = r.id RETURNING * INTO r;
  RETURN r;
END;
$$;

-- One contract per won deal. `milestones` is optional, so a small fixed-fee order is one call.
CREATE OR REPLACE FUNCTION crm.create_contract(p_deal UUID, p JSONB)
RETURNS crm.contracts LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE d crm.deals%ROWTYPE; r crm.contracts%ROWTYPE; m JSONB; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO d FROM crm.deals WHERE id = p_deal FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deal not found' USING ERRCODE = 'no_data_found'; END IF;
  IF d.stage <> 'Won' THEN
    RAISE EXCEPTION 'mark the deal Won before recording its contract' USING ERRCODE = 'check_violation';
  END IF;
  SELECT * INTO r FROM crm.contracts WHERE deal_id = p_deal;
  IF FOUND THEN
    IF r.amount = crm.money(p, 'amount') AND r.currency = upper(p->>'currency') AND r.reference = trim(p->>'reference') THEN
      RETURN r;                                                          -- repeated submit
    END IF;
    RAISE EXCEPTION 'this deal already has a contract; record a contract adjustment instead' USING ERRCODE = 'unique_violation';
  END IF;
  INSERT INTO crm.contracts (deal_id, title, amount, currency, signed_on, reference, notes, created_by)
  VALUES (p_deal, coalesce(nullif(trim(p->>'title'), ''), d.title), crm.money(p, 'amount'), upper(p->>'currency'),
          (p->>'signed_on')::DATE, trim(p->>'reference'), nullif(p->>'notes', ''), v_actor)
  RETURNING * INTO r;
  PERFORM crm.finance_log('contract', p_deal, r.id::TEXT, to_jsonb(r));
  FOR m IN SELECT * FROM jsonb_array_elements(coalesce(p->'milestones', '[]')) LOOP
    PERFORM crm.add_milestone(r.id, m);
  END LOOP;
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.adjust_contract(p_contract UUID, p JSONB)
RETURNS crm.contract_adjustments LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE := crm.lock_contract(p_contract); r crm.contract_adjustments%ROWTYPE;
BEGIN
  SELECT * INTO r FROM crm.contract_adjustments WHERE request_id = (p->>'request_id')::UUID;
  IF FOUND THEN RETURN r; END IF;
  INSERT INTO crm.contract_adjustments (contract_id, amount, effective_on, reference, reason, request_id, created_by)
  VALUES (k.id, crm.money(p, 'amount'), (p->>'effective_on')::DATE, trim(p->>'reference'), trim(p->>'reason'),
          (p->>'request_id')::UUID, crm.require_admin())
  RETURNING * INTO r;
  IF crm.contract_total(k.id) < greatest(
       0, coalesce((SELECT sum(net) FROM crm.invoice_balances(k.id) WHERE status <> 'discarded'), 0),
       coalesce((SELECT sum(amount) FROM crm.earned_entries WHERE contract_id = k.id), 0),
       coalesce((SELECT sum(amount) FROM crm.payment_milestones WHERE contract_id = k.id AND cancelled_at IS NULL), 0)) THEN
    RAISE EXCEPTION 'the contract would be smaller than its milestones, invoices or earned revenue' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('contract_adjustment', k.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.create_invoice(p_contract UUID, p JSONB)
RETURNS crm.invoices LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  k crm.contracts%ROWTYPE := crm.lock_contract(p_contract);
  r crm.invoices%ROWTYPE;
  v_milestone UUID := nullif(p->>'milestone_id', '')::UUID;
BEGIN
  SELECT * INTO r FROM crm.invoices WHERE number = trim(p->>'number');
  IF FOUND THEN
    IF r.contract_id = k.id AND r.amount = crm.money(p, 'amount') THEN RETURN r; END IF;
    RAISE EXCEPTION 'invoice number % is already used', r.number USING ERRCODE = 'unique_violation';
  END IF;
  IF p ? 'currency' AND upper(p->>'currency') <> k.currency THEN
    RAISE EXCEPTION 'the invoice must be in the contract currency (%)', k.currency USING ERRCODE = 'check_violation';
  END IF;
  IF v_milestone IS NOT NULL AND NOT EXISTS (SELECT 1 FROM crm.payment_milestones
       WHERE id = v_milestone AND contract_id = k.id AND cancelled_at IS NULL) THEN
    RAISE EXCEPTION 'that milestone is not open on this contract' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO crm.invoices (contract_id, milestone_id, number, amount, status, issued_on, due_on, created_by)
  VALUES (k.id, v_milestone, trim(p->>'number'), crm.money(p, 'amount'), coalesce(p->>'status', 'draft'),
          nullif(p->>'issued_on', '')::DATE, nullif(p->>'due_on', '')::DATE, crm.require_admin())
  RETURNING * INTO r;
  IF (SELECT sum(net) FROM crm.invoice_balances(k.id) WHERE status <> 'discarded') > crm.contract_total(k.id) THEN
    RAISE EXCEPTION 'invoices exceed the contract amount; record a contract adjustment first' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('invoice', k.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

-- Issue or discard a draft. An issued invoice is only changed by a credit.
CREATE OR REPLACE FUNCTION crm.update_invoice(p_invoice UUID, p JSONB)
RETURNS crm.invoices LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE; r crm.invoices%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO r FROM crm.invoices WHERE id = p_invoice;
  IF NOT FOUND THEN RAISE EXCEPTION 'invoice not found' USING ERRCODE = 'no_data_found'; END IF;
  k := crm.lock_contract(r.contract_id);
  SELECT * INTO r FROM crm.invoices WHERE id = p_invoice;
  IF r.status = p->>'status' THEN RETURN r; END IF;
  IF r.status <> 'draft' THEN
    RAISE EXCEPTION 'invoice % is already %; use a credit to correct it', r.number, r.status USING ERRCODE = 'check_violation';
  END IF;
  UPDATE crm.invoices SET status = p->>'status', issued_on = coalesce(nullif(p->>'issued_on', '')::DATE, issued_on),
                          due_on = coalesce(nullif(p->>'due_on', '')::DATE, due_on)
   WHERE id = r.id RETURNING * INTO r;
  PERFORM crm.finance_log('invoice_' || r.status, k.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.credit_invoice(p_invoice UUID, p JSONB)
RETURNS crm.invoice_credits LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE; i crm.invoices%ROWTYPE; r crm.invoice_credits%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO i FROM crm.invoices WHERE id = p_invoice;
  IF NOT FOUND THEN RAISE EXCEPTION 'invoice not found' USING ERRCODE = 'no_data_found'; END IF;
  k := crm.lock_contract(i.contract_id);
  SELECT * INTO r FROM crm.invoice_credits WHERE request_id = (p->>'request_id')::UUID;
  IF FOUND THEN RETURN r; END IF;
  IF (SELECT status FROM crm.invoices WHERE id = i.id) <> 'issued' THEN
    RAISE EXCEPTION 'only an issued invoice can be credited' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO crm.invoice_credits (invoice_id, amount, credited_on, reference, reason, request_id, created_by)
  VALUES (i.id, crm.money(p, 'amount'), (p->>'credited_on')::DATE, trim(p->>'reference'), trim(p->>'reason'),
          (p->>'request_id')::UUID, v_actor)
  RETURNING * INTO r;
  IF (SELECT outstanding FROM crm.invoice_balances(k.id) WHERE invoice_id = i.id) < 0 THEN
    RAISE EXCEPTION 'the credit is larger than the unpaid balance; reverse the payment allocation first' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('credit', k.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.allocate_receipt(p_receipt UUID, p JSONB)
RETURNS crm.receipt_allocations LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE; r crm.receipts%ROWTYPE; i crm.invoices%ROWTYPE; a crm.receipt_allocations%ROWTYPE;
        v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO r FROM crm.receipts WHERE id = p_receipt AND kind = 'receipt';
  IF NOT FOUND THEN RAISE EXCEPTION 'receipt not found' USING ERRCODE = 'no_data_found'; END IF;
  k := crm.lock_contract(r.contract_id);
  SELECT * INTO a FROM crm.receipt_allocations WHERE request_id = (p->>'request_id')::UUID;
  IF FOUND THEN RETURN a; END IF;
  SELECT * INTO i FROM crm.invoices WHERE id = (p->>'invoice_id')::UUID AND contract_id = k.id AND status = 'issued';
  IF NOT FOUND THEN RAISE EXCEPTION 'choose an issued invoice on the same contract' USING ERRCODE = 'check_violation'; END IF;
  INSERT INTO crm.receipt_allocations (receipt_id, invoice_id, amount, reason, request_id, created_by)
  VALUES (r.id, i.id, crm.money(p, 'amount'), nullif(trim(p->>'reason'), ''), (p->>'request_id')::UUID, v_actor)
  RETURNING * INTO a;
  IF (SELECT unapplied FROM crm.receipt_balances(k.id) WHERE receipt_id = r.id) < 0 THEN
    RAISE EXCEPTION 'that is more than the receipt has left to apply' USING ERRCODE = 'check_violation';
  END IF;
  IF (SELECT outstanding FROM crm.invoice_balances(k.id) WHERE invoice_id = i.id) < 0 THEN
    RAISE EXCEPTION 'that is more than invoice % still owes', i.number USING ERRCODE = 'check_violation';
  END IF;
  IF (SELECT sum(amount) FROM crm.receipt_allocations WHERE receipt_id = r.id AND invoice_id = i.id) < 0 THEN
    RAISE EXCEPTION 'you cannot reverse more than was allocated' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('allocation', k.deal_id, a.id::TEXT, to_jsonb(a));
  RETURN a;
END;
$$;

-- Replaying the same settlement reference returns the stored receipt and changes nothing.
CREATE OR REPLACE FUNCTION crm.record_receipt(p_contract UUID, p JSONB)
RETURNS crm.receipts LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  k crm.contracts%ROWTYPE := crm.lock_contract(p_contract);
  r crm.receipts%ROWTYPE;
  a JSONB;
BEGIN
  SELECT * INTO r FROM crm.receipts
   WHERE settlement_account = trim(p->>'settlement_account') AND settlement_reference = trim(p->>'settlement_reference');
  IF FOUND THEN
    IF r.contract_id = k.id AND r.kind = 'receipt' AND r.amount = crm.money(p, 'amount') THEN RETURN r; END IF;
    RAISE EXCEPTION 'settlement reference % is already recorded with different details', r.settlement_reference USING ERRCODE = 'unique_violation';
  END IF;
  IF upper(p->>'currency') IS DISTINCT FROM k.currency THEN
    RAISE EXCEPTION 'record the receipt in the contract currency (%), then add a conversion', k.currency USING ERRCODE = 'check_violation';
  END IF;
  IF (p->>'settled_on')::DATE > crm.jakarta_today() THEN
    RAISE EXCEPTION 'record money after it has settled' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO crm.receipts (contract_id, amount, withheld_amount, withheld_kind, settled_on,
                            settlement_account, settlement_reference, created_by)
  VALUES (k.id, crm.money(p, 'amount'), coalesce(crm.money(p, 'withheld_amount'), 0),
          CASE WHEN coalesce(crm.money(p, 'withheld_amount'), 0) > 0 THEN p->>'withheld_kind' END,
          (p->>'settled_on')::DATE, trim(p->>'settlement_account'), trim(p->>'settlement_reference'), crm.require_admin())
  RETURNING * INTO r;
  PERFORM crm.finance_log('receipt', k.deal_id, r.id::TEXT, to_jsonb(r));
  FOR a IN SELECT * FROM jsonb_array_elements(coalesce(p->'allocations', '[]')) LOOP
    PERFORM crm.allocate_receipt(r.id, a);
  END LOOP;
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.refund_receipt(p_receipt UUID, p JSONB)
RETURNS crm.receipts LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE; o crm.receipts%ROWTYPE; r crm.receipts%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO o FROM crm.receipts WHERE id = p_receipt AND kind = 'receipt';
  IF NOT FOUND THEN RAISE EXCEPTION 'receipt not found' USING ERRCODE = 'no_data_found'; END IF;
  k := crm.lock_contract(o.contract_id);
  SELECT * INTO r FROM crm.receipts
   WHERE settlement_account = o.settlement_account AND settlement_reference = trim(p->>'settlement_reference');
  IF FOUND THEN
    IF r.refund_of = o.id AND r.amount = crm.money(p, 'amount') THEN RETURN r; END IF;
    RAISE EXCEPTION 'settlement reference % is already recorded with different details', r.settlement_reference USING ERRCODE = 'unique_violation';
  END IF;
  INSERT INTO crm.receipts (contract_id, kind, refund_of, amount, settled_on, settlement_account, settlement_reference, reason, created_by)
  VALUES (k.id, 'refund', o.id, crm.money(p, 'amount'), (p->>'settled_on')::DATE, o.settlement_account,
          trim(p->>'settlement_reference'), nullif(trim(p->>'reason'), ''), v_actor)
  RETURNING * INTO r;
  IF (SELECT sum(amount) FROM crm.receipts WHERE refund_of = o.id) > o.amount THEN
    RAISE EXCEPTION 'refunds exceed the amount received' USING ERRCODE = 'check_violation';
  END IF;
  IF (SELECT unapplied FROM crm.receipt_balances(k.id) WHERE receipt_id = o.id) < 0 THEN
    RAISE EXCEPTION 'this receipt is applied to an invoice; reverse the allocation first' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('refund', k.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.confirm_earned(p_contract UUID, p JSONB)
RETURNS crm.earned_entries LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE := crm.lock_contract(p_contract); r crm.earned_entries%ROWTYPE; o crm.earned_entries%ROWTYPE;
BEGIN
  SELECT * INTO r FROM crm.earned_entries WHERE request_id = (p->>'request_id')::UUID;
  IF FOUND THEN RETURN r; END IF;
  IF (p->>'earned_on')::DATE > crm.jakarta_today() THEN
    RAISE EXCEPTION 'confirm revenue after the work is complete' USING ERRCODE = 'check_violation';
  END IF;
  IF nullif(p->>'corrects_id', '') IS NOT NULL THEN
    SELECT * INTO o FROM crm.earned_entries WHERE id = (p->>'corrects_id')::UUID AND contract_id = k.id;
    IF NOT FOUND THEN RAISE EXCEPTION 'the corrected entry is not on this contract' USING ERRCODE = 'check_violation'; END IF;
  END IF;
  INSERT INTO crm.earned_entries (contract_id, revenue_type, amount, earned_on, evidence, corrects_id, request_id, confirmed_by)
  VALUES (k.id, coalesce(o.revenue_type, p->>'revenue_type', 'services'), crm.money(p, 'amount'), (p->>'earned_on')::DATE,
          trim(p->>'evidence'), o.id, (p->>'request_id')::UUID, crm.require_admin())
  RETURNING * INTO r;
  IF (SELECT sum(amount) FROM crm.earned_entries WHERE contract_id = k.id) NOT BETWEEN 0 AND crm.contract_total(k.id)
     OR (o.id IS NOT NULL AND o.amount + (SELECT sum(amount) FROM crm.earned_entries WHERE corrects_id = o.id) < 0) THEN
    RAISE EXCEPTION 'earned revenue must stay between zero and the contract amount' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('earned', k.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.add_cost(p JSONB)
RETURNS crm.cost_entries LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.cost_entries%ROWTYPE; o crm.cost_entries%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO r FROM crm.cost_entries WHERE request_id = (p->>'request_id')::UUID;
  IF FOUND THEN RETURN r; END IF;
  IF nullif(p->>'corrects_id', '') IS NOT NULL THEN
    SELECT * INTO o FROM crm.cost_entries WHERE id = (p->>'corrects_id')::UUID FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'corrected entry not found' USING ERRCODE = 'no_data_found'; END IF;
  END IF;
  INSERT INTO crm.cost_entries (deal_id, lead_id, kind, amount, currency, incurred_on, description, corrects_id, request_id, created_by)
  VALUES (coalesce(o.deal_id, nullif(p->>'deal_id', '')::UUID), coalesce(o.lead_id, nullif(p->>'lead_id', '')::UUID),
          coalesce(o.kind, p->>'kind'), crm.money(p, 'amount'), coalesce(o.currency::TEXT, upper(p->>'currency')),
          (p->>'incurred_on')::DATE, trim(p->>'description'), o.id, (p->>'request_id')::UUID, v_actor)
  RETURNING * INTO r;
  IF o.id IS NOT NULL AND o.amount + (SELECT sum(amount) FROM crm.cost_entries WHERE corrects_id = o.id) < 0 THEN
    RAISE EXCEPTION 'the correction is larger than the original cost' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('cost', r.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.add_time(p JSONB)
RETURNS crm.time_entries LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.time_entries%ROWTYPE; o crm.time_entries%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  SELECT * INTO r FROM crm.time_entries WHERE request_id = (p->>'request_id')::UUID;
  IF FOUND THEN RETURN r; END IF;
  IF nullif(p->>'corrects_id', '') IS NOT NULL THEN
    SELECT * INTO o FROM crm.time_entries WHERE id = (p->>'corrects_id')::UUID FOR UPDATE;
    IF NOT FOUND THEN RAISE EXCEPTION 'corrected entry not found' USING ERRCODE = 'no_data_found'; END IF;
  END IF;
  INSERT INTO crm.time_entries (founder_id, deal_id, lead_id, kind, hours, worked_on, note, corrects_id, request_id, created_by)
  VALUES (coalesce(o.founder_id, (p->>'founder_id')::UUID), coalesce(o.deal_id, nullif(p->>'deal_id', '')::UUID),
          coalesce(o.lead_id, nullif(p->>'lead_id', '')::UUID), coalesce(o.kind, p->>'kind'), crm.money(p, 'hours'),
          (p->>'worked_on')::DATE, nullif(trim(p->>'note'), ''), o.id, (p->>'request_id')::UUID, v_actor)
  RETURNING * INTO r;
  IF o.id IS NOT NULL AND o.hours + (SELECT sum(hours) FROM crm.time_entries WHERE corrects_id = o.id) < 0 THEN
    RAISE EXCEPTION 'the correction is larger than the original hours' USING ERRCODE = 'check_violation';
  END IF;
  RETURN r;
END;
$$;

-- "Every direct cost of this contract is recorded." Until then its contribution is unknown.
CREATE OR REPLACE FUNCTION crm.confirm_costs(p_contract UUID, p_complete BOOLEAN)
RETURNS crm.contracts LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.contracts%ROWTYPE := crm.lock_contract(p_contract);
BEGIN
  UPDATE crm.contracts SET costs_confirmed_at = CASE WHEN p_complete THEN now() END WHERE id = k.id RETURNING * INTO k;
  PERFORM crm.finance_log('costs_confirmed', k.deal_id, k.id::TEXT, jsonb_build_object('complete', p_complete));
  RETURN k;
END;
$$;

-- Apply one documented rate to one or more amounts: p.items = [{ entity, id }].
CREATE OR REPLACE FUNCTION crm.record_conversion(p JSONB)
RETURNS INTEGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  it JSONB; v_id UUID; v_entity TEXT; v_amount NUMERIC; v_cur TEXT; v_deal UUID; n INTEGER := 0;
  v_actor TEXT := crm.require_admin();
  v_rate  NUMERIC := (p->>'rate')::NUMERIC;
BEGIN
  FOR it IN SELECT * FROM jsonb_array_elements(p->'items') LOOP
    v_id := (it->>'id')::UUID; v_entity := it->>'entity'; v_amount := NULL;
    SELECT x.amount, k.currency, k.deal_id INTO v_amount, v_cur, v_deal FROM (
      SELECT amount, id AS contract_id FROM crm.contracts            WHERE v_entity = 'contract'   AND id = v_id
      UNION ALL SELECT amount, contract_id FROM crm.contract_adjustments WHERE v_entity = 'adjustment' AND id = v_id
      UNION ALL SELECT amount, contract_id FROM crm.payment_milestones   WHERE v_entity = 'milestone'  AND id = v_id
      UNION ALL SELECT amount, contract_id FROM crm.invoices             WHERE v_entity = 'invoice'    AND id = v_id
      UNION ALL SELECT amount, contract_id FROM crm.receipts             WHERE v_entity = 'receipt'    AND id = v_id
      UNION ALL SELECT amount, contract_id FROM crm.earned_entries       WHERE v_entity = 'earned'     AND id = v_id
    ) x JOIN crm.contracts k ON k.id = x.contract_id;
    IF v_amount IS NULL THEN RAISE EXCEPTION '% % not found', v_entity, v_id USING ERRCODE = 'no_data_found'; END IF;
    IF v_cur <> upper(p->>'from_currency') THEN
      RAISE EXCEPTION 'the rate converts %, but this amount is in %', upper(p->>'from_currency'), v_cur USING ERRCODE = 'check_violation';
    END IF;
    UPDATE crm.money_conversions SET superseded_at = now()
     WHERE entity = v_entity AND entity_id = v_id AND to_currency = upper(p->>'to_currency') AND superseded_at IS NULL;
    INSERT INTO crm.money_conversions (entity, entity_id, from_currency, to_currency, original_amount, rate, rate_date,
                                       source, basis, converted_amount, created_by)
    VALUES (v_entity, v_id, v_cur, upper(p->>'to_currency'), v_amount, v_rate, (p->>'rate_date')::DATE,
            trim(p->>'source'), trim(p->>'basis'), round(v_amount * v_rate, 2), v_actor);
    PERFORM crm.finance_log('conversion', v_deal, v_id::TEXT, (p - 'items') || it);
    n := n + 1;
  END LOOP;
  RETURN n;
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_scenario(p JSONB)
RETURNS crm.planning_scenarios LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.planning_scenarios%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  IF p ? 'archive' THEN
    UPDATE crm.planning_scenarios SET archived_at = now() WHERE id = (p->>'archive')::UUID RETURNING * INTO r;
  ELSE
    IF EXISTS (SELECT 1 FROM crm.planning_scenarios s WHERE s.year = (p->>'year')::INTEGER AND s.archived_at IS NULL
                AND s.deal_ids && crm.text_list(p->'deal_ids')::UUID[]) THEN
      RAISE EXCEPTION 'one of these deals is already in another scenario for this year' USING ERRCODE = 'check_violation';
    END IF;
    INSERT INTO crm.planning_scenarios (year, name, amount, currency, deal_ids, note, created_by)
    VALUES ((p->>'year')::INTEGER, trim(p->>'name'), crm.money(p, 'amount'), upper(p->>'currency'),
            crm.text_list(p->'deal_ids')::UUID[], nullif(p->>'note', ''), v_actor)
    RETURNING * INTO r;
  END IF;
  PERFORM crm.finance_log('scenario', NULL, r.id::TEXT, p);
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_partner_terms(p_company UUID, p_terms TEXT)
RETURNS VOID LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_actor TEXT := crm.require_admin();
BEGIN
  IF nullif(trim(p_terms), '') IS NULL THEN DELETE FROM crm.partner_terms WHERE company_id = p_company;
  ELSE INSERT INTO crm.partner_terms (company_id, terms) VALUES (p_company, trim(p_terms))
       ON CONFLICT (company_id) DO UPDATE SET terms = EXCLUDED.terms, updated_at = now();
  END IF;
  PERFORM crm.finance_log('partner_terms', NULL, p_company::TEXT, NULL);
END;
$$;

-- Distinct contracts of this customer with money actually kept. Two payments on one contract
-- are one engagement.
CREATE OR REPLACE FUNCTION crm.paid_engagements(p_company UUID)
RETURNS INTEGER LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT count(*)::INTEGER FROM (
    SELECT k.id FROM crm.contracts k
      JOIN crm.deals d ON d.id = k.deal_id
      JOIN crm.receipts r ON r.contract_id = k.id
     WHERE d.company_id = p_company
     GROUP BY k.id
    HAVING sum(CASE r.kind WHEN 'refund' THEN -r.amount ELSE r.amount END) > 0) x;
$$;

CREATE OR REPLACE FUNCTION crm.check_partner_status()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_need INTEGER := CASE NEW.status WHEN 'first_paid_engagement' THEN 1 WHEN 'repeat_partner' THEN 2 ELSE 0 END;
BEGIN
  NEW.updated_at := now();
  IF v_need > 0 AND (TG_OP = 'INSERT' OR NEW.status <> OLD.status) AND crm.paid_engagements(NEW.company_id) < v_need THEN
    RAISE EXCEPTION 'this status needs % paid engagement(s) with a confirmed receipt', v_need USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS partner_relationships_status ON crm.partner_relationships;
CREATE TRIGGER partner_relationships_status BEFORE INSERT OR UPDATE ON crm.partner_relationships
  FOR EACH ROW EXECUTE FUNCTION crm.check_partner_status();

-- Called only by crm.resolve_duplicate, which deletes the merged record afterwards. The
-- foreign keys have not been moved yet, so a direct call could detach history: refuse it.
CREATE OR REPLACE FUNCTION crm.merge_linked_records(p_entity TEXT, p_keep UUID, p_drop UUID)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE k crm.partner_relationships%ROWTYPE; x crm.partner_relationships%ROWTYPE;
        ranks TEXT[] := ARRAY['identified', 'introduced', 'capabilities_discussed', 'partnership_established',
                              'first_paid_engagement', 'repeat_partner'];
BEGIN
  IF NOT EXISTS (SELECT 1 FROM crm.duplicate_reviews WHERE entity = p_entity AND status = 'open'
                    AND p_keep IN (record_a, record_b) AND p_drop IN (record_a, record_b)) THEN
    RAISE EXCEPTION 'records are only merged through a duplicate review' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF auth.uid() IS NOT NULL AND NOT crm.is_admin() THEN
    RAISE EXCEPTION 'only an admin can merge records' USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF p_entity = 'lead' THEN
    UPDATE crm.time_entries SET lead_id = p_keep WHERE lead_id = p_drop;
    UPDATE crm.cost_entries SET lead_id = p_keep WHERE lead_id = p_drop;
    RETURN '{}';
  END IF;

  SELECT * INTO x FROM crm.partner_relationships WHERE company_id = p_drop;
  IF NOT FOUND THEN RETURN '{}'; END IF;
  SELECT * INTO k FROM crm.partner_relationships WHERE company_id = p_keep;
  IF NOT FOUND THEN
    UPDATE crm.partner_relationships SET company_id = p_keep WHERE company_id = p_drop;
  ELSE
    UPDATE crm.partner_relationships SET
      status         = ranks[greatest(array_position(ranks, k.status), array_position(ranks, x.status))],
      owner          = coalesce(k.owner, x.owner),
      next_check_in  = least(k.next_check_in, x.next_check_in),
      permitted_work = coalesce(k.permitted_work, x.permitted_work),
      notes          = nullif(concat_ws(E'\n', k.notes, x.notes), '')
    WHERE company_id = p_keep;
  END IF;
  -- Terms are admin-only, so they are kept here and never copied into the shared merge snapshot.
  INSERT INTO crm.partner_terms (company_id, terms) SELECT p_keep, terms FROM crm.partner_terms WHERE company_id = p_drop
  ON CONFLICT (company_id) DO UPDATE SET terms = crm.partner_terms.terms || E'\n' || EXCLUDED.terms, updated_at = now();
  RETURN jsonb_build_object('partner_relationship', to_jsonb(x));
END;
$$;

-- ─────────────────────────────────────────
-- 7.6 · Commercial reports (admin only)
-- ─────────────────────────────────────────

-- Native totals per currency, plus one total in p_to. An amount without a recorded conversion
-- is listed in `missing` and left out of `total`, and `complete` turns false.
-- p_rows: [{ entity, id, deal_id, label, date, amount, currency }]
CREATE OR REPLACE FUNCTION crm.rollup_money(p_rows JSONB, p_to TEXT)
RETURNS JSONB LANGUAGE sql STABLE AS $$
  WITH r AS (
    SELECT x.*, CASE WHEN x.currency = p_to THEN x.amount ELSE round(x.amount * c.rate, 2) END AS converted,
           c.rate, c.rate_date, c.source AS rate_source
      FROM jsonb_to_recordset(p_rows) AS x(entity TEXT, id UUID, deal_id UUID, label TEXT, date DATE, amount NUMERIC, currency TEXT)
      LEFT JOIN crm.money_conversions c ON c.entity = x.entity AND c.entity_id = x.id AND c.to_currency = p_to
                                       AND c.superseded_at IS NULL AND x.currency <> p_to
  )
  SELECT jsonb_build_object(
    'by_currency', (SELECT coalesce(jsonb_object_agg(currency, s), '{}') FROM (SELECT currency, sum(amount) s FROM r GROUP BY currency) y),
    'currency', p_to,
    'total', (SELECT coalesce(sum(converted), 0) FROM r),
    'complete', NOT EXISTS (SELECT 1 FROM r WHERE converted IS NULL),
    'missing', (SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY date), '[]') FROM r WHERE converted IS NULL),
    'records', (SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY date), '[]') FROM r));
$$;

CREATE OR REPLACE FUNCTION crm.finance_summary(p_year INTEGER)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_actor TEXT := crm.require_admin();
  y0      DATE := make_date(p_year, 1, 1);
  y1      DATE := make_date(p_year, 12, 31);
  today   DATE := crm.jakarta_today();
  g       crm.annual_goals%ROWTYPE;
  v_to    TEXT;
  rows    JSONB;
  earned  JSONB;
  out     JSONB := '{}';
BEGIN
  SELECT * INTO g FROM crm.annual_goals WHERE year = p_year;
  v_to := coalesce(g.currency::TEXT, (SELECT reporting_currency::TEXT FROM crm.finance_settings), 'IDR');

  SELECT coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'contract' AS entity, k.id, k.deal_id, k.title || ' · ' || k.reference AS label, k.signed_on AS date, k.amount, k.currency
      FROM crm.contracts k WHERE k.signed_on BETWEEN y0 AND y1
    UNION ALL
    SELECT 'adjustment', a.id, k.deal_id, k.title || ' · adjustment ' || a.reference, a.effective_on, a.amount, k.currency
      FROM crm.contract_adjustments a JOIN crm.contracts k ON k.id = a.contract_id WHERE a.effective_on BETWEEN y0 AND y1) x;
  out := out || jsonb_build_object('signed_orders', crm.rollup_money(rows, v_to));

  SELECT coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'invoice' AS entity, i.id, k.deal_id, i.number || ' · ' || k.title AS label, i.issued_on AS date, i.amount, k.currency
      FROM crm.invoices i JOIN crm.contracts k ON k.id = i.contract_id WHERE i.status = 'issued' AND i.issued_on BETWEEN y0 AND y1
    UNION ALL
    SELECT 'invoice', i.id, k.deal_id, 'Credit ' || c.reference || ' on ' || i.number, c.credited_on, -c.amount, k.currency
      FROM crm.invoice_credits c JOIN crm.invoices i ON i.id = c.invoice_id JOIN crm.contracts k ON k.id = i.contract_id
     WHERE c.credited_on BETWEEN y0 AND y1) x;
  out := out || jsonb_build_object('invoiced', crm.rollup_money(rows, v_to));

  SELECT coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'receipt' AS entity, r.id, k.deal_id, initcap(r.kind) || ' ' || r.settlement_reference || ' · ' || k.title AS label,
           r.settled_on AS date, CASE r.kind WHEN 'refund' THEN -r.amount ELSE r.amount END AS amount, k.currency
      FROM crm.receipts r JOIN crm.contracts k ON k.id = r.contract_id WHERE r.settled_on BETWEEN y0 AND y1) x;
  out := out || jsonb_build_object('cash_collected', crm.rollup_money(rows, v_to));

  SELECT coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'receipt' AS entity, r.id, k.deal_id, replace(r.withheld_kind, '_', ' ') || ' on ' || r.settlement_reference AS label,
           r.settled_on AS date, r.withheld_amount AS amount, k.currency
      FROM crm.receipts r JOIN crm.contracts k ON k.id = r.contract_id
     WHERE r.withheld_amount > 0 AND r.settled_on BETWEEN y0 AND y1) x;
  out := out || jsonb_build_object('withheld', crm.rollup_money(rows, v_to));

  -- Positions today, whatever year they started in.
  SELECT coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'invoice' AS entity, i.id, k.deal_id, i.number || ' · ' || k.title AS label, i.due_on AS date, b.outstanding AS amount, k.currency
      FROM crm.invoice_balances() b JOIN crm.invoices i ON i.id = b.invoice_id JOIN crm.contracts k ON k.id = i.contract_id
     WHERE b.status = 'issued' AND b.outstanding > 0) x;
  out := out || jsonb_build_object('outstanding', crm.rollup_money(rows, v_to));

  SELECT rows || coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'milestone' AS entity, m.id, k.deal_id, m.title || ' · ' || k.title AS label, m.expected_on AS date, b.unbilled AS amount, k.currency
      FROM crm.milestone_balances() b JOIN crm.payment_milestones m ON m.id = b.milestone_id JOIN crm.contracts k ON k.id = m.contract_id
     WHERE b.unbilled > 0) x;
  out := out || jsonb_build_object('expected_collections', crm.rollup_money(rows, v_to) || jsonb_build_object(
    'overdue', (SELECT coalesce(jsonb_agg(e ORDER BY e->>'date'), '[]') FROM jsonb_array_elements(rows) e WHERE (e->>'date')::DATE < today)));

  SELECT coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'contract' AS entity, k.id, k.deal_id, k.title AS label, NULL::DATE AS date, u.amount, k.currency
      FROM crm.contracts k CROSS JOIN LATERAL (SELECT crm.contract_total(k.id)
             - coalesce((SELECT sum(net) FROM crm.invoice_balances(k.id) WHERE status = 'issued'), 0)
             - coalesce((SELECT sum(unbilled) FROM crm.milestone_balances(k.id)), 0) AS amount) u
     WHERE u.amount > 0) x;
  out := out || jsonb_build_object('unscheduled', crm.rollup_money(rows, v_to));

  SELECT coalesce(jsonb_agg(x), '[]') INTO rows FROM (
    SELECT 'receipt' AS entity, r.id, k.deal_id, r.settlement_reference || ' · ' || k.title AS label, r.settled_on AS date, b.unapplied AS amount, k.currency
      FROM crm.receipt_balances() b JOIN crm.receipts r ON r.id = b.receipt_id JOIN crm.contracts k ON k.id = r.contract_id
     WHERE b.unapplied > 0) x;
  out := out || jsonb_build_object('unapplied_deposits', crm.rollup_money(rows, v_to));

  SELECT coalesce(jsonb_agg(x) FILTER (WHERE x.revenue_type = 'services'), '[]') INTO rows FROM (
    SELECT 'earned' AS entity, e.id, k.deal_id, k.title || ' · ' || e.evidence AS label, e.earned_on AS date, e.amount, k.currency, e.revenue_type
      FROM crm.earned_entries e JOIN crm.contracts k ON k.id = e.contract_id WHERE e.earned_on BETWEEN y0 AND y1) x;
  earned := crm.rollup_money(rows, v_to);

  RETURN out || jsonb_build_object(
    'year', p_year, 'currency', v_to, 'as_of', today, 'generated_at', now(),
    'earned', earned,
    'target', CASE WHEN g.year IS NULL THEN NULL ELSE jsonb_build_object(
      'amount', g.amount, 'currency', g.currency, 'complete', earned->'complete',
      'remaining', greatest(g.amount - (earned->>'total')::NUMERIC, 0),
      'above_target', greatest((earned->>'total')::NUMERIC - g.amount, 0)) END,
    'needs_reconciliation', (SELECT coalesce(jsonb_agg(jsonb_build_object('deal_id', d.id, 'label', d.title, 'stage', d.stage)), '[]')
       FROM crm.contracts k JOIN crm.deals d ON d.id = k.deal_id WHERE d.stage <> 'Won'),
    'won_without_contract', (SELECT coalesce(jsonb_agg(jsonb_build_object('deal_id', d.id, 'label', d.title)), '[]')
       FROM crm.deals d WHERE d.stage = 'Won' AND NOT EXISTS (SELECT 1 FROM crm.contracts k WHERE k.deal_id = d.id)),
    'scenarios', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'amount', s.amount, 'currency', s.currency, 'note', s.note,
         'deals', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', d.id, 'title', d.title, 'stage', d.stage,
                     'priced', d.value_status <> 'unknown',
                     'contracted', EXISTS (SELECT 1 FROM crm.contracts k WHERE k.deal_id = d.id)) ORDER BY d.title), '[]')
                     FROM crm.deals d WHERE d.id = ANY (s.deal_ids))) ORDER BY s.created_at), '[]')
       FROM crm.planning_scenarios s WHERE s.year = p_year AND s.archived_at IS NULL));
END;
$$;

-- Actual costs and hours per contract. Contribution stays NULL until the costs are confirmed
-- complete and all in the contract currency. A fee withheld from a receipt counts once, here.
CREATE OR REPLACE FUNCTION crm.contract_actuals(p_contract UUID DEFAULT NULL)
RETURNS TABLE (contract_id UUID, deal_id UUID, currency TEXT, total NUMERIC, direct_costs NUMERIC, costs_complete BOOLEAN,
               contribution NUMERIC, delivery_hours NUMERIC, sales_hours NUMERIC, coordination_hours NUMERIC)
LANGUAGE sql STABLE AS $$
  SELECT k.id, k.deal_id, k.currency::TEXT, t.total, c.direct, c.complete, CASE WHEN c.complete THEN t.total - c.direct END,
         h.delivery, h.sales, h.coordination
    FROM crm.contracts k
    CROSS JOIN LATERAL (SELECT crm.contract_total(k.id) AS total) t
    CROSS JOIN LATERAL (
      SELECT coalesce((SELECT sum(e.amount) FROM crm.cost_entries e LEFT JOIN crm.leads l ON l.id = e.lead_id
                        WHERE coalesce(e.deal_id, l.deal_id) = k.deal_id AND e.kind <> 'acquisition' AND e.currency = k.currency), 0)
           + coalesce((SELECT sum(r.withheld_amount) FROM crm.receipts r
                        WHERE r.contract_id = k.id AND r.withheld_kind IN ('platform_fee', 'bank_fee')), 0) AS direct,
             k.costs_confirmed_at IS NOT NULL AND NOT EXISTS (
               SELECT 1 FROM crm.cost_entries e LEFT JOIN crm.leads l ON l.id = e.lead_id
                WHERE coalesce(e.deal_id, l.deal_id) = k.deal_id AND e.kind <> 'acquisition' AND e.currency <> k.currency) AS complete) c
    CROSS JOIN LATERAL (
      SELECT sum(e.hours) FILTER (WHERE e.kind = 'delivery') AS delivery, sum(e.hours) FILTER (WHERE e.kind = 'sales') AS sales,
             sum(e.hours) FILTER (WHERE e.kind = 'coordination') AS coordination
        FROM crm.time_entries e LEFT JOIN crm.leads l ON l.id = e.lead_id WHERE coalesce(e.deal_id, l.deal_id) = k.deal_id) h
   WHERE p_contract IS NULL OR k.id = p_contract;
$$;

CREATE OR REPLACE FUNCTION crm.deal_finance(p_deal UUID)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_actor TEXT := crm.require_admin(); k crm.contracts%ROWTYPE;
BEGIN
  SELECT * INTO k FROM crm.contracts WHERE deal_id = p_deal;
  RETURN jsonb_build_object(
    'settings', (SELECT to_jsonb(s) FROM crm.finance_settings s),
    'founders', (SELECT coalesce(jsonb_agg(to_jsonb(f) ORDER BY f.name), '[]') FROM crm.founders f WHERE f.active),
    'estimates', (SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.revision DESC), '[]') FROM crm.deal_estimates e WHERE e.deal_id = p_deal),
    'costs', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.incurred_on DESC, c.created_at DESC), '[]')
                FROM crm.cost_entries c LEFT JOIN crm.leads l ON l.id = c.lead_id WHERE coalesce(c.deal_id, l.deal_id) = p_deal),
    'time', (SELECT coalesce(jsonb_agg(to_jsonb(t) || jsonb_build_object('founder', f.name) ORDER BY t.worked_on DESC, t.created_at DESC), '[]')
               FROM crm.time_entries t JOIN crm.founders f ON f.id = t.founder_id LEFT JOIN crm.leads l ON l.id = t.lead_id
              WHERE coalesce(t.deal_id, l.deal_id) = p_deal),
    'contract', CASE WHEN k.id IS NULL THEN NULL ELSE to_jsonb(k) || jsonb_build_object('total', crm.contract_total(k.id)) END,
    'actuals', (SELECT to_jsonb(a) FROM crm.contract_actuals(k.id) a WHERE k.id IS NOT NULL),
    'needs_reconciliation', k.id IS NOT NULL AND (SELECT stage FROM crm.deals WHERE id = p_deal) <> 'Won',
    'adjustments', (SELECT coalesce(jsonb_agg(to_jsonb(a) ORDER BY a.effective_on), '[]') FROM crm.contract_adjustments a WHERE a.contract_id = k.id),
    'milestones', (SELECT coalesce(jsonb_agg(to_jsonb(m) || jsonb_build_object('unbilled', coalesce(b.unbilled, 0)) ORDER BY m.expected_on, m.created_at), '[]')
                     FROM crm.payment_milestones m LEFT JOIN crm.milestone_balances(k.id) b ON b.milestone_id = m.id
                    WHERE m.contract_id = k.id AND m.cancelled_at IS NULL),
    'invoices', (SELECT coalesce(jsonb_agg(to_jsonb(i) || jsonb_build_object('net', b.net, 'applied', b.applied, 'outstanding', b.outstanding,
                          'overdue', i.status = 'issued' AND b.outstanding > 0 AND i.due_on < crm.jakarta_today(),
                          'credits', (SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.credited_on), '[]') FROM crm.invoice_credits c WHERE c.invoice_id = i.id))
                        ORDER BY i.created_at), '[]')
                   FROM crm.invoices i JOIN crm.invoice_balances(k.id) b ON b.invoice_id = i.id WHERE i.status <> 'discarded'),
    'receipts', (SELECT coalesce(jsonb_agg(to_jsonb(r) || jsonb_build_object('unapplied', b.unapplied,
                          'allocations', (SELECT coalesce(jsonb_agg(to_jsonb(a) || jsonb_build_object('number', i.number) ORDER BY a.created_at), '[]')
                                            FROM crm.receipt_allocations a JOIN crm.invoices i ON i.id = a.invoice_id WHERE a.receipt_id = r.id))
                        ORDER BY r.settled_on, r.created_at), '[]')
                   FROM crm.receipts r LEFT JOIN crm.receipt_balances(k.id) b ON b.receipt_id = r.id WHERE r.contract_id = k.id),
    'earned', (SELECT coalesce(jsonb_agg(to_jsonb(e) ORDER BY e.earned_on, e.confirmed_at), '[]') FROM crm.earned_entries e WHERE e.contract_id = k.id),
    'audit', (SELECT coalesce(jsonb_agg(to_jsonb(a)), '[]')
                FROM (SELECT * FROM crm.finance_audit WHERE deal_id = p_deal ORDER BY id DESC LIMIT 50) a));
END;
$$;

CREATE OR REPLACE FUNCTION crm.business_health(p_year INTEGER)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_actor TEXT := crm.require_admin();
  y0 DATE := make_date(p_year, 1, 1);
  y1 DATE := make_date(p_year, 12, 31);
  v_to TEXT := coalesce((SELECT currency::TEXT FROM crm.annual_goals WHERE year = p_year),
                        (SELECT reporting_currency::TEXT FROM crm.finance_settings), 'IDR');
BEGIN
  RETURN jsonb_build_object('year', p_year, 'currency', v_to,
    'customers', (SELECT coalesce(jsonb_agg(c), '[]') FROM (
      SELECT d.company_id, coalesce(co.name, 'Unknown customer') AS name,
             crm.rollup_money(jsonb_agg(jsonb_build_object('entity', 'earned', 'id', e.id, 'deal_id', d.id, 'label', d.title,
                                                           'date', e.earned_on, 'amount', e.amount, 'currency', k.currency)), v_to) AS earned
        FROM crm.earned_entries e JOIN crm.contracts k ON k.id = e.contract_id JOIN crm.deals d ON d.id = k.deal_id
        LEFT JOIN crm.companies co ON co.id = d.company_id
       WHERE e.revenue_type = 'services' AND e.earned_on BETWEEN y0 AND y1
       GROUP BY d.company_id, co.name) c),
    'relationships', (SELECT coalesce(jsonb_agg(c), '[]') FROM (
      SELECT d.company_id, co.name, crm.paid_engagements(d.company_id) AS paid_engagements,
             jsonb_agg(jsonb_build_object('deal_id', d.id, 'title', k.title, 'signed_on', k.signed_on, 'amount', crm.contract_total(k.id),
                                          'currency', k.currency, 'repeat_of', d.repeat_of_deal_id) ORDER BY k.signed_on, k.created_at) AS contracts
        FROM crm.contracts k JOIN crm.deals d ON d.id = k.deal_id JOIN crm.companies co ON co.id = d.company_id
       GROUP BY d.company_id, co.name) c),
    'services', (SELECT coalesce(jsonb_agg(s), '[]') FROM (
      SELECT coalesce(d.service, 'unknown') AS service, a.currency, count(*) AS contracts, sum(a.total) AS fees,
             count(*) FILTER (WHERE a.contribution IS NULL) AS unknown_contracts,
             sum(a.contribution) AS contribution, sum(a.total) FILTER (WHERE a.contribution IS NOT NULL) AS known_fees
        FROM crm.contract_actuals() a JOIN crm.contracts k ON k.id = a.contract_id JOIN crm.deals d ON d.id = a.deal_id
       WHERE k.signed_on BETWEEN y0 AND y1 GROUP BY 1, 2 ORDER BY 1, 2) s),
    'aging', (SELECT coalesce(jsonb_agg(x), '[]') FROM (
      SELECT CASE WHEN i.due_on >= crm.jakarta_today() THEN 'not_due' WHEN crm.jakarta_today() - i.due_on <= 30 THEN '1_30'
                  WHEN crm.jakarta_today() - i.due_on <= 60 THEN '31_60' WHEN crm.jakarta_today() - i.due_on <= 90 THEN '61_90' ELSE 'over_90' END AS bucket,
             k.currency, sum(b.outstanding) AS amount,
             jsonb_agg(jsonb_build_object('deal_id', k.deal_id, 'label', i.number || ' · ' || k.title, 'due_on', i.due_on, 'amount', b.outstanding)) AS records
        FROM crm.invoice_balances() b JOIN crm.invoices i ON i.id = b.invoice_id JOIN crm.contracts k ON k.id = i.contract_id
       WHERE b.status = 'issued' AND b.outstanding > 0 GROUP BY 1, 2) x),
    'time_by_source', (SELECT coalesce(jsonb_agg(x), '[]') FROM (
      SELECT coalesce(d.acquisition_channel, l.acquisition_channel, 'unknown') AS source, f.name AS founder,
             sum(t.hours) FILTER (WHERE t.kind = 'sales') AS sales, sum(t.hours) FILTER (WHERE t.kind = 'coordination') AS coordination,
             sum(t.hours) FILTER (WHERE t.kind = 'delivery') AS delivery
        FROM crm.time_entries t JOIN crm.founders f ON f.id = t.founder_id
        LEFT JOIN crm.leads l ON l.id = t.lead_id LEFT JOIN crm.deals d ON d.id = coalesce(t.deal_id, l.deal_id)
       WHERE t.worked_on BETWEEN y0 AND y1 GROUP BY 1, 2 ORDER BY 1, 2) x));
END;
$$;

-- Hours, spend, cash and contribution beside the funnel. NULL means nothing was recorded,
-- which is not the same as zero.
CREATE OR REPLACE FUNCTION crm.acquisition_efficiency(p_from DATE, p_to DATE, p_group_by TEXT DEFAULT 'acquisition_channel')
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_actor TEXT := crm.require_admin(); f DATE := coalesce(p_from, '-infinity'); t DATE := coalesce(p_to, 'infinity'); v_out JSONB;
BEGIN
  WITH o AS (SELECT * FROM crm.opportunity_list(p_group_by)),
  hours AS (
    SELECT o.group_key, sum(e.hours) AS sales_hours FROM crm.time_entries e LEFT JOIN crm.leads l ON l.id = e.lead_id
      JOIN o ON o.opportunity_id = coalesce(e.deal_id, l.deal_id, e.lead_id)
     WHERE e.kind = 'sales' AND e.worked_on BETWEEN f AND t GROUP BY 1),
  spend AS (
    SELECT group_key, jsonb_object_agg(currency, s) AS expenses FROM (
      SELECT o.group_key, e.currency, sum(e.amount) s FROM crm.cost_entries e LEFT JOIN crm.leads l ON l.id = e.lead_id
        JOIN o ON o.opportunity_id = coalesce(e.deal_id, l.deal_id, e.lead_id)
       WHERE e.kind = 'acquisition' AND e.incurred_on BETWEEN f AND t GROUP BY 1, 2) x GROUP BY 1),
  cash AS (
    SELECT group_key, jsonb_object_agg(currency, s) AS cash FROM (
      SELECT o.group_key, k.currency, sum(CASE r.kind WHEN 'refund' THEN -r.amount ELSE r.amount END) s
        FROM crm.receipts r JOIN crm.contracts k ON k.id = r.contract_id JOIN o ON o.deal_id = k.deal_id
       WHERE r.settled_on BETWEEN f AND t GROUP BY 1, 2) x GROUP BY 1),
  contrib AS (
    SELECT group_key, jsonb_object_agg(currency, s) FILTER (WHERE s IS NOT NULL) AS contribution, sum(unknown) AS unknown FROM (
      SELECT o.group_key, a.currency, sum(a.contribution) s, count(*) FILTER (WHERE a.contribution IS NULL) AS unknown
        FROM crm.contract_actuals() a JOIN crm.contracts k ON k.id = a.contract_id JOIN o ON o.deal_id = a.deal_id
       WHERE k.signed_on BETWEEN f AND t GROUP BY 1, 2) x GROUP BY 1)
  SELECT coalesce(jsonb_agg(jsonb_build_object('key', g.group_key, 'sales_hours', h.sales_hours, 'acquisition_expenses', s.expenses,
                                               'cash_collected', c.cash, 'contribution', x.contribution,
                                               'contribution_unknown', coalesce(x.unknown, 0)) ORDER BY (g.group_key = 'unknown'), g.group_key), '[]')
    INTO v_out
    FROM (SELECT DISTINCT group_key FROM o) g
    LEFT JOIN hours h USING (group_key) LEFT JOIN spend s USING (group_key) LEFT JOIN cash c USING (group_key) LEFT JOIN contrib x USING (group_key)
   WHERE coalesce(h.group_key, s.group_key, c.group_key, x.group_key) IS NOT NULL;
  RETURN v_out;
END;
$$;

-- Receipts and distinct paid engagements per company, for the partner view.
CREATE OR REPLACE FUNCTION crm.partner_receipts()
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_actor TEXT := crm.require_admin();
BEGIN
  RETURN (SELECT coalesce(jsonb_object_agg(company_id, jsonb_build_object('paid_engagements', crm.paid_engagements(company_id), 'receipts', receipts, 'terms', terms)), '{}')
    FROM (SELECT p.company_id, (SELECT terms FROM crm.partner_terms t WHERE t.company_id = p.company_id) AS terms,
                 (SELECT coalesce(jsonb_object_agg(currency, s), '{}') FROM (
                    SELECT k.currency, sum(CASE r.kind WHEN 'refund' THEN -r.amount ELSE r.amount END) s
                      FROM crm.receipts r JOIN crm.contracts k ON k.id = r.contract_id JOIN crm.deals d ON d.id = k.deal_id
                     WHERE d.company_id = p.company_id GROUP BY k.currency) y) AS receipts
            FROM crm.partner_relationships p) x);
END;
$$;

-- ─────────────────────────────────────────
-- 7.7 · Founder capacity
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.save_founder(p JSONB)
RETURNS crm.founders LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.founders%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  IF nullif(p->>'id', '') IS NULL THEN
    INSERT INTO crm.founders (name) VALUES (nullif(trim(p->>'name'), '')) RETURNING * INTO r;
  ELSE
    UPDATE crm.founders SET name = coalesce(nullif(trim(p->>'name'), ''), name), active = coalesce((p->>'active')::BOOLEAN, active)
     WHERE id = (p->>'id')::UUID RETURNING * INTO r;
  END IF;
  PERFORM crm.finance_log('founder', NULL, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_capacity(p JSONB)
RETURNS crm.founder_capacity LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.founder_capacity%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  INSERT INTO crm.founder_capacity (founder_id, from_week, available_hours, sales_hours, admin_hours, other_hours)
  VALUES ((p->>'founder_id')::UUID, date_trunc('week', (p->>'from_week')::DATE)::DATE, crm.money(p, 'available_hours'),
          coalesce(crm.money(p, 'sales_hours'), 0), coalesce(crm.money(p, 'admin_hours'), 0), coalesce(crm.money(p, 'other_hours'), 0))
  ON CONFLICT (founder_id, from_week) DO UPDATE SET available_hours = EXCLUDED.available_hours, sales_hours = EXCLUDED.sales_hours,
    admin_hours = EXCLUDED.admin_hours, other_hours = EXCLUDED.other_hours, updated_at = now()
  RETURNING * INTO r;
  PERFORM crm.finance_log('capacity', NULL, r.founder_id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.save_allocation(p JSONB)
RETURNS crm.delivery_allocations LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE r crm.delivery_allocations%ROWTYPE; v_actor TEXT := crm.require_admin();
BEGIN
  IF nullif(p->>'remove', '') IS NOT NULL THEN
    DELETE FROM crm.delivery_allocations WHERE id = (p->>'remove')::UUID RETURNING * INTO r;
    PERFORM crm.finance_log('allocation_removed', r.deal_id, r.id::TEXT, to_jsonb(r));
    RETURN r;
  END IF;
  IF nullif(p->>'id', '') IS NOT NULL THEN
    UPDATE crm.delivery_allocations SET status = coalesce(p->>'status', status) WHERE id = (p->>'id')::UUID RETURNING * INTO r;
  ELSE
    INSERT INTO crm.delivery_allocations (deal_id, founder_id, contractor, status, from_week, to_week, hours_per_week,
                                          cost_amount, cost_currency, note, created_by)
    VALUES ((p->>'deal_id')::UUID, nullif(p->>'founder_id', '')::UUID, nullif(trim(p->>'contractor'), ''), coalesce(p->>'status', 'proposed'),
            date_trunc('week', (p->>'from_week')::DATE)::DATE, date_trunc('week', (p->>'to_week')::DATE)::DATE,
            crm.money(p, 'hours_per_week'), crm.money(p, 'cost_amount'), upper(nullif(p->>'cost_currency', '')), nullif(p->>'note', ''), v_actor)
    RETURNING * INTO r;
  END IF;
  IF r.status = 'confirmed' AND (SELECT stage FROM crm.deals WHERE id = r.deal_id) <> 'Won' THEN
    RAISE EXCEPTION 'only work on a won deal can be confirmed; keep it as proposed' USING ERRCODE = 'check_violation';
  END IF;
  PERFORM crm.finance_log('delivery_allocation', r.deal_id, r.id::TEXT, to_jsonb(r));
  RETURN r;
END;
$$;

-- free_hours is NULL until hours are entered for that founder and week: no invented availability.
CREATE OR REPLACE FUNCTION crm.capacity_overview(p_from DATE DEFAULT NULL, p_weeks INTEGER DEFAULT 8)
RETURNS JSONB LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_actor TEXT := crm.require_admin(); w0 DATE := date_trunc('week', coalesce(p_from, crm.jakarta_today()))::DATE;
BEGIN
  RETURN jsonb_build_object('from', w0,
    'founders', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', f.id, 'name', f.name, 'weeks', (
        SELECT jsonb_agg(jsonb_build_object('week', w.week, 'available', c.available_hours, 'sales', c.sales_hours, 'admin', c.admin_hours,
                 'other', c.other_hours, 'confirmed', a.confirmed, 'proposed', a.proposed, 'free_hours', x.free,
                 'over_confirmed', coalesce(x.free < 0, false), 'over_proposed', coalesce(x.free - a.proposed < 0, false)) ORDER BY w.week)
          FROM (SELECT w0 + 7 * n AS week FROM generate_series(0, least(greatest(p_weeks, 1), 52) - 1) n) w
          LEFT JOIN LATERAL (SELECT * FROM crm.founder_capacity fc WHERE fc.founder_id = f.id AND fc.from_week <= w.week
                              ORDER BY fc.from_week DESC LIMIT 1) c ON true
          CROSS JOIN LATERAL (SELECT coalesce(sum(d.hours_per_week) FILTER (WHERE d.status = 'confirmed'), 0) AS confirmed,
                                     coalesce(sum(d.hours_per_week) FILTER (WHERE d.status = 'proposed'), 0) AS proposed
                                FROM crm.delivery_allocations d WHERE d.founder_id = f.id AND w.week BETWEEN d.from_week AND d.to_week) a
          CROSS JOIN LATERAL (SELECT c.available_hours - c.sales_hours - c.admin_hours - c.other_hours - a.confirmed AS free) x)) ORDER BY f.name), '[]')
      FROM crm.founders f WHERE f.active),
    'allocations', (SELECT coalesce(jsonb_agg(to_jsonb(d) || jsonb_build_object('founder', f.name, 'deal', de.title, 'stage', de.stage) ORDER BY d.from_week, d.created_at), '[]')
      FROM crm.delivery_allocations d JOIN crm.deals de ON de.id = d.deal_id LEFT JOIN crm.founders f ON f.id = d.founder_id
     WHERE d.to_week >= w0),
    'funding', (SELECT coalesce(jsonb_object_agg(k.deal_id, jsonb_build_object('currency', k.currency, 'contract', crm.contract_total(k.id),
        'collected', coalesce((SELECT sum(CASE r.kind WHEN 'refund' THEN -r.amount ELSE r.amount END) FROM crm.receipts r WHERE r.contract_id = k.id), 0),
        'expected', coalesce((SELECT sum(b.outstanding) FROM crm.invoice_balances(k.id) b WHERE b.status = 'issued'), 0)
                  + coalesce((SELECT sum(m.unbilled) FROM crm.milestone_balances(k.id) m), 0))), '{}')
      FROM crm.contracts k WHERE k.deal_id IN (SELECT deal_id FROM crm.delivery_allocations)));
END;
$$;

-- ─────────────────────────────────────────
-- 7.8 · Access
-- Reading needs a signed-in admin (policy). Writing goes through the functions above. The
-- service role is revoked too, so /api/v1 cannot read these tables even by mistake.
-- ─────────────────────────────────────────
DO $$
DECLARE t TEXT; fn RECORD;
BEGIN
  FOREACH t IN ARRAY ARRAY['finance_settings', 'annual_goals', 'founders', 'deal_estimates', 'contracts', 'contract_adjustments',
                           'payment_milestones', 'invoices', 'invoice_credits', 'receipts', 'receipt_allocations', 'earned_entries',
                           'cost_entries', 'time_entries', 'money_conversions', 'planning_scenarios', 'partner_terms', 'finance_audit',
                           'founder_capacity', 'delivery_allocations'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON crm.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON crm.%I TO authenticated', t);
    EXECUTE format('DROP POLICY IF EXISTS "%s: admin read" ON crm.%I', t, t);
    EXECUTE format('CREATE POLICY "%s: admin read" ON crm.%I FOR SELECT TO authenticated USING (crm.is_admin())', t, t);
  END LOOP;
  REVOKE ALL ON SEQUENCE crm.finance_audit_id_seq FROM PUBLIC, anon, authenticated, service_role;

  FOR fn IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p
             WHERE p.pronamespace = 'crm'::regnamespace AND p.proname = ANY (ARRAY[
               'finance_log', 'save_finance_settings', 'save_annual_goal', 'save_estimate', 'lock_contract', 'contract_total',
               'invoice_balances', 'receipt_balances', 'milestone_balances', 'add_milestone', 'update_milestone', 'create_contract',
               'adjust_contract', 'create_invoice', 'update_invoice', 'credit_invoice', 'allocate_receipt', 'record_receipt',
               'refund_receipt', 'confirm_earned', 'add_cost', 'add_time', 'confirm_costs', 'record_conversion', 'save_scenario',
               'save_partner_terms', 'paid_engagements', 'rollup_money', 'finance_summary', 'contract_actuals', 'deal_finance',
               'business_health', 'acquisition_efficiency', 'partner_receipts', 'save_founder', 'save_capacity', 'save_allocation',
               'capacity_overview', 'merge_linked_records']) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', fn.sig);
    -- Internal helpers are only reached from the functions above, which run as their owner.
    IF fn.proname NOT IN ('finance_log', 'lock_contract', 'contract_total', 'invoice_balances', 'receipt_balances', 'milestone_balances',
                          'paid_engagements', 'rollup_money', 'contract_actuals') THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn.sig);
    END IF;
  END LOOP;
  GRANT EXECUTE ON FUNCTION crm.merge_linked_records(TEXT, UUID, UUID) TO service_role;
END $$;

-- PostgREST caches the schema; ask it to reload so new columns and functions are visible.
NOTIFY pgrst, 'reload schema';

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 8 · Integration with the agent service and the website
--
--   8.1 Lead identity: agent objective, named projects on one listing, merged ids
--   8.2 Website enquiries (POST /api/v1/intake/website/)
--   8.3 Two-step automated email: reserve before SMTP, finalize after
--   8.4 Capabilities and access
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────
-- 8.1 · Lead identity
-- ─────────────────────────────────────────
-- The agent service's own objective number, e.g. 'O-7'. It is a reference, not a CRM id.
ALTER TABLE crm.leads ADD COLUMN IF NOT EXISTS agent_objective_ref TEXT;
ALTER TABLE crm.leads DROP CONSTRAINT IF EXISTS leads_agent_objective_ref_check;
ALTER TABLE crm.leads ADD CONSTRAINT leads_agent_objective_ref_check CHECK (agent_objective_ref ~ '^O-[0-9]{1,9}$');

-- "Order API (phase 1)" → "order-api-phase-1". A name without Latin letters or digits keeps its own text.
CREATE OR REPLACE FUNCTION crm.project_key(p_project TEXT)
RETURNS TEXT LANGUAGE sql IMMUTABLE AS $$
  SELECT coalesce(nullif(trim(both '-' FROM regexp_replace(lower(coalesce(p_project, '')), '[^a-z0-9]+', '-', 'g')), ''),
                  lower(trim(coalesce(p_project, ''))));
$$;

DROP INDEX IF EXISTS crm.leads_source_url_dedupe_idx;
CREATE UNIQUE INDEX IF NOT EXISTS leads_source_url_project_idx
  ON crm.leads (user_id, source_url, crm.project_key(project))
  WHERE source_url IS NOT NULL AND source_external_id IS NULL;

-- The record an id stands for today, following every merge. NULL when it never existed.
CREATE OR REPLACE FUNCTION crm.resolve_lead(p_id UUID)
RETURNS UUID LANGUAGE sql STABLE AS $$
  WITH RECURSIVE chain(id, depth) AS (
    SELECT p_id, 0
    UNION ALL
    SELECT a.kept_id, c.depth + 1 FROM chain c JOIN crm.record_aliases a ON a.entity = 'lead' AND a.merged_id = c.id WHERE c.depth < 20
  )
  SELECT l.id FROM chain c JOIN crm.leads l ON l.id = c.id ORDER BY c.depth DESC LIMIT 1;
$$;

-- ─────────────────────────────────────────
-- 8.2 · Website enquiries
-- One row per submission. `id` is the receipt the website gets back; it reveals nothing.
-- The buyer's words are evidence on the lead; the email address is on the contact.
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.website_enquiries (
  id             UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  submission_id  UUID NOT NULL UNIQUE,
  payload_hash   TEXT NOT NULL,
  lead_id        UUID REFERENCES crm.leads(id) ON DELETE SET NULL,
  intent         TEXT NOT NULL CHECK (intent IN ('project', 'partner')),
  locale         TEXT NOT NULL CHECK (locale IN ('en', 'id')),
  service        TEXT CHECK (service IN ('enterprise_systems', 'applied_ai', 'data_integration', 'engineering_partnerships')),
  origin_path    TEXT,
  name           TEXT,
  organization   TEXT,                          -- as typed; no company record is created or linked from it
  budget_text    TEXT,                          -- as typed, e.g. '500–750'; never an agreed fee
  currency       TEXT CHECK (currency ~ '^[A-Z]{3}$'),
  timeline       TEXT,
  operator_check TEXT CHECK (operator_check IN ('no_owner', 'suppressed')),
  received_at    TIMESTAMPTZ NOT NULL DEFAULT now()
);
CREATE INDEX IF NOT EXISTS website_enquiries_lead_idx     ON crm.website_enquiries (lead_id);
CREATE INDEX IF NOT EXISTS website_enquiries_received_idx ON crm.website_enquiries (received_at);

-- RPC: store one validated website enquiry and its lead, or return the receipt it already has.
-- Same submission with other content → 23505. Too many new enquiries → PT429.
CREATE OR REPLACE FUNCTION crm.receive_website_enquiry(p_user UUID, p JSONB)
RETURNS TABLE (receipt_id UUID, created BOOLEAN) LANGUAGE plpgsql AS $$
#variable_conflict use_column
DECLARE
  v_submission UUID := (p->>'submission_id')::UUID;
  v_hash       TEXT := encode(sha256(convert_to((p - 'submission_id')::TEXT, 'UTF8')), 'hex');
  v_email      TEXT := lower(trim(p->>'email'));
  v_partner    BOOLEAN := p->>'intent' = 'partner';
  e            crm.website_enquiries%ROWTYPE;
  v_contact    UUID;
  v_suppressed BOOLEAN;
  v_check      TEXT;
  v_lead       UUID;
BEGIN
  PERFORM pg_advisory_xact_lock(hashtext('website:' || v_submission));
  SELECT * INTO e FROM crm.website_enquiries WHERE submission_id = v_submission;
  IF FOUND THEN
    IF e.payload_hash <> v_hash THEN
      RAISE EXCEPTION 'submission already received with different content' USING ERRCODE = 'unique_violation';
    END IF;
    RETURN QUERY SELECT e.id, false;
    RETURN;
  END IF;

  SELECT id INTO v_contact FROM crm.contacts WHERE normalized_email = v_email ORDER BY created_at LIMIT 1;
  IF v_contact IS NULL THEN
    SELECT kept_id INTO v_contact FROM crm.record_aliases WHERE entity = 'contact' AND snapshot->>'normalized_email' = v_email LIMIT 1;
  END IF;

  IF (SELECT count(*) FROM crm.website_enquiries WHERE received_at > now() - interval '10 minutes') >= 60
     OR (SELECT count(*) FROM crm.website_enquiries w JOIN crm.leads l ON l.id = w.lead_id
          WHERE l.contact_id = v_contact AND w.received_at > now() - interval '1 hour') >= 5 THEN
    RAISE EXCEPTION 'too many enquiries' USING ERRCODE = 'PT429';
  END IF;

  SELECT coalesce((SELECT do_not_contact FROM crm.contacts WHERE id = v_contact), false) INTO v_suppressed;
  v_check := CASE WHEN v_suppressed THEN 'suppressed' WHEN crm.member('adrian') IS NULL THEN 'no_owner' END;

  SELECT c.lead_id INTO v_lead FROM crm.capture_lead(p_user, 'website', jsonb_strip_nulls(jsonb_build_object(
      'title', CASE WHEN v_partner THEN 'Website partnership enquiry' ELSE 'Website project enquiry' END
               || coalesce(': ' || coalesce(p->>'organization', p->>'name'), ''),
      'source_type', 'inbound', 'source_name', 'website', 'source_external_id', v_submission,
      'acquisition_channel', 'website', 'service', p->>'service',
      'owner', CASE WHEN v_check IS NULL THEN 'adrian' ELSE 'admin' END,
      -- A partner enquiry is interest, not yet a request to buy or an agency relationship.
      'vendor_intent', CASE WHEN v_partner THEN 'unknown' ELSE 'explicit' END,
      'source_excerpt', p->>'description',
      'contact', jsonb_build_object('email', v_email, 'name', p->>'name'))),
    jsonb_build_array(jsonb_build_object('kind', CASE WHEN v_partner THEN 'conversation' ELSE 'vendor_request' END,
      'strength', 'strong', 'excerpt', p->>'description', 'note', 'Written by the visitor on the website form'))) c;

  INSERT INTO crm.website_enquiries (submission_id, payload_hash, lead_id, intent, locale, service, origin_path, name,
                                     organization, budget_text, currency, timeline, operator_check)
  VALUES (v_submission, v_hash, v_lead, p->>'intent', p->>'locale', p->>'service', p->>'origin_path', p->>'name',
          p->>'organization', p->>'budget_text', p->>'currency', p->>'timeline', v_check)
  RETURNING * INTO e;

  -- Nobody can pick this up automatically: put it in the operator's inbox instead.
  IF v_check IS NOT NULL THEN
    INSERT INTO crm.follow_ups (user_id, lead_id, action, kind, owner, due_at)
    VALUES (p_user, v_lead, CASE v_check
              WHEN 'suppressed' THEN 'Website enquiry from someone who opted out: decide whether they want contact again'
              ELSE 'Website enquiry without an owner: Adrian is not active, assign someone' END,
            'internal', 'admin', now());
  END IF;
  RETURN QUERY SELECT e.id, true;
END;
$$;

-- ─────────────────────────────────────────
-- 8.3 · Two-step automated email
-- reserved  → the CRM checked everything and the coordinator may hand it to SMTP
-- accepted  → the provider took it: one sent activity, linked follow-ups done, one event
-- failed    → it certainly did not go out; the draft stays approved
-- uncertain → nobody knows; a person decides, nothing is sent again
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.draft_send_attempts (
  id                  UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  draft_id            UUID NOT NULL REFERENCES crm.sales_drafts(id) ON DELETE CASCADE,
  revision            INTEGER NOT NULL,
  provider_account    TEXT NOT NULL,
  provider_message_id TEXT NOT NULL,
  recipients          TEXT[] NOT NULL,
  state               TEXT NOT NULL DEFAULT 'reserved' CHECK (state IN ('reserved', 'accepted', 'failed', 'uncertain')),
  detail              TEXT,
  actor               TEXT NOT NULL REFERENCES crm.team_members(key),
  initiator           TEXT,
  activity_id         UUID REFERENCES crm.activities(id) ON DELETE SET NULL,
  check_follow_up_id  UUID REFERENCES crm.follow_ups(id) ON DELETE SET NULL,
  reserved_at         TIMESTAMPTZ NOT NULL DEFAULT now(),
  checked_at          TIMESTAMPTZ NOT NULL DEFAULT now(),
  finalized_at        TIMESTAMPTZ,
  resolved_by         TEXT,
  UNIQUE (draft_id, revision, provider_message_id)
);
-- One attempt at a time per draft: an open or uncertain one blocks the next.
CREATE UNIQUE INDEX IF NOT EXISTS draft_send_attempts_open_idx
  ON crm.draft_send_attempts (draft_id) WHERE state IN ('reserved', 'uncertain');

-- Every address a revision goes to, taken from the recipient or its contact. NULL marks a missing one.
CREATE OR REPLACE FUNCTION crm.draft_addresses(p_draft UUID, p_revision INTEGER)
RETURNS TEXT[] LANGUAGE sql STABLE AS $$
  SELECT array_agg(lower(coalesce(nullif(trim(rec->>'address'), ''), c.email)) ORDER BY ord)
    FROM crm.sales_draft_revisions r
    CROSS JOIN LATERAL jsonb_array_elements(r.recipients) WITH ORDINALITY AS x(rec, ord)
    LEFT JOIN crm.contacts c ON c.id = nullif(rec->>'contact_id', '')::UUID
   WHERE r.draft_id = p_draft AND r.revision = p_revision;
$$;

-- Why an automated email may not leave right now (NULL = it may). Checked when reserving and
-- again immediately before every attempt.
CREATE OR REPLACE FUNCTION crm.send_block_reason(p_draft UUID, p_revision INTEGER)
RETURNS TEXT LANGUAGE plpgsql STABLE AS $$
DECLARE
  d       crm.sales_drafts%ROWTYPE;
  r       crm.sales_draft_revisions%ROWTYPE;
  v_to    TEXT[] := crm.draft_addresses(p_draft, p_revision);
  v_lead  UUID;
  v_people UUID[];
  why     TEXT;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft;
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = p_draft AND revision = p_revision;
  IF r.id IS NULL THEN RETURN 'revision not found'; END IF;
  IF r.channel <> 'email' THEN RETURN r.channel || ' messages are sent by hand'; END IF;
  IF d.current_revision <> p_revision THEN RETURN 'revision ' || d.current_revision || ' replaced this one'; END IF;
  IF d.status <> 'approved' OR NOT EXISTS (
       SELECT 1 FROM crm.approvals a JOIN crm.team_members m ON m.key = a.decided_by
        WHERE a.draft_id = p_draft AND a.revision = p_revision AND a.status = 'approved' AND m.kind = 'human') THEN
    RETURN 'this revision is not approved (draft is ' || d.status || ')';
  END IF;
  IF v_to IS NULL OR array_position(v_to, NULL) IS NOT NULL
     OR EXISTS (SELECT 1 FROM unnest(v_to) a WHERE a !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$') THEN
    RETURN 'a recipient has no usable email address';
  END IF;

  why := crm.draft_revision_block_reason(p_draft, p_revision);
  IF why IS NOT NULL THEN RETURN why; END IF;
  -- The address itself may belong to someone else who opted out, or to a contact merged away since.
  SELECT array_agg(DISTINCT id) INTO v_people FROM (
    SELECT id FROM crm.contacts WHERE normalized_email = ANY (v_to)
    UNION SELECT kept_id FROM crm.record_aliases WHERE entity = 'contact' AND snapshot->>'normalized_email' = ANY (v_to)
    UNION SELECT nullif(x->>'contact_id', '')::UUID FROM jsonb_array_elements(r.recipients) x) p WHERE id IS NOT NULL;
  IF EXISTS (SELECT 1 FROM unnest(v_people) c WHERE crm.contact_suppressed(c, 'email')) THEN
    RETURN 'a recipient has opted out';
  END IF;

  SELECT coalesce(d.lead_id, (SELECT lead_id FROM crm.deals WHERE id = d.deal_id)) INTO v_lead;
  IF EXISTS (SELECT 1 FROM crm.activities a
              WHERE a.direction = 'inbound' AND a.created_at > r.created_at
                -- the message this draft answers, logged by the same agent task just after drafting
                AND (r.task_ref IS NULL OR a.task_ref IS DISTINCT FROM r.task_ref)
                AND (a.deal_id = d.deal_id OR a.lead_id = v_lead OR a.contact_id = ANY (v_people))) THEN
    RETURN 'the buyer wrote after this revision was drafted; review their message first';
  END IF;
  IF EXISTS (SELECT 1 FROM crm.follow_ups WHERE draft_id = p_draft AND kind = 'outreach' AND status = 'paused') THEN
    RETURN 'outreach to this buyer is paused';
  END IF;
  RETURN NULL;
END;
$$;

-- RPC: phase=reserve. Changes nothing a report can see. Calling it again for the same message
-- repeats every check and returns the same reservation, or its final state if it has one.
CREATE OR REPLACE FUNCTION crm.reserve_draft_send(
  p_draft_id UUID, p_revision INTEGER, p_actor TEXT, p_initiator TEXT, p_provider_account TEXT, p_provider_message_id TEXT
) RETURNS crm.draft_send_attempts LANGUAGE plpgsql AS $$
DECLARE
  d   crm.sales_drafts%ROWTYPE;
  a   crm.draft_send_attempts%ROWTYPE;
  why TEXT;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'draft not found' USING ERRCODE = 'no_data_found'; END IF;
  IF p_actor <> d.owner AND NOT EXISTS (SELECT 1 FROM crm.sales_draft_revisions
       WHERE draft_id = p_draft_id AND revision = p_revision AND created_by = p_actor) THEN
    RAISE EXCEPTION '% did not write this draft and may not send it', p_actor USING ERRCODE = 'insufficient_privilege';
  END IF;
  SELECT * INTO a FROM crm.draft_send_attempts
   WHERE draft_id = p_draft_id AND revision = p_revision AND provider_message_id = p_provider_message_id;
  IF a.state <> 'reserved' THEN RETURN a; END IF;

  why := crm.send_block_reason(p_draft_id, p_revision);
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;
  IF a.id IS NOT NULL THEN
    UPDATE crm.draft_send_attempts SET checked_at = now() WHERE id = a.id RETURNING * INTO a;
    RETURN a;
  END IF;
  IF EXISTS (SELECT 1 FROM crm.draft_send_attempts WHERE draft_id = p_draft_id AND state IN ('reserved', 'uncertain')) THEN
    RAISE EXCEPTION 'another send of this draft is still open' USING ERRCODE = 'PT409';
  END IF;
  INSERT INTO crm.draft_send_attempts (draft_id, revision, provider_account, provider_message_id, recipients, actor, initiator)
  VALUES (p_draft_id, p_revision, p_provider_account, p_provider_message_id, crm.draft_addresses(p_draft_id, p_revision), p_actor, p_initiator)
  RETURNING * INTO a;
  INSERT INTO crm.audit_log (actor, initiator, entity, entity_id, action, changes)
  VALUES (p_actor, p_initiator, 'sales_draft', p_draft_id::TEXT, 'reserve_send', jsonb_build_object('revision', p_revision, 'reservation_id', a.id));
  RETURN a;
END;
$$;

-- The bookkeeping of a message that really went out, by hand or by the coordinator.
CREATE OR REPLACE FUNCTION crm.record_draft_sent(
  p_draft_id UUID, p_revision INTEGER, p_actor TEXT, p_at TIMESTAMPTZ, p_provider TEXT, p_account TEXT, p_message_id TEXT
) RETURNS UUID LANGUAGE plpgsql AS $$
DECLARE
  d          crm.sales_drafts%ROWTYPE;
  r          crm.sales_draft_revisions%ROWTYPE;
  cid        UUID;
  v_activity UUID;
BEGIN
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = p_draft_id AND revision = p_revision;
  cid := nullif(r.recipients->0->>'contact_id', '')::UUID;
  IF cid IS NULL AND r.channel = 'email' THEN
    SELECT id INTO cid FROM crm.contacts WHERE normalized_email = lower(trim(r.recipients->0->>'address')) ORDER BY created_at LIMIT 1;
  END IF;
  -- A later revision must not reach the buyer as a second copy.
  UPDATE crm.approvals SET status = 'expired', expired_reason = 'revision ' || p_revision || ' was already sent'
   WHERE draft_id = p_draft_id AND revision > p_revision AND status IN ('pending', 'approved');
  UPDATE crm.sales_drafts SET status = 'sent', sent_at = coalesce(p_at, now()), sent_revision = p_revision
   WHERE id = p_draft_id RETURNING * INTO d;

  INSERT INTO crm.activities (user_id, deal_id, lead_id, contact_id, kind, channel, direction, visibility,
                              occurred_at, subject, body, provider, provider_account, provider_message_id, actor)
  VALUES (d.user_id, d.deal_id, d.lead_id, cid,
          CASE r.channel WHEN 'whatsapp' THEN 'whatsapp' WHEN 'email' THEN 'email' ELSE 'other' END, r.channel,
          'outbound', 'delivered', d.sent_at, r.subject, r.body, p_provider, p_account, p_message_id, p_actor)
  RETURNING id INTO v_activity;

  UPDATE crm.follow_ups
     SET status = 'done', completion_evidence = 'draft ' || p_draft_id || ' revision ' || p_revision || ' sent at ' || d.sent_at
   WHERE draft_id = p_draft_id AND status IN ('open', 'paused');
  IF cid IS NOT NULL THEN UPDATE crm.contacts SET last_contacted_at = d.sent_at WHERE id = cid; END IF;

  PERFORM crm.emit('draft.sent', d.deal_id, d.lead_id, NULL,
                   jsonb_build_object('draft_id', d.id, 'revision', p_revision), NULL);
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
  VALUES (p_actor, 'sales_draft', p_draft_id::TEXT, 'confirm_sent', jsonb_build_object('revision', p_revision));
  RETURN v_activity;
END;
$$;

CREATE OR REPLACE FUNCTION crm.close_send_check(p_attempt UUID, p_evidence TEXT)
RETURNS VOID LANGUAGE sql AS $$
  UPDATE crm.follow_ups SET status = 'done', completion_evidence = p_evidence
   WHERE id = (SELECT check_follow_up_id FROM crm.draft_send_attempts WHERE id = p_attempt) AND status IN ('open', 'paused');
$$;

-- RPC: phase=finalize. Repeating the same outcome changes nothing. p_person marks a decision a
-- human made after checking the mailbox; only that can settle an uncertain attempt.
-- Suppression and approval are not checked again: a message that left is history.
CREATE OR REPLACE FUNCTION crm.finalize_draft_send(
  p_reservation UUID, p_draft_id UUID, p_revision INTEGER, p_provider_message_id TEXT, p_actor TEXT,
  p_outcome TEXT, p_at TIMESTAMPTZ, p_detail TEXT, p_person BOOLEAN DEFAULT false
) RETURNS crm.draft_send_attempts LANGUAGE plpgsql AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  a crm.draft_send_attempts%ROWTYPE;
  v_activity UUID;
  v_check UUID;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft_id FOR UPDATE;
  SELECT * INTO a FROM crm.draft_send_attempts WHERE id = p_reservation AND draft_id = p_draft_id FOR UPDATE;
  IF a.id IS NULL THEN RAISE EXCEPTION 'reservation not found' USING ERRCODE = 'no_data_found'; END IF;
  IF a.revision <> p_revision OR a.provider_message_id <> p_provider_message_id THEN
    RAISE EXCEPTION 'the reservation is for another revision or message' USING ERRCODE = 'check_violation';
  END IF;
  IF p_outcome NOT IN ('accepted', 'failed', 'uncertain') THEN
    RAISE EXCEPTION 'outcome must be accepted, failed or uncertain' USING ERRCODE = 'check_violation';
  END IF;
  IF NOT p_person AND p_actor <> a.actor THEN
    RAISE EXCEPTION 'only % may finalize this reservation', a.actor USING ERRCODE = 'insufficient_privilege';
  END IF;
  IF a.state = p_outcome THEN RETURN a; END IF;                       -- a repeated acknowledgement
  IF NOT (a.state = 'reserved' OR (a.state = 'uncertain' AND p_person)) THEN
    RAISE EXCEPTION 'this attempt is already %', a.state USING ERRCODE = 'PT409';
  END IF;

  IF p_outcome = 'accepted' AND d.status <> 'sent' THEN
    v_activity := crm.record_draft_sent(p_draft_id, p_revision, a.actor, p_at, 'smtp', a.provider_account, a.provider_message_id);
  ELSIF p_outcome = 'uncertain' THEN
    INSERT INTO crm.follow_ups (user_id, deal_id, lead_id, action, kind, owner, due_at)
    VALUES (d.user_id, d.deal_id, d.lead_id,
            'Check the Sent folder: it is unclear whether an approved email left. Then record the answer in Inbox', 'internal', 'admin', now())
    RETURNING id INTO v_check;
  END IF;
  IF p_outcome <> 'uncertain' THEN PERFORM crm.close_send_check(a.id, 'recorded as ' || p_outcome || ' by ' || p_actor); END IF;

  UPDATE crm.draft_send_attempts
     SET state = p_outcome, detail = left(p_detail, 300), activity_id = coalesce(v_activity, activity_id),
         check_follow_up_id = coalesce(v_check, check_follow_up_id), finalized_at = coalesce(p_at, now()),
         resolved_by = CASE WHEN p_person THEN p_actor END
   WHERE id = a.id RETURNING * INTO a;
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
  VALUES (p_actor, 'sales_draft', p_draft_id::TEXT, 'send_' || p_outcome,
          jsonb_build_object('revision', p_revision, 'reservation_id', a.id, 'by_person', p_person));
  RETURN a;
END;
$$;

-- ─────────────────────────────────────────
-- 8.4 · Capabilities and access
-- ─────────────────────────────────────────
-- What this database supports. The API asks here, so an app deployed before the upgrade
-- reports no capability instead of promising one. It never switches anything on.
CREATE OR REPLACE FUNCTION crm.capabilities()
RETURNS JSONB LANGUAGE sql IMMUTABLE AS $$ SELECT '{"draft_send_phases": true, "website_intake": true}'::JSONB $$;

DO $$
DECLARE t TEXT; fn RECORD;
BEGIN
  FOREACH t IN ARRAY ARRAY['website_enquiries', 'draft_send_attempts'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON crm.%I FROM PUBLIC, anon, authenticated', t);
    EXECUTE format('GRANT SELECT ON crm.%I TO authenticated', t);
    EXECUTE format('GRANT ALL ON crm.%I TO service_role', t);
    EXECUTE format('DROP POLICY IF EXISTS "%s: authenticated read" ON crm.%I', t, t);
    EXECUTE format('CREATE POLICY "%s: authenticated read" ON crm.%I FOR SELECT TO authenticated USING (true)', t, t);
  END LOOP;
  -- Signed-in users go through /api/v1, which checks who they are and what they may confirm.
  FOR fn IN SELECT p.oid::regprocedure AS sig FROM pg_proc p WHERE p.pronamespace = 'crm'::regnamespace
             AND p.proname = ANY (ARRAY['receive_website_enquiry', 'reserve_draft_send', 'finalize_draft_send', 'record_draft_sent',
                                        'close_send_check', 'confirm_draft_sent']) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated', fn.sig);
    EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', fn.sig);
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';
