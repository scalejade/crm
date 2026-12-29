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
                                      'revision', NEW.revision, 'status', NEW.status, 'decided_by', NEW.decided_by,
                                      -- What the approver wants changed, so nobody has to ask again.
                                      'comment', left(NEW.comment, 2000)),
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

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 11 · Split transport (one provider sends, another mailbox receives)
--
--   11.1 A route names its way out and its way in separately; every agent has a sender identity of its own
--   11.2 Addresses that must not be written to, whoever told us
--   11.3 What an approval and a send are bound to
--   11.4 Answers: who wrote, and to which of our emails
--   11.5 Delivery reports from the sending provider
--   11.6 Readiness and what people read
--   11.7 Access
--
-- A route with an SMTP host is a split route: the agent service has to state, for every single send,
-- through which server, under which name and with which reply address the email leaves, and that has to
-- be what the approver saw. A route without one keeps the rules of Part 10. Nothing here is configured,
-- marked as checked or switched on. Functions repeated from Part 9 and 10 replace the earlier version.
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────
-- 11.1 · The two sides of a route
-- ─────────────────────────────────────────
ALTER TABLE crm.outreach_routes ADD COLUMN IF NOT EXISTS smtp_host        TEXT;                                -- the server that sends
ALTER TABLE crm.outreach_routes ADD COLUMN IF NOT EXISTS sender_domain    TEXT;                                -- the domain verified with that provider
ALTER TABLE crm.outreach_routes ADD COLUMN IF NOT EXISTS inbound_provider TEXT;                                -- who runs the mailbox that receives
-- dedicated: a mailbox for this route alone. shared: the mailbox ordinary mail arrives in, by explicit choice.
ALTER TABLE crm.outreach_routes ADD COLUMN IF NOT EXISTS inbox_mode       TEXT NOT NULL DEFAULT 'dedicated';
ALTER TABLE crm.outreach_routes DROP CONSTRAINT IF EXISTS outreach_routes_inbox_mode;
ALTER TABLE crm.outreach_routes ADD CONSTRAINT outreach_routes_inbox_mode CHECK (inbox_mode IN ('dedicated', 'shared'));
ALTER TABLE crm.outreach_routes DROP CONSTRAINT IF EXISTS outreach_routes_smtp_host;
ALTER TABLE crm.outreach_routes ADD CONSTRAINT outreach_routes_smtp_host CHECK (smtp_host ~ '^[a-z0-9.-]+\.[a-z0-9-]+$');
-- The label can say anything; the server is what sends.
ALTER TABLE crm.outreach_routes DROP CONSTRAINT IF EXISTS outreach_routes_no_hostinger_smtp;
ALTER TABLE crm.outreach_routes ADD CONSTRAINT outreach_routes_no_hostinger_smtp
  CHECK (purpose <> 'prospecting' OR coalesce(smtp_host, '') !~ '(hostinger|titan\.email)');
ALTER TABLE crm.outreach_routes DROP CONSTRAINT IF EXISTS outreach_routes_provider_host;
ALTER TABLE crm.outreach_routes ADD CONSTRAINT outreach_routes_provider_host
  CHECK (smtp_host IS NULL OR (provider IS NOT NULL AND (provider ~* 'bulko') = (smtp_host ~ '(^|\.)bulko\.io$')));
ALTER TABLE crm.outreach_routes DROP CONSTRAINT IF EXISTS outreach_routes_shared;
ALTER TABLE crm.outreach_routes ADD CONSTRAINT outreach_routes_shared
  CHECK (inbox_mode = 'dedicated' OR (smtp_host IS NOT NULL AND inbound_provider IS NOT NULL AND sender_domain IS NOT NULL AND mailbox IS NOT NULL));

-- The name and signature a buyer sees: those of the agent that writes, who says that it is an AI.
ALTER TABLE crm.outreach_senders ADD COLUMN IF NOT EXISTS display_name TEXT;
ALTER TABLE crm.outreach_senders ADD COLUMN IF NOT EXISTS signature    TEXT;
-- One row per agent. An identity is no permission: it starts switched off, and only an agent that may write
-- cold emails can be switched on.
ALTER TABLE crm.outreach_senders ADD COLUMN IF NOT EXISTS enabled      BOOLEAN NOT NULL DEFAULT true;
-- Addresses of the sending domain that no agent may use, such as the founder's and the general one.
ALTER TABLE crm.outreach_routes ADD COLUMN IF NOT EXISTS reserved_addresses TEXT[] NOT NULL DEFAULT '{}';
ALTER TABLE crm.outreach_senders DROP CONSTRAINT IF EXISTS outreach_senders_identity;
ALTER TABLE crm.outreach_senders ADD CONSTRAINT outreach_senders_identity
  CHECK (coalesce(display_name, 'x') ~ '^[^"<>@,;:\\[:cntrl:]]{1,80}$' AND length(coalesce(signature, '')) <= 400);

ALTER TABLE crm.outreach_checks DROP CONSTRAINT IF EXISTS outreach_checks_key_check;
ALTER TABLE crm.outreach_checks ADD CONSTRAINT outreach_checks_key_check
  CHECK (key IN ('provider_terms', 'sender_identity', 'spf', 'dkim', 'dmarc', 'auth_received', 'reply_test', 'bounce_test', 'optout_test', 'lark_approval',
                 'receiving_terms', 'direct_reply'));
-- Evidence about one sender address (sender_identity, direct_reply) names it. The rest is about the route.
ALTER TABLE crm.outreach_checks ADD COLUMN IF NOT EXISTS sender TEXT;

-- What the agent service is set up with, and whether the sending login works.
ALTER TABLE crm.outreach_health ADD COLUMN IF NOT EXISTS outbound_ok_at      TIMESTAMPTZ;
ALTER TABLE crm.outreach_health ADD COLUMN IF NOT EXISTS outbound_error_at   TIMESTAMPTZ;
ALTER TABLE crm.outreach_health ADD COLUMN IF NOT EXISTS outbound_error_code TEXT;
ALTER TABLE crm.outreach_health ADD COLUMN IF NOT EXISTS setup               JSONB;

ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS from_name TEXT;
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS send_via  TEXT;
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS route_version INTEGER;
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS transport     JSONB;
-- `state` is what our side knows: the relay accepted it or not. `delivery` is what the provider reported
-- about the server of the recipient. Neither says that anybody saw the email.
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS delivery      TEXT;
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS delivery_at   TIMESTAMPTZ;
ALTER TABLE crm.draft_send_attempts ADD COLUMN IF NOT EXISTS delivery_code TEXT;
ALTER TABLE crm.draft_send_attempts DROP CONSTRAINT IF EXISTS draft_send_attempts_delivery;
ALTER TABLE crm.draft_send_attempts ADD CONSTRAINT draft_send_attempts_delivery
  CHECK (delivery IN ('delayed', 'blocked', 'expired', 'delivered', 'suppressed', 'bounced', 'complained'));
CREATE INDEX IF NOT EXISTS draft_send_attempts_message_idx ON crm.draft_send_attempts (provider_message_id);

-- Which settings of the agent service differ from the route (NULL = none). p: smtp_host, mailbox, inbox_mode
-- and, for one sender, address, from_name, reply_to.
CREATE OR REPLACE FUNCTION crm.outreach_mismatch(p_route TEXT, p JSONB, p_owner TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT nullif(concat_ws(', ',
      CASE WHEN r.smtp_host IS DISTINCT FROM lower(p->>'smtp_host') THEN 'sending server' END,
      CASE WHEN r.mailbox IS DISTINCT FROM lower(p->>'mailbox') THEN 'mailbox' END,
      CASE WHEN r.inbox_mode IS DISTINCT FROM p->>'inbox_mode' THEN 'shared or dedicated inbox' END,
      CASE WHEN s.address IS DISTINCT FROM lower(p->>'address') THEN 'sender address' END,
      CASE WHEN s.display_name IS DISTINCT FROM p->>'from_name' THEN 'sender name' END,
      CASE WHEN s.reply_to IS DISTINCT FROM lower(p->>'reply_to') THEN 'reply address' END), '')
    FROM crm.outreach_routes r LEFT JOIN crm.outreach_senders s ON s.route_key = r.key AND s.owner = p_owner WHERE r.key = p_route;
$$;

-- Why this agent sends no cold email, whatever its settings say (NULL = it may). The same rule as in 9.4 and
-- in the agent service: only Raka writes to people who don't know us.
CREATE OR REPLACE FUNCTION crm.outreach_sender_refused(p_owner TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_owner AND kind = 'agent' AND active) THEN 'not an active agent'
              WHEN p_owner = 'adrian' THEN 'answers interested buyers from the ordinary address and writes no cold emails'
              WHEN p_owner <> 'raka' THEN 'has no permission to write cold emails' END;
$$;

-- What is wrong with one sender of this route (NULL = nothing).
CREATE OR REPLACE FUNCTION crm.outreach_sender_problem(r crm.outreach_routes, s crm.outreach_senders)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE
    WHEN r.purpose <> 'prospecting' THEN NULL
    WHEN r.inbox_mode = 'shared' AND s.reply_to IS DISTINCT FROM r.mailbox THEN 'with a shared inbox every reply address is that mailbox'
    WHEN r.smtp_host IS NOT NULL AND s.address = r.mailbox THEN 'the sender address and the receiving mailbox have to differ'
    WHEN s.address = ANY (r.reserved_addresses) THEN s.address || ' is reserved; no agent sends from it'
    WHEN split_part(s.address, '@', 2) <> r.sender_domain THEN 'a sender address is outside the verified sending domain'
    WHEN s.enabled AND crm.outreach_sender_refused(s.owner) IS NOT NULL THEN s.owner || ' cannot be switched on: ' || crm.outreach_sender_refused(s.owner)
    WHEN r.smtp_host IS NULL THEN NULL
    WHEN s.display_name IS NULL OR s.signature IS NULL THEN 'every sender needs the name and the signature the recipient sees'
    -- Nobody writes under the name of somebody else, and nobody passes for a person.
    WHEN m.kind IS DISTINCT FROM 'agent' THEN 'a sender belongs to one of the agents'
    WHEN lower(split_part(s.display_name, ' ', 1)) <> n.first THEN 'an agent writes under its own name, not as ' || s.display_name
    WHEN lower(s.signature) !~ ('\m' || n.first || '\M') THEN 'the signature does not carry the name of the agent'
    WHEN s.signature !~ '\mAI\M' THEN 'the signature has to say that this is an AI, for example “AI business development representative”'
  END FROM (SELECT 1) one LEFT JOIN crm.team_members m ON m.key = s.owner
    CROSS JOIN LATERAL (SELECT lower(split_part(trim(m.display_name), ' ', 1)) AS first) n;
$$;

-- An approval was for one address, name and signature. Pending and unused ones have to be asked for again.
CREATE OR REPLACE FUNCTION crm.outreach_withdraw(p_route TEXT, p_owner TEXT, p_reason TEXT)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  WITH gone AS (UPDATE crm.approvals SET status = 'expired', expired_reason = p_reason
                 WHERE send_route = p_route AND status IN ('pending', 'approved')
                   AND draft_id IN (SELECT id FROM crm.sales_drafts WHERE status IN ('pending_approval', 'approved') AND owner = coalesce(p_owner, owner)) RETURNING draft_id)
  UPDATE crm.sales_drafts SET status = 'draft' WHERE id IN (SELECT draft_id FROM gone) AND status IN ('pending_approval', 'approved');
$$;

-- Adds or changes the identity of one agent: { owner, address, reply_to, display_name, signature, enabled }.
-- What is left out stays. A new one starts switched off. The route keeps its version and evidence, because a
-- new address has no evidence of its own yet, and that alone stops it.
CREATE OR REPLACE FUNCTION crm.save_outreach_sender(p JSONB, p_actor TEXT)
RETURNS crm.outreach_senders LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  r crm.outreach_routes%ROWTYPE;
  b crm.outreach_senders%ROWTYPE;
  n crm.outreach_senders%ROWTYPE;
  why TEXT;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  SELECT * INTO r FROM crm.outreach_routes WHERE key = coalesce(p->>'route_key', 'outreach') AND purpose = 'prospecting' FOR UPDATE;
  IF r.key IS NULL THEN RAISE EXCEPTION 'outreach route not found' USING ERRCODE = 'no_data_found'; END IF;
  IF NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p->>'owner' AND kind = 'agent') THEN RAISE EXCEPTION 'a sender belongs to one of the agents' USING ERRCODE = 'check_violation'; END IF;
  SELECT * INTO b FROM crm.outreach_senders WHERE route_key = r.key AND owner = p->>'owner';
  n := b;
  n.route_key := r.key; n.owner := p->>'owner';
  IF p ? 'address' THEN n.address := lower(trim(p->>'address')); END IF;
  IF p ? 'reply_to' THEN n.reply_to := nullif(lower(trim(p->>'reply_to')), ''); END IF;
  n.reply_to := coalesce(CASE WHEN r.inbox_mode = 'shared' AND NOT p ? 'reply_to' THEN r.mailbox END, n.reply_to, r.mailbox, n.address);
  IF p ? 'display_name' THEN n.display_name := nullif(trim(p->>'display_name'), ''); END IF;
  IF p ? 'signature' THEN n.signature := nullif(trim(replace(p->>'signature', E'\r', '')), ''); END IF;
  n.enabled := coalesce((p->>'enabled')::BOOLEAN, b.enabled, false);
  why := CASE WHEN nullif(n.address, '') IS NULL THEN 'enter the sender address'
              WHEN EXISTS (SELECT 1 FROM crm.outreach_senders x WHERE x.address = n.address AND (x.route_key, x.owner) <> (n.route_key, n.owner)) THEN n.address || ' already belongs to another sender'
              ELSE crm.outreach_sender_problem(r, n) END;
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot save this sender: %', why USING ERRCODE = 'check_violation'; END IF;
  IF b.address IS NULL THEN INSERT INTO crm.outreach_senders SELECT n.*;
  ELSE
    UPDATE crm.outreach_senders SET address = n.address, reply_to = n.reply_to, display_name = n.display_name, signature = n.signature, enabled = n.enabled WHERE address = b.address;
    IF (b.address, b.reply_to, b.display_name, b.signature) IS DISTINCT FROM (n.address, n.reply_to, n.display_name, n.signature) OR (b.enabled AND NOT n.enabled) THEN
      PERFORM crm.outreach_withdraw(r.key, n.owner, CASE WHEN n.enabled THEN 'the sender changed' ELSE 'the sender was switched off' END);
    END IF;
  END IF;
  PERFORM crm.outreach_log(p_actor, r.key, 'save_sender', jsonb_build_object('before', CASE WHEN b.address IS NOT NULL THEN to_jsonb(b) END, 'after', to_jsonb(n)));
  RETURN n;
END;
$$;

-- Repeats 10.5 with the two sides and the visible names. Any change of them is a new version of the route.
-- `senders` replaces the whole list; one identity at a time is save_outreach_sender.
CREATE OR REPLACE FUNCTION crm.save_outreach_route(p JSONB, p_actor TEXT)
RETURNS crm.outreach_routes LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  b crm.outreach_routes%ROWTYPE;
  n crm.outreach_routes%ROWTYPE;
  r crm.outreach_routes%ROWTYPE;
  v_before JSONB;
  v_after JSONB;
  v_moved BOOLEAN;
  v_ordinary TEXT;
  why TEXT;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  SELECT * INTO b FROM crm.outreach_routes WHERE key = p->>'key' FOR UPDATE;
  IF b.key IS NULL THEN RAISE EXCEPTION 'route not found' USING ERRCODE = 'no_data_found'; END IF;
  SELECT coalesce(jsonb_agg(to_jsonb(s) - 'route_key' ORDER BY address), '[]') INTO v_before FROM crm.outreach_senders s WHERE route_key = b.key;
  IF jsonb_typeof(p->'senders') = 'array' THEN
    DELETE FROM crm.outreach_senders WHERE route_key = b.key;
    INSERT INTO crm.outreach_senders (address, route_key, owner, reply_to, display_name, signature, enabled)
    SELECT lower(trim(x->>'address')), b.key, x->>'owner', lower(trim(coalesce(nullif(x->>'reply_to', ''), x->>'address'))), nullif(trim(x->>'display_name'), ''), nullif(trim(x->>'signature'), ''),
           coalesce((x->>'enabled')::BOOLEAN, true)
      FROM jsonb_array_elements(p->'senders') x;
  END IF;
  n := b;
  IF p ? 'provider' THEN n.provider := nullif(trim(p->>'provider'), ''); END IF;
  IF p ? 'mailbox' THEN n.mailbox := nullif(lower(trim(p->>'mailbox')), ''); END IF;
  IF p ? 'smtp_host' THEN n.smtp_host := nullif(lower(trim(p->>'smtp_host')), ''); END IF;
  IF p ? 'sender_domain' THEN n.sender_domain := nullif(lower(trim(p->>'sender_domain')), ''); END IF;
  IF p ? 'inbound_provider' THEN n.inbound_provider := nullif(trim(p->>'inbound_provider'), ''); END IF;
  IF p ? 'inbox_mode' THEN n.inbox_mode := coalesce(nullif(p->>'inbox_mode', ''), 'dedicated'); END IF;
  IF jsonb_typeof(p->'reserved_addresses') = 'array' THEN n.reserved_addresses := ARRAY(SELECT lower(trim(x)) FROM jsonb_array_elements_text(p->'reserved_addresses') x WHERE trim(x) <> ''); END IF;
  IF n.inbox_mode = 'shared' AND jsonb_typeof(p->'senders') IS DISTINCT FROM 'array' THEN
    -- The identities move along with the domain and the mailbox. All of it needs new evidence anyway.
    UPDATE crm.outreach_senders SET reply_to = coalesce(n.mailbox, reply_to), address = CASE WHEN split_part(address, '@', 2) = b.sender_domain THEN split_part(address, '@', 1) || '@' || coalesce(n.sender_domain, b.sender_domain) ELSE address END
     WHERE route_key = b.key;
  END IF;
  SELECT coalesce(jsonb_agg(to_jsonb(s) - 'route_key' ORDER BY address), '[]') INTO v_after FROM crm.outreach_senders s WHERE route_key = b.key;
  IF n.purpose = 'prospecting' THEN
    SELECT mailbox INTO v_ordinary FROM crm.outreach_routes WHERE key = 'correspondence';
    why := CASE
      WHEN coalesce(n.provider, '') ~* 'hostinger' OR coalesce(n.smtp_host, '') ~ '(hostinger|titan\.email)' THEN 'Hostinger may receive answers, but it never sends unsolicited email'
      WHEN n.smtp_host IS NOT NULL AND n.provider IS NULL THEN 'enter the provider that runs the sending server'
      WHEN n.smtp_host IS NOT NULL AND (n.provider ~* 'bulko') <> (n.smtp_host ~ '(^|\.)bulko\.io$') THEN 'the sending server does not belong to this provider'
      WHEN n.inbox_mode = 'shared' AND (n.smtp_host IS NULL OR n.inbound_provider IS NULL OR n.sender_domain IS NULL OR n.mailbox IS NULL) THEN 'a shared inbox needs the sending server, the sending domain, the receiving provider and the mailbox'
      WHEN n.inbox_mode = 'shared' AND v_ordinary IS NOT NULL AND v_ordinary <> n.mailbox THEN 'the shared inbox is not the mailbox of ordinary correspondence'
      WHEN n.inbox_mode = 'dedicated' AND v_ordinary = n.mailbox THEN 'this is the mailbox of ordinary correspondence; choose the shared inbox if you mean that'
      ELSE (SELECT min(crm.outreach_sender_problem(n, s)) FROM crm.outreach_senders s WHERE s.route_key = b.key)
    END;
    IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot save this route: %', why USING ERRCODE = 'check_violation'; END IF;
  END IF;
  v_moved := v_before <> v_after OR (n.provider, n.mailbox, n.smtp_host, n.sender_domain, n.inbound_provider, n.inbox_mode)
             IS DISTINCT FROM (b.provider, b.mailbox, b.smtp_host, b.sender_domain, b.inbound_provider, b.inbox_mode);
  UPDATE crm.outreach_routes SET
    provider = n.provider, mailbox = n.mailbox, smtp_host = n.smtp_host, sender_domain = n.sender_domain, inbound_provider = n.inbound_provider, inbox_mode = n.inbox_mode, reserved_addresses = n.reserved_addresses,
    test_recipients = CASE WHEN jsonb_typeof(p->'test_recipients') = 'array' THEN ARRAY(SELECT lower(trim(x)) FROM jsonb_array_elements_text(p->'test_recipients') x) ELSE test_recipients END,
    daily_limit = coalesce((p->>'daily_limit')::INTEGER, daily_limit), min_gap_minutes = coalesce((p->>'min_gap_minutes')::INTEGER, min_gap_minutes),
    approval_days = coalesce((p->>'approval_days')::INTEGER, approval_days),
    version = version + v_moved::INTEGER, mode = CASE WHEN v_moved AND purpose = 'prospecting' THEN 'off' ELSE mode END,
    launched_by = CASE WHEN v_moved THEN NULL ELSE launched_by END, launched_at = CASE WHEN v_moved THEN NULL ELSE launched_at END,
    updated_by = p_actor, updated_at = now()
   WHERE key = b.key RETURNING * INTO r;
  IF v_moved THEN PERFORM crm.outreach_withdraw(b.key, NULL, 'the sending route changed'); END IF;
  PERFORM crm.outreach_log(p_actor, b.key, 'save_route', jsonb_build_object('before', to_jsonb(b), 'after', to_jsonb(r), 'senders', v_after, 'approvals_withdrawn', v_moved));
  RETURN r;
END;
$$;

-- Repeats 10.5: evidence about one sender address has to name it.
CREATE OR REPLACE FUNCTION crm.record_outreach_check(p JSONB, p_actor TEXT)
RETURNS crm.outreach_checks LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE c crm.outreach_checks%ROWTYPE; r crm.outreach_routes%ROWTYPE; v_at TIMESTAMPTZ := coalesce((p->>'checked_at')::TIMESTAMPTZ, crm.cold_now()); v_sender TEXT := nullif(lower(trim(p->>'sender')), '');
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  SELECT * INTO r FROM crm.outreach_routes WHERE key = p->>'route_key';
  IF r.key IS NULL THEN RAISE EXCEPTION 'route not found' USING ERRCODE = 'no_data_found'; END IF;
  IF v_at > crm.cold_now() + interval '1 day' THEN RAISE EXCEPTION 'the check is dated in the future' USING ERRCODE = 'check_violation'; END IF;
  IF p->>'key' = 'provider_terms' AND p->>'status' = 'pass' AND (p->>'basis' <> 'document' OR p->>'source_url' IS NULL) THEN
    RAISE EXCEPTION 'provider terms need the written answer or the page that states them' USING ERRCODE = 'check_violation';
  END IF;
  IF r.smtp_host IS NULL OR p->>'key' NOT IN ('sender_identity', 'direct_reply') THEN v_sender := NULL;
  ELSIF NOT EXISTS (SELECT 1 FROM crm.outreach_senders WHERE route_key = r.key AND address = v_sender) THEN
    RAISE EXCEPTION 'say which sender address of this route the evidence is about' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO crm.outreach_checks (route_key, route_version, key, sender, status, basis, evidence, source_url, checked_at, expires_at, recorded_by)
  VALUES (r.key, r.version, p->>'key', v_sender, p->>'status', p->>'basis', p->>'evidence', nullif(p->>'source_url', ''), v_at,
          least(coalesce((p->>'expires_at')::TIMESTAMPTZ, v_at + interval '90 days'), v_at + interval '180 days'), p_actor) RETURNING * INTO c;
  PERFORM crm.outreach_log(p_actor, c.route_key, 'check', jsonb_build_object('key', c.key, 'sender', c.sender, 'status', c.status, 'basis', c.basis));
  RETURN c;
END;
$$;

-- As 10.3 for the evidence about one sender.
CREATE OR REPLACE FUNCTION crm.outreach_sender_check(p_route TEXT, p_key TEXT, p_sender TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE
    WHEN c.id IS NULL THEN 'nobody has checked this'
    WHEN c.route_version <> r.version THEN 'checked before the provider, mailbox or domain changed'
    WHEN c.status = 'fail' THEN 'the last check failed'
    WHEN c.basis = 'simulated' THEN 'only simulated so far'
    WHEN c.expires_at <= crm.cold_now() THEN 'the evidence expired on ' || c.expires_at::DATE
  END
  FROM crm.outreach_routes r
  LEFT JOIN LATERAL (SELECT * FROM crm.outreach_checks x WHERE x.route_key = r.key AND x.key = p_key AND x.sender = p_sender ORDER BY x.checked_at DESC, x.created_at DESC LIMIT 1) c ON true
  WHERE r.key = p_route;
$$;

-- The setup the agent service reported for one agent, as outreach_mismatch wants it.
CREATE OR REPLACE FUNCTION crm.outreach_reported(p_route TEXT, p_owner TEXT)
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT h.setup || coalesce((SELECT x FROM jsonb_array_elements(h.setup->'senders') x WHERE x->>'owner' = p_owner LIMIT 1), '{}') FROM crm.outreach_health h WHERE h.route_key = p_route;
$$;

-- Every agent with its identity on this route, what that identity may do and what it still lacks. No address:
-- none is entered yet.
CREATE OR REPLACE FUNCTION crm.outreach_sender_status(p_route TEXT)
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT coalesce(jsonb_agg(coalesce(to_jsonb(s), '{}') || jsonb_build_object('owner', m.key, 'name', m.display_name, 'refused', crm.outreach_sender_refused(m.key),
      'differs', CASE WHEN r.smtp_host IS NULL OR s.address IS NULL THEN NULL WHEN x.setup IS NULL THEN 'the agent service has not said how it is set up' ELSE 'the agent service has another ' || crm.outreach_mismatch(r.key, x.setup, s.owner) END,
      'checks', CASE WHEN r.smtp_host IS NOT NULL AND s.address IS NOT NULL THEN jsonb_build_object('sender_identity', crm.outreach_sender_check(r.key, 'sender_identity', s.address), 'direct_reply', crm.outreach_sender_check(r.key, 'direct_reply', s.address)) END,
      'sent', (SELECT count(*) FROM crm.draft_send_attempts a WHERE a.route_key = r.key AND a.state = 'accepted' AND lower(a.provider_account) = s.address)) ORDER BY coalesce(s.enabled, false) DESC, m.display_name), '[]')
    FROM crm.outreach_routes r JOIN crm.team_members m ON m.kind = 'agent' LEFT JOIN crm.outreach_senders s ON s.route_key = r.key AND s.owner = m.key
    CROSS JOIN LATERAL (SELECT crm.outreach_reported(r.key, m.key) AS setup) x WHERE r.key = p_route AND (m.active OR s.address IS NOT NULL);
$$;

-- ─────────────────────────────────────────
-- 11.2 · Addresses that must not be written to
-- By address, because a provider knows no contacts, and a contact can be created or merged later.
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.outreach_suppressions (
  address     TEXT PRIMARY KEY CHECK (address = lower(address)),
  -- unsubscribed and complaint: the person. hard_bounce and provider_suppressed: the address.
  reason      TEXT NOT NULL CHECK (reason IN ('hard_bounce', 'provider_suppressed', 'unsubscribed', 'complaint')),
  source      TEXT NOT NULL,
  occurred_at TIMESTAMPTZ NOT NULL,
  created_at  TIMESTAMPTZ NOT NULL DEFAULT now()
);

-- Adds, and only ever gets stricter. Nothing in this schema removes a row.
CREATE OR REPLACE FUNCTION crm.outreach_suppress(p_address TEXT, p_reason TEXT, p_source TEXT, p_at TIMESTAMPTZ)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  INSERT INTO crm.outreach_suppressions AS s (address, reason, source, occurred_at)
  SELECT lower(trim(p_address)), p_reason, p_source, coalesce(p_at, crm.cold_now()) WHERE nullif(trim(p_address), '') IS NOT NULL
  ON CONFLICT (address) DO UPDATE SET reason = EXCLUDED.reason, source = EXCLUDED.source, occurred_at = EXCLUDED.occurred_at
   WHERE array_position(ARRAY['hard_bounce', 'provider_suppressed', 'unsubscribed', 'complaint'], EXCLUDED.reason)
       > array_position(ARRAY['hard_bounce', 'provider_suppressed', 'unsubscribed', 'complaint'], s.reason);
$$;

-- A contact entered later with such an address starts out the same way.
CREATE OR REPLACE FUNCTION crm.outreach_known_stop()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE s crm.outreach_suppressions%ROWTYPE;
BEGIN
  SELECT * INTO s FROM crm.outreach_suppressions WHERE address = lower(trim(NEW.email));
  IF s.address IS NULL THEN RETURN NEW; END IF;
  IF s.reason IN ('unsubscribed', 'complaint') THEN
    NEW.do_not_contact := true; NEW.dnc_scope := 'all'; NEW.dnc_reason := coalesce(NEW.dnc_reason, 'this address asked us to stop: ' || s.reason); NEW.dnc_at := coalesce(NEW.dnc_at, s.occurred_at);
  ELSE
    NEW.email_verified := false;
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS contacts_known_stop ON crm.contacts;
CREATE TRIGGER contacts_known_stop BEFORE INSERT OR UPDATE OF email ON crm.contacts
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_known_stop();

-- Stops everything towards an address: every thread of that person, whatever message was named, and for an
-- opt-out or a complaint the person on every channel. Repeating it changes nothing.
CREATE OR REPLACE FUNCTION crm.outreach_stop_address(p_address TEXT, p_reason TEXT, p_source TEXT, p_at TIMESTAMPTZ, p_ref TEXT, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_address TEXT := lower(trim(p_address));
  v_people UUID[] := coalesce(crm.cold_people(NULL, p_address), '{}');
  v_first UUID;
  t RECORD;
BEGIN
  PERFORM crm.outreach_suppress(v_address, p_reason, p_source, p_at);
  FOR t IN SELECT x.id, x.status FROM crm.cold_threads x
            WHERE crm.current_record('contact', x.contact_id) = ANY (v_people) OR x.address = v_address
               OR EXISTS (SELECT 1 FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id WHERE d.cold_thread_id = x.id AND v_address = ANY (a.recipients))
            ORDER BY x.created_at DESC LOOP
    IF v_first IS NULL THEN
      v_first := t.id;                                     -- counted once, on the newest thread
      INSERT INTO crm.cold_mail_events (thread_id, kind, provider_message_id, occurred_at, recorded_by)
      SELECT t.id, k, p_ref, coalesce(p_at, crm.cold_now()), p_actor
        FROM (SELECT CASE p_reason WHEN 'unsubscribed' THEN 'opt_out' WHEN 'complaint' THEN 'complaint' ELSE 'bounce' END AS k) y
       WHERE NOT EXISTS (SELECT 1 FROM crm.cold_mail_events e WHERE e.thread_id = t.id AND e.kind = y.k)
      ON CONFLICT DO NOTHING;
    END IF;
    CONTINUE WHEN t.status NOT IN ('proposed', 'active', 'paused');
    PERFORM crm.cold_set_status(t.id, 'stopped', CASE p_reason WHEN 'unsubscribed' THEN 'opt_out' ELSE p_reason END,
      CASE p_reason WHEN 'unsubscribed' THEN 'the recipient unsubscribed' WHEN 'complaint' THEN 'the recipient reported the email as spam'
                    WHEN 'hard_bounce' THEN 'the address does not accept mail' ELSE 'the sending provider refuses this address' END, p_actor);
  END LOOP;
  IF p_reason IN ('unsubscribed', 'complaint') THEN
    UPDATE crm.contacts SET do_not_contact = true, dnc_scope = 'all', dnc_reason = CASE p_reason WHEN 'complaint' THEN 'spam complaint' ELSE 'unsubscribed by email' END, dnc_at = now()
     WHERE id = ANY (v_people) AND NOT (do_not_contact AND coalesce(dnc_scope, 'all') = 'all');
  ELSE
    UPDATE crm.contacts SET email_verified = false WHERE id = ANY (v_people) AND normalized_email = v_address AND email_verified;
  END IF;
  RETURN jsonb_build_object('thread_id', v_first, 'contact_id', v_people[1]);
END;
$$;

-- Repeats 10.3, plus the addresses above.
CREATE OR REPLACE FUNCTION crm.outreach_contact_problem(p_contact UUID, p_country TEXT)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  m crm.outreach_markets%ROWTYPE;
  s crm.outreach_contacts%ROWTYPE;
  v_id UUID := crm.current_record('contact', p_contact);
  v_email TEXT := (SELECT normalized_email FROM crm.contacts WHERE id = v_id);
  v_stop TEXT := (SELECT reason FROM crm.outreach_suppressions WHERE address = v_email);
BEGIN
  IF v_stop IS NOT NULL THEN RETURN CASE v_stop WHEN 'hard_bounce' THEN 'this address does not accept mail' WHEN 'provider_suppressed' THEN 'the sending provider refuses this address' ELSE 'this address asked us to stop' END; END IF;
  SELECT * INTO m FROM crm.outreach_markets WHERE country = p_country;
  IF m.country IS NULL OR m.status = 'unreviewed' THEN RETURN 'nobody has reviewed the email rules of ' || coalesce(p_country, 'an unknown country'); END IF;
  IF m.status = 'blocked' THEN RETURN 'outreach to ' || p_country || ' is blocked: ' || m.conditions; END IF;
  IF m.expires_at <= crm.cold_now() THEN RETURN 'the review of the email rules of ' || p_country || ' expired on ' || m.expires_at::DATE; END IF;
  SELECT * INTO s FROM crm.outreach_contacts WHERE contact_id = v_id OR (address = v_email) ORDER BY (contact_id = v_id) DESC LIMIT 1;
  IF s.contact_id IS NULL OR s.address <> v_email THEN RETURN 'the source of this email address is not recorded'; END IF;
  IF s.verified_at < crm.cold_now() - interval '180 days' THEN RETURN 'the email address was last verified on ' || s.verified_at::DATE; END IF;
  IF m.requires_permission AND s.basis <> 'permission' THEN RETURN p_country || ' needs recorded permission, and this person has given none'; END IF;
  IF s.basis = 'published_business' AND crm.outreach_freemail(v_email) THEN RETURN 'this is a personal mailbox, not a business address'; END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION crm.outreach_freemail(p_address TEXT)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE AS $$
  SELECT split_part(lower(p_address), '@', 2) ~ '^(gmail|googlemail|yahoo|ymail|hotmail|outlook|live|icloud|me|proton|protonmail|aol)\.';
$$;

-- Repeats 10.6. A person pressing send no longer reaches an address the CRM does not know: that was a way
-- to write to a stranger without a review. Colleagues with a CRM login are no strangers.
CREATE OR REPLACE FUNCTION crm.mailer_block_reason(p_recipients JSONB, p_scheduled BOOLEAN DEFAULT true)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE rec JSONB; p UUID[]; n INTEGER := 0; v_to TEXT;
BEGIN
  FOR rec IN SELECT * FROM jsonb_array_elements(CASE WHEN jsonb_typeof(p_recipients) = 'array' THEN p_recipients ELSE '[]' END) LOOP
    n := n + 1;
    v_to := lower(trim(rec->>'email'));
    p := coalesce(crm.cold_people(nullif(rec->>'contact_id', '')::UUID, v_to), '{}');
    IF EXISTS (SELECT 1 FROM unnest(p) c WHERE crm.contact_suppressed(c, 'email')) OR EXISTS (SELECT 1 FROM crm.outreach_suppressions WHERE address = v_to) THEN
      RETURN 'recipient ' || n || ' asked not to be contacted, or the address refuses mail';
    END IF;
    IF EXISTS (SELECT 1 FROM crm.cold_threads t WHERE t.status IN ('proposed', 'active', 'paused') AND crm.current_record('contact', t.contact_id) = ANY (p)) THEN
      RETURN 'recipient ' || n || ' is in a cold email thread; use the inbox';
    END IF;
    CONTINUE WHEN EXISTS (SELECT 1 FROM auth.users u JOIN crm.team_members m ON m.auth_user_id = u.id WHERE lower(u.email) = v_to AND m.active);
    IF NOT crm.outreach_known(p, NULL, NULL) THEN
      RETURN 'recipient ' || n || ' has not been in contact with us; a first email goes through the cold email review';
    END IF;
  END LOOP;
  RETURN NULL;
END;
$$;

-- ─────────────────────────────────────────
-- 11.3 · What an approval and a send are bound to
-- These triggers run next to those of Part 9 and 10; triggers of one table run in the order of their names.
-- ─────────────────────────────────────────
-- One conversation, one sender: why this email may not come from this address and name (NULL = it may).
CREATE OR REPLACE FUNCTION crm.outreach_other_sender(p_thread UUID, p_address TEXT, p_name TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT 'this conversation was started by ' || coalesce(x.name || ' <' || x.address || '>', x.address) || '; a follow-up cannot come from another sender'
    FROM (SELECT lower(a.provider_account) AS address, a.transport->>'from_name' AS name FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id
           WHERE d.cold_thread_id = p_thread AND a.state IN ('accepted', 'uncertain') ORDER BY a.gate_at DESC NULLS LAST LIMIT 1) x
   WHERE x.address <> lower(p_address) OR x.name <> p_name;
$$;

-- The agent a buyer heard from last in our outreach, when somebody else is about to write for the first time
-- since (NULL = no change of person). A buyer is told about it in the email.
CREATE OR REPLACE FUNCTION crm.outreach_takes_over_from(p_owner TEXT, p_to TEXT[])
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT split_part(trim(m.display_name), ' ', 1)
    FROM (SELECT d.owner, a.gate_at, a.checked_at FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id
           WHERE a.purpose = 'prospecting' AND a.state = 'accepted' AND a.recipients && p_to ORDER BY a.checked_at DESC LIMIT 1) x JOIN crm.team_members m ON m.key = x.owner
   WHERE x.owner <> p_owner AND EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_owner AND kind = 'agent')
     AND NOT EXISTS (SELECT 1 FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id WHERE d.owner = p_owner AND a.state = 'accepted' AND a.recipients && p_to AND a.checked_at > x.checked_at);
$$;

CREATE OR REPLACE FUNCTION crm.outreach_bind_approval()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  r crm.outreach_routes%ROWTYPE;
  s crm.outreach_senders%ROWTYPE;
  v_body TEXT;
  v_before TEXT;
  v_flat CONSTANT TEXT := '\s+';
BEGIN
  IF NEW.draft_id IS NULL OR NEW.send_route IS NULL THEN RETURN NEW; END IF;
  SELECT * INTO d FROM crm.sales_drafts WHERE id = NEW.draft_id;
  SELECT * INTO r FROM crm.outreach_routes WHERE key = NEW.send_route;
  SELECT * INTO s FROM crm.outreach_senders WHERE route_key = NEW.send_route AND owner = d.owner;
  IF r.purpose = 'prospecting' AND r.mode <> 'off' AND NOT s.enabled AND (TG_OP = 'INSERT' OR (NEW.status = 'approved' AND NEW.status <> OLD.status)) THEN
    RAISE EXCEPTION 'cannot %: % is switched off as a sender', CASE TG_OP WHEN 'INSERT' THEN 'ask for approval' ELSE 'approve' END, s.address USING ERRCODE = 'check_violation';
  END IF;
  IF TG_OP = 'INSERT' OR NEW.send_route IS DISTINCT FROM OLD.send_route THEN
    SELECT body INTO v_body FROM crm.sales_draft_revisions WHERE draft_id = d.id AND revision = NEW.revision;
    IF TG_OP = 'INSERT' AND r.purpose = 'correspondence' THEN
      v_before := crm.outreach_takes_over_from(d.owner, NEW.send_to);
      IF lower(v_body) !~ ('\m' || lower(v_before) || '\M') THEN
        RAISE EXCEPTION 'cannot ask for approval: % wrote to this person before. Say in the email who you are and that you take over from %', v_before, v_before USING ERRCODE = 'check_violation';
      END IF;
    END IF;
    IF d.cold_thread_id IS NOT NULL THEN
      v_before := crm.outreach_other_sender(d.cold_thread_id, s.address, s.display_name);
      IF v_before IS NOT NULL THEN RAISE EXCEPTION 'cannot ask for approval: %', v_before USING ERRCODE = 'check_violation'; END IF;
    END IF;
    IF d.cold_thread_id IS NOT NULL AND s.signature IS NOT NULL THEN
      IF position(regexp_replace(s.signature, v_flat, ' ', 'g') IN regexp_replace(v_body, v_flat, ' ', 'g')) = 0 THEN
        RAISE EXCEPTION 'cannot ask for approval: the email is not signed as %', replace(s.signature, E'\n', ' / ') USING ERRCODE = 'check_violation';
      END IF;
    END IF;
    IF r.smtp_host IS NOT NULL AND r.purpose = 'prospecting' AND cardinality(NEW.send_to) <> 1 THEN
      RAISE EXCEPTION 'cannot ask for approval: outreach has exactly one recipient' USING ERRCODE = 'check_violation';
    END IF;
    NEW.from_name := s.display_name; NEW.send_via := r.smtp_host;
    RETURN NEW;
  END IF;
  IF NEW.status = 'approved' AND NEW.status <> OLD.status AND (NEW.from_name, NEW.send_via) IS DISTINCT FROM (s.display_name, r.smtp_host) THEN
    RAISE EXCEPTION 'cannot approve: the sender name or server changed since this was put up for approval; ask for approval again' USING ERRCODE = 'check_violation';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS approvals_split ON crm.approvals;
CREATE TRIGGER approvals_split BEFORE INSERT OR UPDATE OF status, send_route ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_bind_approval();

-- Outages pass: the approval stays and the agent service asks again. Runs before the checks that refuse.
CREATE OR REPLACE FUNCTION crm.outreach_hold_send()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  r crm.outreach_routes%ROWTYPE;
  h crm.outreach_health%ROWTYPE;
  v_now TIMESTAMPTZ := crm.cold_now();
  why TEXT;
BEGIN
  IF NEW.state <> 'reserved' OR crm.outreach_purpose(NEW.draft_id, NEW.revision) <> 'prospecting' THEN RETURN NEW; END IF;
  r := crm.outreach_route_of('prospecting');
  IF r.mode = 'off' THEN RETURN NEW; END IF;
  SELECT * INTO h FROM crm.outreach_health WHERE route_key = r.key;
  why := CASE
    WHEN h.oldest_unprocessed_at < v_now - interval '15 minutes' THEN 'messages in the return mailbox are still waiting to be processed'
    WHEN EXISTS (SELECT 1 FROM crm.provider_events WHERE state = 'failed') THEN 'delivery reports are waiting to be processed'
    WHEN r.smtp_host IS NOT NULL AND (h.outbound_ok_at IS NULL OR h.outbound_ok_at < v_now - interval '24 hours' OR h.outbound_error_at > h.outbound_ok_at)
      THEN 'the login at the sending server does not work, or was not checked today' END;
  IF why IS NOT NULL THEN
    RAISE EXCEPTION '%', why USING ERRCODE = 'PT425', DETAIL = to_char((v_now + interval '5 minutes') AT TIME ZONE 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS"Z"'), HINT = 'health';
  END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS draft_send_attempts_hold ON crm.draft_send_attempts;
CREATE TRIGGER draft_send_attempts_hold BEFORE INSERT OR UPDATE OF checked_at ON crm.draft_send_attempts
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_hold_send();

CREATE OR REPLACE FUNCTION crm.outreach_bind_send()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  r crm.outreach_routes%ROWTYPE;
  a crm.approvals%ROWTYPE;
  v_owner TEXT := (SELECT owner FROM crm.sales_drafts WHERE id = NEW.draft_id);
  v JSONB := nullif(current_setting('crm.send_transport', true), '')::JSONB;
  why TEXT;
BEGIN
  IF NEW.state <> 'reserved' THEN RETURN NEW; END IF;
  SELECT * INTO r FROM crm.outreach_routes WHERE key = NEW.route_key;
  NEW.route_version := r.version;
  IF EXISTS (SELECT 1 FROM crm.outreach_suppressions s WHERE s.address = ANY (NEW.recipients) AND (NEW.purpose = 'prospecting' OR s.reason IN ('unsubscribed', 'complaint'))) THEN
    RAISE EXCEPTION 'cannot send: this address stopped or refused our email' USING ERRCODE = 'check_violation';
  END IF;
  IF r.purpose <> 'prospecting' THEN RETURN NEW; END IF;
  why := CASE WHEN EXISTS (SELECT 1 FROM crm.outreach_senders WHERE route_key = r.key AND owner = v_owner AND NOT enabled) THEN 'this sender is switched off'
              ELSE crm.outreach_other_sender((SELECT cold_thread_id FROM crm.sales_drafts WHERE id = NEW.draft_id), NEW.provider_account, v->>'from_name') END;
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;
  IF r.smtp_host IS NULL THEN RETURN NEW; END IF;
  SELECT * INTO a FROM crm.approvals WHERE draft_id = NEW.draft_id AND revision = NEW.revision AND status = 'approved' ORDER BY decided_at DESC LIMIT 1;
  why := CASE
    WHEN v IS NULL THEN 'this version of the agent service does not say through which server it sends; update it'
    WHEN crm.outreach_mismatch(r.key, v || jsonb_build_object('address', NEW.provider_account), v_owner) IS NOT NULL
      THEN 'the agent service is set up differently from this route: ' || crm.outreach_mismatch(r.key, v || jsonb_build_object('address', NEW.provider_account), v_owner)
    WHEN (v->>'route_version')::INTEGER IS DISTINCT FROM r.version THEN 'the agent service knows another version of this route'
    WHEN (a.from_name, a.send_via, a.reply_to) IS DISTINCT FROM (v->>'from_name', r.smtp_host, lower(v->>'reply_to')) THEN 'the email was approved with another sender name, server or reply address'
    WHEN cardinality(NEW.recipients) <> 1 THEN 'outreach has exactly one recipient' END;
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;
  NEW.transport := jsonb_build_object('smtp_host', r.smtp_host, 'from_name', a.from_name, 'reply_to', a.reply_to, 'inbox_mode', r.inbox_mode, 'mailbox', r.mailbox);
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS draft_send_attempts_split ON crm.draft_send_attempts;
CREATE TRIGGER draft_send_attempts_split BEFORE INSERT OR UPDATE OF checked_at ON crm.draft_send_attempts
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_bind_send();

-- reserve_draft_send with the transport the caller is about to use. An older app or worker calls the other
-- function, says nothing, and is refused on a split route.
CREATE OR REPLACE FUNCTION crm.reserve_split_send(p_draft_id UUID, p_revision INTEGER, p_actor TEXT, p_initiator TEXT, p_provider_account TEXT, p_provider_message_id TEXT, p_transport JSONB)
RETURNS crm.draft_send_attempts LANGUAGE plpgsql AS $$
DECLARE a crm.draft_send_attempts%ROWTYPE;
BEGIN
  PERFORM set_config('crm.send_transport', coalesce(p_transport::TEXT, ''), true);
  a := crm.reserve_draft_send(p_draft_id, p_revision, p_actor, p_initiator, p_provider_account, p_provider_message_id);
  PERFORM set_config('crm.send_transport', '', true);
  RETURN a;
END;
$$;

-- The sending server said no. "[recipient_suppressed]": it knows the address, so nobody writes there again.
-- "[policy_rejected]": it did not like the message. That says nothing about the person; somebody looks at the
-- text, and the same approval cannot send it again.
CREATE OR REPLACE FUNCTION crm.outreach_after_refusal()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_thread UUID; v_to TEXT;
BEGIN
  IF NEW.state = OLD.state OR NEW.state <> 'failed' THEN RETURN NULL; END IF;
  IF NEW.detail LIKE '[recipient_suppressed]%' THEN
    UPDATE crm.draft_send_attempts SET delivery = 'suppressed', delivery_at = NEW.finalized_at WHERE id = NEW.id;
    FOREACH v_to IN ARRAY NEW.recipients LOOP
      PERFORM crm.outreach_stop_address(v_to, 'provider_suppressed', 'smtp', NEW.finalized_at, 'attempt:' || NEW.id, 'system');
    END LOOP;
  ELSIF NEW.detail LIKE '[policy_rejected]%' THEN
    UPDATE crm.approvals SET status = 'expired', expired_reason = 'the sending provider refused this text' WHERE draft_id = NEW.draft_id AND status = 'approved';
    UPDATE crm.sales_drafts SET status = 'draft' WHERE id = NEW.draft_id AND status = 'approved' RETURNING cold_thread_id INTO v_thread;
    IF EXISTS (SELECT 1 FROM crm.cold_threads WHERE id = v_thread AND status IN ('proposed', 'active')) THEN
      PERFORM crm.cold_set_status(v_thread, 'paused', 'provider_refused', 'the sending provider refused the text; look at it before trying again', 'system');
    END IF;
  END IF;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS draft_send_attempts_refused ON crm.draft_send_attempts;
CREATE TRIGGER draft_send_attempts_refused AFTER UPDATE OF state ON crm.draft_send_attempts
  FOR EACH ROW EXECUTE FUNCTION crm.outreach_after_refusal();

-- ─────────────────────────────────────────
-- 11.4 · Answers
-- Repeats 9.7. In a shared inbox an address or a quoted id alone proves little: the writer has to be the person
-- we wrote to, or a colleague at the same company. Anything less pauses the outreach and is `ambiguous`: one
-- person decides, and nobody is suppressed for what somebody else wrote.
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.record_cold_mail(p JSONB, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  t crm.cold_threads%ROWTYPE;
  v_kind TEXT := p->>'kind';
  v_mid  TEXT := nullif(p->>'provider_message_id', '');
  v_from TEXT := nullif(lower(trim(p->>'address')), '');
  v_at   TIMESTAMPTZ := coalesce((p->>'occurred_at')::TIMESTAMPTZ, crm.cold_now());
  v_back DATE := (p->>'return_on')::DATE;
  v_refs TEXT[] := coalesce(ARRAY(SELECT jsonb_array_elements_text(CASE WHEN jsonb_typeof(p->'references') = 'array' THEN p->'references' ELSE '[]' END)), '{}');
  v_bare BOOLEAN := coalesce((p->>'needs_thread')::BOOLEAN, false);      -- "no": means "stop" only as an answer to our email
  v_people UUID[] := coalesce(CASE WHEN nullif(lower(trim(p->>'address')), '') IS NOT NULL THEN crm.cold_people(NULL, p->>'address') END, '{}');
  v_domain TEXT := split_part(coalesce(v_from, ''), '@', 2);
  v_ref  UUID;
  v_all  UUID[];                                           -- threads whose emails are quoted
  v_mine UUID[];                                           -- those written to this person
  v_colleague BOOLEAN;
  v_unsure BOOLEAN := false;
  v_held INTEGER := 0;
  v_other UUID;
  v_address TEXT;
  v_today DATE;
  n INTEGER;
BEGIN
  IF v_kind NOT IN ('reply', 'opt_out', 'auto_reply', 'bounce', 'delivery_problem', 'complaint') OR v_kind IS NULL OR v_mid IS NULL THEN
    RAISE EXCEPTION 'kind and provider_message_id are required' USING ERRCODE = 'check_violation';
  END IF;
  WITH q AS (
    SELECT x.id, max(a.reserved_at) AS at,
           bool_or(v_from = ANY (a.recipients) OR crm.current_record('contact', x.contact_id) = ANY (v_people)) AS mine,
           bool_or(split_part(a.recipients[1], '@', 2) = v_domain) AND NOT crm.outreach_freemail(coalesce(v_from, '')) AS colleague
      FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id JOIN crm.cold_threads x ON x.id = d.cold_thread_id
     WHERE a.provider_message_id = ANY (v_refs) GROUP BY x.id)
  SELECT array_agg(id ORDER BY at DESC), array_agg(id ORDER BY at DESC) FILTER (WHERE mine), coalesce(bool_and(colleague), false) INTO v_all, v_mine, v_colleague FROM q;

  IF p->>'cold_thread_id' IS NOT NULL THEN v_ref := (p->>'cold_thread_id')::UUID;
  ELSIF v_mine IS NOT NULL THEN v_ref := v_mine[1];
  ELSIF v_all IS NOT NULL THEN
    v_ref := v_all[1];
    IF v_from IS NOT NULL AND v_kind IN ('reply', 'opt_out') THEN
      v_unsure := v_kind = 'opt_out' OR NOT v_colleague OR cardinality(v_all) > 1;
      v_kind := 'reply';
      FOREACH v_other IN ARRAY v_all[2:] LOOP
        CONTINUE WHEN NOT EXISTS (SELECT 1 FROM crm.cold_threads WHERE id = v_other AND status IN ('proposed', 'active'));
        PERFORM crm.cold_set_status(v_other, 'paused', 'reply_unclear', 'an answer names several of our emails', p_actor);
        v_held := v_held + 1;
      END LOOP;
    END IF;
  -- The same message again, after its answer was lost: its thread may have ended since.
  ELSIF EXISTS (SELECT 1 FROM crm.cold_mail_events WHERE kind = v_kind AND provider_message_id = v_mid) THEN
    SELECT thread_id INTO v_ref FROM crm.cold_mail_events WHERE kind = v_kind AND provider_message_id = v_mid;
  ELSIF v_from IS NOT NULL AND NOT v_bare THEN
    SELECT id INTO v_ref FROM crm.cold_threads WHERE status <> 'stopped' AND crm.current_record('contact', contact_id) = ANY (v_people)
     ORDER BY (status <> 'archived') DESC, created_at DESC LIMIT 1;
  END IF;

  IF v_ref IS NULL THEN
    -- "Stop" from somebody we know, or wrote to, counts without a thread to file it under.
    IF v_kind = 'opt_out' AND NOT v_bare AND v_from IS NOT NULL
       AND (cardinality(v_people) > 0 OR EXISTS (SELECT 1 FROM crm.draft_send_attempts WHERE v_from = ANY (recipients))) THEN
      PERFORM crm.outreach_stop_address(v_from, 'unsubscribed', 'mailbox', v_at, v_mid, p_actor);
      RETURN jsonb_build_object('matched', false, 'suppressed', true, 'contact_id', v_people[1]);
    END IF;
    -- A new message from a company we are writing to: hold that outreach until somebody has read it.
    IF v_kind = 'reply' AND v_domain <> '' AND NOT crm.outreach_freemail(v_from) THEN
      FOR v_other IN SELECT x.id FROM crm.cold_threads x JOIN crm.contacts c ON c.id = crm.current_record('contact', x.contact_id)
                      WHERE x.status IN ('proposed', 'active') AND split_part(coalesce(x.address, c.normalized_email), '@', 2) = v_domain ORDER BY x.id LOOP
        PERFORM crm.cold_set_status(v_other, 'paused', 'reply_unclear', 'somebody at this company wrote to us', p_actor);
        v_held := v_held + 1;
      END LOOP;
    END IF;
    RETURN jsonb_build_object('matched', false, 'held', v_held);
  END IF;
  t := crm.cold_lock(v_ref);
  v_address := coalesce(t.address, (SELECT normalized_email FROM crm.contacts WHERE id = crm.current_record('contact', t.contact_id)));

  INSERT INTO crm.cold_mail_events (thread_id, kind, provider_message_id, occurred_at, return_on, recorded_by)
  -- The provider and the mailbox may both report the same end. It happens once.
  SELECT t.id, v_kind, v_mid, v_at, v_back, p_actor
   WHERE v_kind NOT IN ('opt_out', 'complaint', 'bounce') OR NOT EXISTS (SELECT 1 FROM crm.cold_mail_events WHERE thread_id = t.id AND kind = v_kind)
  ON CONFLICT DO NOTHING;
  GET DIAGNOSTICS n = ROW_COUNT;
  IF n = 1 THEN
    IF v_kind = 'opt_out' THEN
      PERFORM crm.outreach_suppress(v_address, 'unsubscribed', 'mailbox', v_at);
      -- The existing rule suppresses the person on every channel and cancels what is open.
      INSERT INTO crm.activities (user_id, lead_id, deal_id, contact_id, kind, channel, direction, visibility, buyer_signal, occurred_at, subject, provider, provider_message_id, actor)
      VALUES (t.user_id, t.lead_id, t.deal_id, t.contact_id, 'email', 'email', 'inbound', 'delivered', 'opt_out', v_at, 'Opted out by email', 'mailbox', v_mid, crm.member(p_actor));
    ELSIF v_kind = 'complaint' THEN
      PERFORM crm.outreach_suppress(v_address, 'complaint', 'mailbox', v_at);
      PERFORM crm.cold_set_status(t.id, 'stopped', 'complaint', 'the recipient reported the email as spam', p_actor);
      UPDATE crm.contacts SET do_not_contact = true, dnc_scope = 'all', dnc_reason = 'spam complaint', dnc_at = now() WHERE id = t.contact_id;
    ELSIF v_kind = 'bounce' THEN
      PERFORM crm.outreach_suppress(v_address, 'hard_bounce', 'mailbox', v_at);
      UPDATE crm.contacts SET email_verified = false WHERE id = t.contact_id AND email_verified;
      PERFORM crm.cold_set_status(t.id, 'stopped', 'hard_bounce', 'the address does not accept mail', p_actor);
    ELSIF t.status = 'stopped' THEN
      NULL;                                                -- already with a person, or over
    ELSIF v_kind = 'reply' THEN
      UPDATE crm.cold_threads SET replied_at = greatest(replied_at, crm.cold_now()),
             late_reply_at = CASE WHEN archived_at IS NOT NULL THEN coalesce(late_reply_at, v_at) END WHERE id = t.id;
      PERFORM crm.cold_set_status(t.id, 'paused', 'reply_unclear', CASE WHEN v_unsure THEN 'somebody else answered our email; decide what it means' ELSE 'the buyer answered and the message needs reading' END, p_actor);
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
  RETURN jsonb_build_object('matched', true, 'new', n = 1, 'ambiguous', v_unsure, 'cold_thread_id', t.id, 'status', t.status, 'reason_code', t.reason_code,
                            'lead_id', t.lead_id, 'deal_id', t.deal_id, 'contact_id', t.contact_id,
                            'owner', coalesce((SELECT owner FROM crm.deals WHERE id = t.deal_id), (SELECT owner FROM crm.leads WHERE id = t.lead_id), t.owner));
END;
$$;

-- ─────────────────────────────────────────
-- 11.5 · Delivery reports
-- /api/v1/webhooks/bulko checks the signature; then every event is stored once and applied in the same
-- transaction. An event that cannot be applied stays `failed`, holds new outreach and is tried again.
-- ─────────────────────────────────────────
CREATE TABLE IF NOT EXISTS crm.provider_events (
  id           UUID PRIMARY KEY DEFAULT gen_random_uuid(),
  account      TEXT NOT NULL,                              -- which signing secret vouched for it
  event_id     TEXT NOT NULL,
  type         TEXT NOT NULL,
  source       TEXT,
  message_id   TEXT,
  address      TEXT,                                       -- cleared once the event found its place
  bounce_type  TEXT,
  suppressed   BOOLEAN NOT NULL DEFAULT false,
  code         TEXT,                                       -- SMTP codes only, never the text of a server
  is_test      BOOLEAN NOT NULL DEFAULT false,
  occurred_at  TIMESTAMPTZ NOT NULL,
  -- applied: it changed or confirmed something. unmatched: we know neither the message nor the address.
  state        TEXT NOT NULL DEFAULT 'failed' CHECK (state IN ('applied', 'ignored', 'unmatched', 'failed', 'dismissed')),
  tries        INTEGER NOT NULL DEFAULT 0,
  next_try_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  error_code   TEXT,
  attempt_id   UUID REFERENCES crm.draft_send_attempts(id) ON DELETE SET NULL,
  contact_id   UUID,
  settled_by   TEXT,
  received_at  TIMESTAMPTZ NOT NULL DEFAULT now(),
  processed_at TIMESTAMPTZ,
  UNIQUE (account, event_id)
);
CREATE INDEX IF NOT EXISTS provider_events_open_idx ON crm.provider_events (next_try_at) WHERE state = 'failed';

-- One row per endpoint. Rejections are counted, because a wrong secret looks exactly like silence.
CREATE TABLE IF NOT EXISTS crm.provider_webhooks (
  account            TEXT PRIMARY KEY,
  last_event_at      TIMESTAMPTZ,
  last_test_at       TIMESTAMPTZ,
  last_rejected_at   TIMESTAMPTZ,
  last_rejected_code TEXT,
  rejected           INTEGER NOT NULL DEFAULT 0
);

CREATE OR REPLACE FUNCTION crm.apply_provider_event(p_id UUID)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  e crm.provider_events%ROWTYPE;
  a crm.draft_send_attempts%ROWTYPE;
  v_thread UUID;
  v_to TEXT;                                               -- what the server of the recipient did
  v_stop TEXT;
  v_done JSONB;
  v_state TEXT := 'unmatched';
  v_ref TEXT;
  v_known BOOLEAN;
  v_order CONSTANT TEXT[] := ARRAY['delayed', 'blocked', 'expired', 'delivered', 'suppressed', 'bounced', 'complained'];
BEGIN
  SELECT * INTO e FROM crm.provider_events WHERE id = p_id FOR UPDATE;
  IF e.is_test OR e.type NOT IN ('delivered', 'bounced', 'complained', 'unsubscribed') THEN
    UPDATE crm.provider_events SET state = 'ignored', address = NULL, processed_at = now() WHERE id = p_id;
    RETURN 'ignored';
  END IF;
  v_ref := e.account || ':' || e.event_id;
  -- The exact message and the exact recipient. For an unsubscribe the message is only the last one we sent.
  SELECT * INTO a FROM crm.draft_send_attempts WHERE provider_message_id = e.message_id AND e.address = ANY (recipients) ORDER BY reserved_at DESC LIMIT 1;
  SELECT cold_thread_id INTO v_thread FROM crm.sales_drafts WHERE id = a.draft_id;
  v_to := CASE e.type WHEN 'delivered' THEN 'delivered' WHEN 'complained' THEN 'complained'
               WHEN 'bounced' THEN CASE WHEN e.bounce_type = 'hard' THEN 'bounced' WHEN e.suppressed THEN 'suppressed' WHEN e.bounce_type = 'soft' THEN 'delayed' ELSE e.bounce_type END END;
  v_stop := CASE WHEN e.type = 'unsubscribed' THEN 'unsubscribed' WHEN e.type = 'complained' THEN 'complaint'
                 WHEN e.type = 'bounced' AND e.bounce_type = 'hard' THEN 'hard_bounce' WHEN e.type = 'bounced' AND e.suppressed THEN 'provider_suppressed' END;
  IF a.id IS NOT NULL THEN
    v_state := 'applied';
    -- A report never settles whether our side sent it, and a later success does not take back a stop.
    UPDATE crm.draft_send_attempts SET delivery = v_to, delivery_at = e.occurred_at, delivery_code = e.code
     WHERE id = a.id AND v_to IS NOT NULL AND coalesce(array_position(v_order, delivery), 0) < array_position(v_order, v_to);
  END IF;
  IF v_stop IS NOT NULL THEN
    v_known := cardinality(coalesce(crm.cold_people(NULL, e.address), '{}')) > 0 OR EXISTS (SELECT 1 FROM crm.draft_send_attempts WHERE e.address = ANY (recipients));
    v_done := crm.outreach_stop_address(e.address, v_stop, e.account, e.occurred_at, v_ref, 'system');
    IF v_known THEN v_state := 'applied'; END IF;
  ELSIF e.type = 'bounced' AND v_thread IS NOT NULL THEN
    PERFORM crm.record_cold_mail(jsonb_build_object('kind', 'delivery_problem', 'provider_message_id', v_ref, 'cold_thread_id', v_thread, 'occurred_at', e.occurred_at), 'system');
  END IF;
  UPDATE crm.provider_events SET state = v_state, attempt_id = a.id, contact_id = (v_done->>'contact_id')::UUID, processed_at = now(), error_code = NULL,
         address = CASE WHEN v_state = 'applied' THEN NULL ELSE address END
   WHERE id = p_id;
  RETURN v_state;
END;
$$;

CREATE OR REPLACE FUNCTION crm.try_provider_event(p_id UUID)
RETURNS TEXT LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
BEGIN
  RETURN crm.apply_provider_event(p_id);
EXCEPTION WHEN OTHERS THEN
  -- The receipt stays, whatever went wrong. Only the code is kept: messages can quote an address.
  UPDATE crm.provider_events SET state = 'failed', tries = tries + 1, error_code = SQLSTATE, next_try_at = now() + make_interval(mins => least(power(2, tries)::INTEGER, 360)) WHERE id = p_id;
  RETURN 'failed';
END;
$$;

CREATE OR REPLACE FUNCTION crm.receive_provider_event(p_account TEXT, p JSONB)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE e crm.provider_events%ROWTYPE; v_test BOOLEAN := coalesce((p->>'is_test')::BOOLEAN, false);
BEGIN
  INSERT INTO crm.provider_events (account, event_id, type, source, message_id, address, bounce_type, suppressed, code, is_test, occurred_at)
  VALUES (p_account, p->>'event_id', p->>'type', p->>'source', nullif(p->>'message_id', ''), nullif(lower(trim(p->>'address')), ''), p->>'bounce_type',
          coalesce((p->>'suppressed')::BOOLEAN, false), left(p->>'code', 20), v_test, coalesce((p->>'occurred_at')::TIMESTAMPTZ, crm.cold_now()))
  ON CONFLICT (account, event_id) DO NOTHING RETURNING * INTO e;
  INSERT INTO crm.provider_webhooks AS w (account, last_event_at, last_test_at) VALUES (p_account, CASE WHEN NOT v_test THEN crm.cold_now() END, CASE WHEN v_test THEN crm.cold_now() END)
  ON CONFLICT (account) DO UPDATE SET last_event_at = coalesce(EXCLUDED.last_event_at, w.last_event_at), last_test_at = coalesce(EXCLUDED.last_test_at, w.last_test_at);
  IF e.id IS NULL THEN
    SELECT * INTO e FROM crm.provider_events WHERE account = p_account AND event_id = p->>'event_id';
    RETURN jsonb_build_object('duplicate', true, 'state', e.state);
  END IF;
  RETURN jsonb_build_object('duplicate', false, 'state', crm.try_provider_event(e.id));
END;
$$;

CREATE OR REPLACE FUNCTION crm.reject_provider_event(p_account TEXT, p_code TEXT)
RETURNS VOID LANGUAGE sql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  INSERT INTO crm.provider_webhooks AS w (account, last_rejected_at, last_rejected_code, rejected) VALUES (p_account, crm.cold_now(), left(p_code, 40), 1)
  ON CONFLICT (account) DO UPDATE SET last_rejected_at = EXCLUDED.last_rejected_at, last_rejected_code = EXCLUDED.last_rejected_code, rejected = w.rejected + 1;
$$;

-- Runs every minute with the outbox. After ten tries an event waits for a person.
CREATE OR REPLACE FUNCTION crm.run_provider_events()
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE v_id UUID; v_done INTEGER := 0; v_failed INTEGER := 0;
BEGIN
  FOR v_id IN SELECT id FROM crm.provider_events WHERE state = 'failed' AND tries < 10 AND next_try_at <= now() ORDER BY received_at LIMIT 50 FOR UPDATE SKIP LOCKED LOOP
    IF crm.try_provider_event(v_id) = 'failed' THEN v_failed := v_failed + 1; ELSE v_done := v_done + 1; END IF;
  END LOOP;
  RETURN jsonb_build_object('processed', v_done, 'failed', v_failed);
END;
$$;

-- replay: try again now. dismiss: somebody looked at it. Neither deletes the receipt.
CREATE OR REPLACE FUNCTION crm.settle_provider_event(p_id UUID, p_action TEXT, p_reason TEXT, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE e crm.provider_events%ROWTYPE; v_state TEXT;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  SELECT * INTO e FROM crm.provider_events WHERE id = p_id FOR UPDATE;
  IF e.id IS NULL THEN RAISE EXCEPTION 'event not found' USING ERRCODE = 'no_data_found'; END IF;
  IF e.state NOT IN ('failed', 'unmatched') THEN RAISE EXCEPTION 'this event is already %', e.state USING ERRCODE = 'PT409'; END IF;
  IF p_action = 'replay' THEN v_state := crm.try_provider_event(p_id);
  ELSIF p_action = 'dismiss' THEN
    IF length(trim(coalesce(p_reason, ''))) < 10 THEN RAISE EXCEPTION 'say what you found' USING ERRCODE = 'check_violation'; END IF;
    v_state := 'dismissed';
    UPDATE crm.provider_events SET state = v_state, address = NULL, processed_at = now() WHERE id = p_id;
  ELSE RAISE EXCEPTION 'action must be replay or dismiss' USING ERRCODE = 'check_violation'; END IF;
  UPDATE crm.provider_events SET settled_by = p_actor WHERE id = p_id;
  PERFORM crm.outreach_log(p_actor, p_id::TEXT, 'event_' || p_action, jsonb_build_object('type', e.type, 'state', v_state), p_reason);
  RETURN jsonb_build_object('id', p_id, 'state', v_state);
END;
$$;

-- An event somebody read in the provider's own dashboard, because it never arrived here. Same path, same rules.
CREATE OR REPLACE FUNCTION crm.enter_provider_event(p_account TEXT, p JSONB, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE e crm.provider_events%ROWTYPE; v_state TEXT;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  IF p->>'type' NOT IN ('delivered', 'bounced', 'complained', 'unsubscribed') OR p->>'type' IS NULL OR coalesce(p->>'address', '') !~ '^[^\s@]+@[^\s@]+\.[^\s@]+$'
     OR (p->>'type' = 'bounced' AND coalesce(p->>'bounce_type', '') NOT IN ('hard', 'soft', 'block', 'expired')) THEN
    RAISE EXCEPTION 'enter the kind of event and the address; for a bounce also which kind' USING ERRCODE = 'check_violation';
  END IF;
  INSERT INTO crm.provider_events (account, event_id, type, source, message_id, address, bounce_type, occurred_at, settled_by)
  VALUES (p_account, 'by-hand:' || gen_random_uuid(), p->>'type', 'manual', nullif(p->>'message_id', ''), lower(trim(p->>'address')), CASE WHEN p->>'type' = 'bounced' THEN p->>'bounce_type' END,
          least(coalesce((p->>'occurred_at')::TIMESTAMPTZ, crm.cold_now()), crm.cold_now()), p_actor) RETURNING * INTO e;
  v_state := crm.try_provider_event(e.id);
  PERFORM crm.outreach_log(p_actor, e.id::TEXT, 'event_by_hand', jsonb_build_object('type', e.type, 'state', v_state));
  RETURN jsonb_build_object('id', e.id, 'state', v_state);
END;
$$;

-- ─────────────────────────────────────────
-- 11.6 · Readiness and what people read
-- ─────────────────────────────────────────
-- Repeats 10.3 with the sending login, the delivery reports and the receiving side of a split route.
CREATE OR REPLACE FUNCTION crm.outreach_requirements(p_route TEXT)
RETURNS TABLE (key TEXT, label TEXT, stage TEXT, owner TEXT, problem TEXT, fix TEXT) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  r crm.outreach_routes%ROWTYPE;
  h crm.outreach_health%ROWTYPE;
  w crm.provider_webhooks%ROWTYPE;
  v_split BOOLEAN;
  v_reports BOOLEAN;                                       -- bounces go to the provider, so its reports are the only source
  v_differs TEXT;
  v_identity TEXT;
  v_direct TEXT;
  v_who TEXT := (SELECT approver_key FROM crm.cold_settings);
  v_today DATE := crm.cold_now()::DATE;
BEGIN
  SELECT * INTO r FROM crm.outreach_routes x WHERE x.key = p_route;
  SELECT * INTO h FROM crm.outreach_health x WHERE x.route_key = p_route;
  SELECT * INTO w FROM crm.provider_webhooks x WHERE x.account = 'bulko';
  v_split := r.smtp_host IS NOT NULL;
  v_reports := coalesce(r.smtp_host ~ '(^|\.)bulko\.io$', false);
  IF v_split THEN
    v_differs := CASE WHEN h.setup IS NULL THEN 'the agent service has not said how it is set up'
      ELSE (SELECT 'the agent service has another ' || string_agg(DISTINCT m, ', ') FROM (SELECT crm.outreach_mismatch(p_route, crm.outreach_reported(p_route, s.owner), s.owner) AS m
              FROM crm.outreach_senders s WHERE s.route_key = p_route AND s.enabled) d WHERE m IS NOT NULL) END;
    SELECT string_agg(s.address || ': ' || crm.outreach_sender_check(p_route, 'sender_identity', s.address), '; '), string_agg(s.address || ': ' || crm.outreach_sender_check(p_route, 'direct_reply', s.address), '; ')
      INTO v_identity, v_direct FROM crm.outreach_senders s WHERE s.route_key = p_route AND s.enabled;
  ELSE v_identity := crm.outreach_check_problem(p_route, 'sender_identity');
  END IF;
  RETURN QUERY SELECT v.* FROM (VALUES
    ('route', 'Approved route', 'local', 'admin',
      CASE WHEN r.provider IS NULL OR r.mailbox IS NULL THEN 'no provider or return mailbox is entered'
           WHEN NOT EXISTS (SELECT 1 FROM crm.outreach_senders s WHERE s.route_key = p_route AND s.owner = 'raka') THEN 'Raka has no sender address on this route'
           WHEN NOT EXISTS (SELECT 1 FROM crm.outreach_senders s WHERE s.route_key = p_route AND s.owner = 'raka' AND s.enabled) THEN 'the sender address of Raka is switched off' END,
      'Choose a provider, enter its mailbox, then switch on the sender identity of Raka'),
    ('approver', 'Verified approver', 'local', 'admin',
      CASE WHEN v_who IS NULL THEN 'no approver is chosen'
           WHEN NOT EXISTS (SELECT 1 FROM crm.team_members m WHERE m.key = v_who AND m.kind = 'human' AND m.can_approve AND m.active) THEN 'the approver is not an active admin'
           WHEN NOT EXISTS (SELECT 1 FROM crm.team_members m WHERE m.key = v_who AND m.auth_user_id IS NOT NULL) THEN 'the approver has no CRM login linked' END,
      'Settings → Cold email → Who approves cold emails'),
    ('cold_switch', 'Cold email switch', 'local', 'admin', CASE WHEN NOT crm.cold_enabled() THEN 'switched off' END, 'Settings → Cold email → Switch on'),
    ('setup', 'Both systems agree', 'local', 'agent service', v_differs, 'Make the outreach settings of the agent service the same as this route, then restart it'),
    ('sender_identity', 'Sender identity', 'controlled_test', 'admin', v_identity, 'Confirm with the provider that each switched-on address may send, under an honest name'),
    ('spf', 'SPF published', 'controlled_test', 'admin', crm.outreach_check_problem(p_route, 'spf'), 'Look up the TXT record of the sending domain'),
    ('dkim', 'DKIM published', 'controlled_test', 'admin', crm.outreach_check_problem(p_route, 'dkim'), 'Look up the selector the provider gives you'),
    ('dmarc', 'DMARC published', 'controlled_test', 'admin', crm.outreach_check_problem(p_route, 'dmarc'), 'Look up _dmarc on the sending domain'),
    ('outbound', 'Sending login works', 'controlled_test', 'agent service',
      CASE WHEN h.outbound_ok_at IS NULL THEN 'the agent service has never signed in to ' || coalesce(r.smtp_host, 'the sending server')
           WHEN h.outbound_error_at > h.outbound_ok_at THEN 'the last sign-in failed (' || coalesce(h.outbound_error_code, 'no code') || ')'
           WHEN h.outbound_ok_at < crm.cold_now() - interval '24 hours' THEN 'not checked since ' || to_char(h.outbound_ok_at AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM-DD HH24:MI') || ' (Jakarta)' END,
      'Enter the SMTP login of the sending provider in the agent service'),
    ('webhook', 'Delivery reports arrive', 'controlled_test', 'admin',
      CASE WHEN w.last_test_at IS NULL AND w.last_event_at IS NULL THEN 'no signed report has ever arrived'
           WHEN EXISTS (SELECT 1 FROM crm.provider_events e WHERE e.state = 'failed') THEN (SELECT count(*) FROM crm.provider_events e WHERE e.state = 'failed') || ' reports could not be processed' END,
      'Register the webhook with the provider, store its secret in the CRM, then send a test event'),
    ('inbox', 'Return mailbox is read', 'controlled_test', 'agent service',
      CASE WHEN h.last_ok_at IS NULL THEN 'the agent service has never read this mailbox'
           WHEN h.last_ok_at < crm.cold_now() - interval '15 minutes' THEN 'not read since ' || to_char(h.last_ok_at AT TIME ZONE 'Asia/Jakarta', 'YYYY-MM-DD HH24:MI') || ' (Jakarta)' END,
      'Check the outreach mailbox settings of the agent service'),
    ('test_inboxes', 'Own test inboxes', 'controlled_test', 'admin', CASE WHEN cardinality(r.test_recipients) = 0 THEN 'none entered' END, 'Enter company-controlled Gmail and Outlook addresses'),
    ('provider_terms', 'Provider allows this use', 'live', 'admin', crm.outreach_check_problem(p_route, 'provider_terms'), 'Get the provider''s written answer about one-to-one unsolicited business email'),
    ('receiving_terms', 'Mailbox may receive the answers', 'live', 'admin', crm.outreach_check_problem(p_route, 'receiving_terms'),
      'Ask ' || coalesce(r.inbound_provider, 'the mailbox provider') || ' in writing whether the mailbox may receive replies to outreach sent elsewhere'),
    ('auth_received', 'SPF, DKIM and DMARC pass on a received message', 'live', 'admin', crm.outreach_check_problem(p_route, 'auth_received'), 'Read the headers of a controlled test message in Gmail and Outlook'),
    ('reply_test', 'A real answer reaches the CRM', 'live', 'admin', crm.outreach_check_problem(p_route, 'reply_test'), 'Answer a controlled test message'),
    ('direct_reply', 'Mail to the sender address is accounted for', 'live', 'admin', v_direct, 'Write a new message to each switched-on sender address itself and record where it ends up'),
    ('bounce_test', 'A real bounce is noticed', 'live', 'admin', crm.outreach_check_problem(p_route, 'bounce_test'), 'Send a controlled test to an address of ours that does not exist'),
    ('optout_test', 'A real "no" blocks the person', 'live', 'admin', crm.outreach_check_problem(p_route, 'optout_test'), 'Answer a controlled test message with "no"'),
    ('lark_approval', 'Approval by the right person in Lark', 'live', 'admin', crm.outreach_check_problem(p_route, 'lark_approval'), 'Approve a controlled test in the private Lark chat'),
    ('market', 'A reviewed market with a calendar', 'live', 'admin',
      CASE WHEN NOT EXISTS (SELECT 1 FROM crm.outreach_markets m JOIN crm.cold_calendars c ON c.country = m.country WHERE m.status = 'allowed' AND m.expires_at > crm.cold_now()
             AND c.hold_reason IS NULL AND crm.cold_calendar_gap(m.country, v_today, v_today) IS NULL) THEN 'no country is both reviewed and covered by a working calendar' END,
      'Review a country under Settings → Cold email and enter its calendar')
  ) v(key, label, stage, owner, problem, fix)
  WHERE (v_split OR v.key NOT IN ('setup', 'outbound', 'receiving_terms', 'direct_reply')) AND (v_reports OR v.key <> 'webhook');
END;
$$;

-- Repeats 10.5 with the sending side: { outbound: { ok, error_code }, setup: { smtp_host, mailbox, inbox_mode, senders } }.
CREATE OR REPLACE FUNCTION crm.report_outreach_health(p JSONB, p_actor TEXT)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
BEGIN
  PERFORM crm.assert_actor(p_actor);
  -- The time is the database's, so a wrong clock elsewhere cannot make an old reading look fresh.
  INSERT INTO crm.outreach_health AS h (route_key, last_ok_at, last_error_at, error_code, unsettled, oldest_unprocessed_at, reported_at, outbound_ok_at, outbound_error_at, outbound_error_code, setup)
  SELECT r.key, CASE WHEN (x->>'ok')::BOOLEAN THEN crm.cold_now() END, CASE WHEN NOT (x->>'ok')::BOOLEAN THEN crm.cold_now() END, left(x->>'error_code', 60),
         coalesce((x->>'unsettled')::INTEGER, 0), (x->>'oldest_unprocessed_at')::TIMESTAMPTZ, crm.cold_now(),
         CASE WHEN (x->'outbound'->>'ok')::BOOLEAN THEN crm.cold_now() END, CASE WHEN NOT (x->'outbound'->>'ok')::BOOLEAN THEN crm.cold_now() END, left(x->'outbound'->>'error_code', 60),
         CASE WHEN jsonb_typeof(x->'setup') = 'object' THEN x->'setup' END
    FROM jsonb_array_elements(p->'mailboxes') x JOIN crm.outreach_routes r ON r.key = x->>'route_key'
  ON CONFLICT (route_key) DO UPDATE SET last_ok_at = coalesce(EXCLUDED.last_ok_at, h.last_ok_at), last_error_at = coalesce(EXCLUDED.last_error_at, h.last_error_at),
         error_code = EXCLUDED.error_code, unsettled = EXCLUDED.unsettled, oldest_unprocessed_at = EXCLUDED.oldest_unprocessed_at, reported_at = EXCLUDED.reported_at,
         outbound_ok_at = coalesce(EXCLUDED.outbound_ok_at, h.outbound_ok_at), outbound_error_at = coalesce(EXCLUDED.outbound_error_at, h.outbound_error_at),
         outbound_error_code = CASE WHEN EXCLUDED.outbound_ok_at IS NULL AND EXCLUDED.outbound_error_at IS NULL THEN h.outbound_error_code ELSE EXCLUDED.outbound_error_code END,
         -- An agent service that says nothing about its setup is an older one, or has the route switched off.
         setup = EXCLUDED.setup;
  RETURN crm.outreach_state();
END;
$$;

-- Repeats 10.5: the route as the agent service has to match it.
CREATE OR REPLACE FUNCTION crm.outreach_state()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT jsonb_build_object('paused', k.paused_at IS NOT NULL, 'paused_by', k.paused_by, 'pause_reason', k.pause_reason, 'draft_preparation', k.draft_preparation,
    'routes', (SELECT jsonb_agg(jsonb_build_object('key', r.key, 'purpose', r.purpose, 'mode', r.mode, 'version', r.version, 'provider', r.provider, 'smtp_host', r.smtp_host, 'sender_domain', r.sender_domain,
                 'mailbox', r.mailbox, 'inbound_provider', r.inbound_provider, 'inbox_mode', r.inbox_mode, 'reserved_addresses', r.reserved_addresses,
                 'paused', r.paused_at IS NOT NULL, 'paused_by', r.paused_by, 'pause_reason', r.pause_reason, 'daily_limit', r.daily_limit,
                 'senders', (SELECT coalesce(jsonb_agg(jsonb_build_object('owner', s.owner, 'address', s.address, 'reply_to', s.reply_to, 'display_name', s.display_name, 'signature', s.signature, 'enabled', s.enabled,
                                 'may_send', crm.outreach_sender_refused(s.owner) IS NULL) ORDER BY s.owner), '[]')
                               FROM crm.outreach_senders s WHERE s.route_key = r.key)) ORDER BY r.key)
               FROM crm.outreach_routes r))
    FROM crm.outreach_control k;
$$;

-- The review queue of 10.7 with the visible name and the sending server of each request.
CREATE OR REPLACE FUNCTION crm.outreach_queue()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT coalesce(jsonb_agg(x.item || jsonb_build_object('from_name', a.from_name, 'send_via', a.send_via, 'purpose', a.purpose, 'route_version', a.route_version) ORDER BY x.n), '[]')
    FROM jsonb_array_elements(crm.outreach_review()) WITH ORDINALITY x(item, n) JOIN crm.approvals a ON a.id = (x.item->>'approval_id')::UUID;
$$;

-- Repeats 10.7: reports nobody could place, or that failed, are exceptions too.
CREATE OR REPLACE FUNCTION crm.outreach_review_summary()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  WITH q AS (SELECT * FROM jsonb_to_recordset(crm.outreach_review()) AS x(approval_id UUID, revision INTEGER, rank INTEGER, hold TEXT, requested_at TIMESTAMPTZ))
  SELECT jsonb_build_object(
    'conversations', count(*) FILTER (WHERE hold IS NULL AND rank = 1), 'first_contacts', count(*) FILTER (WHERE hold IS NULL AND rank = 2),
    'follow_ups', count(*) FILTER (WHERE hold IS NULL AND rank = 3), 'held', count(*) FILTER (WHERE hold IS NOT NULL), 'oldest_at', min(requested_at) FILTER (WHERE hold IS NULL),
    'exceptions', (SELECT count(*) FROM crm.draft_send_attempts WHERE state = 'uncertain')
                + (SELECT count(*) FROM crm.cold_threads WHERE status = 'paused' AND reason_code NOT IN ('out_of_office', 'send_uncertain'))
                + (SELECT count(*) FROM crm.provider_events WHERE state = 'failed' AND tries >= 3),
    -- Changes when the list changes, so the same list is not announced twice.
    'fingerprint', md5(coalesce(string_agg(approval_id::TEXT || revision, ',' ORDER BY approval_id) FILTER (WHERE hold IS NULL), ''))) FROM q;
$$;

-- What the provider reported. Silence is shown as silence: it is no proof that anything is broken.
CREATE OR REPLACE FUNCTION crm.outreach_reports()
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT jsonb_build_object(
    'webhook', (SELECT to_jsonb(w) FROM crm.provider_webhooks w WHERE w.account = 'bulko'),
    'failed', (SELECT count(*) FROM crm.provider_events WHERE state = 'failed'), 'oldest_failed_at', (SELECT min(received_at) FROM crm.provider_events WHERE state = 'failed'),
    'unmatched', (SELECT count(*) FROM crm.provider_events WHERE state = 'unmatched'),
    'without_report', (SELECT count(*) FROM crm.draft_send_attempts WHERE purpose = 'prospecting' AND state = 'accepted' AND transport->>'smtp_host' ~ '(^|\.)bulko\.io$' AND delivery IS NULL
                         AND finalized_at < crm.cold_now() - interval '24 hours'),
    'open', (SELECT coalesce(jsonb_agg(jsonb_build_object('id', e.id, 'type', e.type, 'bounce_type', e.bounce_type, 'state', e.state, 'tries', e.tries, 'error_code', e.error_code, 'address', e.address,
               'received_at', e.received_at) ORDER BY e.received_at), '[]') FROM (SELECT * FROM crm.provider_events WHERE state IN ('failed', 'unmatched') ORDER BY received_at LIMIT 50) e),
    'last_30_days', (SELECT jsonb_build_object('accepted', count(*), 'delivered', count(*) FILTER (WHERE delivery = 'delivered'), 'delayed', count(*) FILTER (WHERE delivery IN ('delayed', 'blocked', 'expired')),
                       'bounced', count(*) FILTER (WHERE delivery IN ('bounced', 'suppressed')), 'complained', count(*) FILTER (WHERE delivery = 'complained'), 'unknown', count(*) FILTER (WHERE delivery IS NULL))
                       FROM crm.draft_send_attempts WHERE purpose = 'prospecting' AND state = 'accepted' AND finalized_at > crm.cold_now() - interval '30 days'));
$$;

-- `split_transport`: this database binds name, server and reply address, and wants to hear them on every
-- reservation. `delivery_reports`: signed provider events are stored and applied.
CREATE OR REPLACE FUNCTION crm.capabilities()
RETURNS JSONB LANGUAGE sql STABLE AS $$
  SELECT '{"draft_send_phases": true, "website_intake": true, "outreach_gate": true, "split_transport": true, "delivery_reports": true}'::JSONB || jsonb_build_object('cold_follow_ups', crm.cold_enabled());
$$;

-- ─────────────────────────────────────────
-- 11.7 · Access
-- ─────────────────────────────────────────
DO $$
DECLARE t TEXT; fn RECORD;
BEGIN
  FOREACH t IN ARRAY ARRAY['outreach_suppressions', 'provider_events', 'provider_webhooks'] LOOP
    EXECUTE format('ALTER TABLE crm.%I ENABLE ROW LEVEL SECURITY', t);
    EXECUTE format('REVOKE ALL ON crm.%I FROM PUBLIC, anon, authenticated, service_role', t);
    EXECUTE format('GRANT SELECT ON crm.%I TO service_role', t);
  END LOOP;
  FOR fn IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p WHERE p.pronamespace = 'crm'::regnamespace
             AND p.proname = ANY (ARRAY['outreach_mismatch', 'outreach_sender_refused', 'outreach_sender_problem', 'outreach_sender_check', 'outreach_sender_status', 'outreach_reported', 'outreach_withdraw', 'outreach_other_sender',
                  'outreach_takes_over_from', 'save_outreach_sender', 'record_outreach_check', 'outreach_suppress', 'outreach_known_stop', 'outreach_stop_address', 'outreach_freemail', 'outreach_bind_approval', 'outreach_hold_send',
                  'outreach_bind_send', 'outreach_after_refusal', 'outreach_queue', 'outreach_reports', 'reserve_split_send', 'apply_provider_event', 'try_provider_event', 'receive_provider_event',
                  'reject_provider_event', 'run_provider_events', 'settle_provider_event', 'enter_provider_event']) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', fn.sig);
    IF fn.proname = ANY (ARRAY['outreach_sender_status', 'save_outreach_sender', 'record_outreach_check', 'outreach_queue', 'outreach_reports', 'reserve_split_send', 'receive_provider_event', 'reject_provider_event', 'run_provider_events', 'settle_provider_event', 'enter_provider_event']) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', fn.sig);
    END IF;
    IF fn.proname = 'outreach_queue' THEN EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn.sig); END IF;
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';

-- ═════════════════════════════════════════════════════════════════════════════
-- PART 12 · Who writes to buyers, and who owns a conversation
--
--   12.1 What each agent may write
--   12.2 One owner per conversation, and every change of owner on record
--   12.3 Drafts, approvals and sends are checked against both
--   12.4 Sender identities: format, version, purposes, last verification
--   12.5 Access
--
-- A sender identity, the permission to draft, the purpose of an email, the evidence about an address, the
-- approval of one text and the switch of the route are six separate things. None of them implies another.
-- Functions repeated from earlier parts replace them.
-- ═════════════════════════════════════════════════════════════════════════════

-- ─────────────────────────────────────────
-- 12.1 · What each agent may write
-- The same table as in the agent service (src/domain/permissions.ts). It is code and no setting, so an
-- identity or a switch cannot widen it.
-- ─────────────────────────────────────────
-- cold_outreach: first contact and its follow-ups. correspondence: people we are in touch with.
-- commercial_terms: price, discount, dates, scope. strategic: partnerships, executives, escalations.
CREATE OR REPLACE FUNCTION crm.agent_purposes(p_owner TEXT)
RETURNS TEXT[] LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_owner AND kind = 'agent' AND active) THEN '{}'::TEXT[]
              WHEN p_owner = 'raka' THEN ARRAY['cold_outreach', 'correspondence']
              WHEN p_owner = 'adrian' THEN ARRAY['correspondence', 'commercial_terms']
              WHEN p_owner = 'nadia' THEN ARRAY['correspondence', 'strategic']
              ELSE '{}'::TEXT[] END;
$$;

-- Repeats 11.1 on top of that table.
CREATE OR REPLACE FUNCTION crm.outreach_sender_refused(p_owner TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE WHEN 'cold_outreach' = ANY (crm.agent_purposes(p_owner)) THEN NULL
              WHEN NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_owner AND kind = 'agent' AND active) THEN 'not an active agent'
              WHEN p_owner = 'adrian' THEN 'answers interested buyers from the ordinary address and writes no cold emails'
              WHEN p_owner = 'nadia' THEN 'writes strategic correspondence from the ordinary address and no cold emails'
              ELSE 'has no permission to write to buyers' END;
$$;

-- Does this text promise a price, a discount, a date or a result? It looks at wording, so it can miss one; the
-- approver still reads every text. The agent service has the same list (src/domain/commitments.ts).
CREATE OR REPLACE FUNCTION crm.commits_terms(p_text TEXT)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE AS $$
  SELECT coalesce(bool_or(p_text ~* x), false) FROM unnest(ARRAY[
    '\m(price|pricing|priced|fee|fees|cost|costs|quote|quotation|rate|charge|offer|total|harga|biaya|tarif|penawaran)\M[^\n]{0,80}(\m(usd|sgd|idr|myr|aud|eur|gbp|rp|rm)\M\.?\s?|[$€£]\s?)\d',
    '(\m(usd|sgd|idr|myr|aud|eur|gbp|rp|rm)\M\.?\s?|[$€£]\s?)\d[^\n]{0,60}\m(price|fee|fees|cost|total|per (hour|day|month|project)|harga|biaya|per (jam|hari|bulan|proyek))\M',
    '\m(price|pricing|fee|fees|cost|costs|harga|biaya|tarif)\M[^\n]{0,60}\d[\d.,]*\s?(usd|sgd|idr|myr|aud|eur|gbp|juta|miliar|million)\M',
    '\m(discount|diskon|potongan)\M[^\n]{0,40}\d+\s?(%|percent|persen)', '\d+\s?(%|percent|persen)\s?(off|discount|reduction|diskon|potongan)\M',
    '\m(we|our team|scalejade|kami|tim kami)\M[^\n.?]{0,40}\m(deliver|complete|finish|launch|go live|hand over|menyelesaikan|selesaikan|menyerahkan|meluncurkan)\M[^\n.?]{0,60}\m(by|within|in|before|on|dalam|pada|sebelum)\M\s+(the end|akhir|q[1-4]\M|\d|(one|two|three|four|five|six|eight|ten|twelve|satu|dua|tiga|empat|lima|enam)\M|(january|february|march|april|may|june|july|august|september|october|november|december|januari|februari|maret|mei|juni|juli|agustus|oktober|desember)\M)',
    '\m(we|scalejade|kami)\M\s+(can\s+|will\s+|akan\s+|bisa\s+)?(guarantee|commit to|agree to|menjamin|menyepakati|menyetujui)\M']) x;
$$;

-- ─────────────────────────────────────────
-- 12.2 · One owner per conversation
-- The owner of the deal, or of the lead while there is no deal.
-- ─────────────────────────────────────────
CREATE OR REPLACE FUNCTION crm.conversation_deal(p_lead UUID)
RETURNS UUID LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT coalesce((SELECT deal_id FROM crm.leads WHERE id = crm.resolve_lead(p_lead)),
                  (SELECT id FROM crm.deals WHERE lead_id = crm.resolve_lead(p_lead) ORDER BY created_at DESC LIMIT 1));
$$;
CREATE OR REPLACE FUNCTION crm.conversation_owner(p_lead UUID, p_deal UUID)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT coalesce(
    (SELECT owner FROM crm.deals WHERE id = coalesce(p_deal, crm.conversation_deal(p_lead))),
    (SELECT owner FROM crm.leads WHERE id = crm.resolve_lead(coalesce(p_lead, (SELECT lead_id FROM crm.deals WHERE id = p_deal)))));
$$;

-- Why this team member may not make that change of owner (NULL = it may). People are not limited here.
CREATE OR REPLACE FUNCTION crm.owner_change_refused(p_actor TEXT, p_from TEXT, p_to TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE
    WHEN p_from IS NOT DISTINCT FROM p_to OR NOT EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_actor AND kind = 'agent') THEN NULL
    WHEN cardinality(crm.agent_purposes(p_to)) = 0 THEN 'only an active agent that writes to buyers can own a conversation'
    WHEN p_actor = 'nadia' THEN NULL
    WHEN p_actor = 'raka' AND p_to = 'adrian' AND coalesce(p_from, 'raka') = 'raka' THEN NULL
    WHEN p_actor = 'adrian' AND p_to = 'nadia' AND p_from = 'adrian' THEN NULL
    WHEN p_actor = 'raka' THEN 'raka hands his own conversations to adrian and changes no other owner'
    WHEN p_actor = 'adrian' THEN 'adrian hands his own conversations to nadia and changes no other owner'
    ELSE p_actor || ' does not change who owns a conversation' END;
$$;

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
  why      TEXT;
BEGIN
  PERFORM crm.assert_actor(p_actor);
  SELECT * INTO d FROM crm.deals WHERE id = p_deal_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deal not found' USING ERRCODE = 'no_data_found'; END IF;
  IF d.version <> p_expected_version THEN
    RAISE EXCEPTION 'version conflict: expected %, current %', p_expected_version, d.version
      USING ERRCODE = 'PT409';
  END IF;

  why := CASE WHEN p_patch ? 'owner' THEN crm.owner_change_refused(p_actor, d.owner, p_patch->>'owner') END;
  IF why IS NOT NULL THEN RAISE EXCEPTION '%', why USING ERRCODE = 'insufficient_privilege'; END IF;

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

-- A new owner writes their own text. What another agent still had open for this buyer is withdrawn, unless it is
-- just being sent. Cold emails have their own rules (9.4).
CREATE OR REPLACE FUNCTION crm.on_conversation_owner()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  -- Through JSON: the two tables do not have the same columns.
  v_lead UUID := CASE WHEN TG_TABLE_NAME = 'leads' THEN NEW.id ELSE (to_jsonb(NEW)->>'lead_id')::UUID END;
  v_deal UUID := CASE WHEN TG_TABLE_NAME = 'deals' THEN NEW.id ELSE (to_jsonb(NEW)->>'deal_id')::UUID END;
  v_ids  UUID[];
BEGIN
  IF NEW.owner IS NOT DISTINCT FROM OLD.owner THEN RETURN NULL; END IF;
  IF TG_TABLE_NAME = 'leads' THEN
    PERFORM crm.emit('lead.owner_changed', v_deal, v_lead, NEW.version, jsonb_build_object('from', OLD.owner, 'to', NEW.owner), NULL);
  END IF;
  -- With a deal, the owner of the lead decides nothing any more. A person who takes over may keep the drafts.
  IF crm.conversation_owner(v_lead, v_deal) IS DISTINCT FROM NEW.owner OR cardinality(crm.agent_purposes(NEW.owner)) = 0 THEN RETURN NULL; END IF;
  SELECT array_agg(d.id) INTO v_ids FROM crm.sales_drafts d JOIN crm.team_members m ON m.key = d.owner AND m.kind = 'agent'
   WHERE (d.lead_id = v_lead OR d.deal_id = v_deal) AND d.owner <> NEW.owner AND d.cold_thread_id IS NULL
     AND d.status IN ('draft', 'pending_approval', 'approved', 'changes_requested')
     AND NOT EXISTS (SELECT 1 FROM crm.draft_send_attempts a WHERE a.draft_id = d.id AND a.state IN ('reserved', 'uncertain'));
  UPDATE crm.approvals SET status = 'expired', expired_reason = 'the conversation moved to ' || NEW.owner WHERE draft_id = ANY (v_ids) AND status IN ('pending', 'approved');
  UPDATE crm.sales_drafts SET status = 'cancelled' WHERE id = ANY (v_ids);
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS leads_conversation_owner ON crm.leads;
CREATE TRIGGER leads_conversation_owner AFTER UPDATE OF owner ON crm.leads
  FOR EACH ROW EXECUTE FUNCTION crm.on_conversation_owner();
DROP TRIGGER IF EXISTS deals_conversation_owner ON crm.deals;
CREATE TRIGGER deals_conversation_owner AFTER UPDATE OF owner ON crm.deals
  FOR EACH ROW EXECUTE FUNCTION crm.on_conversation_owner();

-- Hands one conversation to another agent: { lead_id or deal_id, to, kind, reason }. One transaction changes the
-- owner, ends what is left of the cold outreach, moves the open follow-ups and records who had it before.
CREATE OR REPLACE FUNCTION crm.transfer_conversation(p JSONB, p_actor TEXT, p_initiator TEXT DEFAULT NULL, p_task_ref TEXT DEFAULT NULL)
RETURNS JSONB LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_lead UUID := crm.resolve_lead((p->>'lead_id')::UUID);
  v_deal UUID := (p->>'deal_id')::UUID;
  v_to   TEXT := p->>'to';
  v_kind TEXT := coalesce(p->>'kind', 'routine');
  v_from TEXT;
  v_stage TEXT;
  t      RECORD;
  why    TEXT;
BEGIN
  PERFORM crm.assert_actor(p_actor);
  IF length(trim(coalesce(p->>'reason', ''))) < 5 THEN RAISE EXCEPTION 'say why the conversation changes hands' USING ERRCODE = 'check_violation'; END IF;
  IF v_kind NOT IN ('routine', 'partnership', 'executive', 'high_value', 'escalation', 'requested') THEN RAISE EXCEPTION 'unknown kind of handover %', v_kind USING ERRCODE = 'check_violation'; END IF;
  v_deal := coalesce(v_deal, crm.conversation_deal(v_lead));
  SELECT coalesce(v_lead, crm.resolve_lead(lead_id)), stage INTO v_lead, v_stage FROM crm.deals WHERE id = v_deal FOR UPDATE;
  IF v_deal IS NULL THEN SELECT id INTO v_lead FROM crm.leads WHERE id = crm.resolve_lead((p->>'lead_id')::UUID) FOR UPDATE; END IF;
  IF v_stage IS NULL AND v_lead IS NULL THEN RAISE EXCEPTION 'conversation not found' USING ERRCODE = 'no_data_found'; END IF;
  IF v_stage IN ('Won', 'Lost') THEN RAISE EXCEPTION 'the deal is closed' USING ERRCODE = 'check_violation'; END IF;
  v_from := crm.conversation_owner(v_lead, v_deal);
  IF v_from IS NOT DISTINCT FROM v_to THEN
    RETURN jsonb_build_object('lead_id', v_lead, 'deal_id', v_deal, 'from', v_from, 'to', v_to, 'kind', v_kind, 'changed', false);
  END IF;
  why := CASE WHEN cardinality(crm.agent_purposes(v_to)) = 0 THEN 'only an active agent that writes to buyers can own a conversation' ELSE crm.owner_change_refused(p_actor, v_from, v_to) END;
  IF why IS NOT NULL THEN RAISE EXCEPTION '%', why USING ERRCODE = 'insufficient_privilege'; END IF;
  FOR t IN SELECT c.* FROM crm.cold_threads c WHERE c.status IN ('proposed', 'active', 'paused') AND c.owner <> v_to AND (c.lead_id = v_lead OR c.deal_id = v_deal) ORDER BY c.id LOOP
    -- Somebody who never answered is not a conversation yet, whoever asks for it.
    IF t.replied_at IS NULL THEN RAISE EXCEPTION 'this person has not answered yet; the cold emails stay with %', t.owner USING ERRCODE = 'check_violation'; END IF;
    PERFORM crm.cold_set_status(t.id, 'stopped', 'conversation', 'the conversation was handed to ' || v_to, p_actor);
  END LOOP;
  IF v_deal IS NOT NULL THEN UPDATE crm.deals SET owner = v_to WHERE id = v_deal; END IF;
  UPDATE crm.leads SET owner = v_to WHERE id = v_lead AND owner IS DISTINCT FROM v_to;
  UPDATE crm.follow_ups SET status = 'cancelled', status_reason = 'the conversation moved to ' || v_to
   WHERE owner = v_from AND kind = 'outreach' AND status IN ('open', 'paused') AND (lead_id = v_lead OR deal_id = v_deal);
  UPDATE crm.follow_ups SET owner = v_to
   WHERE owner = v_from AND kind <> 'outreach' AND status IN ('open', 'paused') AND cold_thread_id IS NULL AND (lead_id = v_lead OR deal_id = v_deal);
  INSERT INTO crm.audit_log (actor, initiator, task_ref, entity, entity_id, action, changes, reason)
  VALUES (p_actor, p_initiator, p_task_ref, CASE WHEN v_deal IS NULL THEN 'lead' ELSE 'deal' END, coalesce(v_deal, v_lead)::TEXT, 'handoff',
          jsonb_build_object('owner', jsonb_build_object('from', v_from, 'to', v_to), 'kind', v_kind), trim(p->>'reason'));
  RETURN jsonb_build_object('lead_id', v_lead, 'deal_id', v_deal, 'from', v_from, 'to', v_to, 'kind', v_kind, 'changed', true);
END;
$$;

-- Who had this conversation before, oldest first.
CREATE OR REPLACE FUNCTION crm.conversation_handoffs(p_lead UUID, p_deal UUID)
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT coalesce(jsonb_agg(jsonb_build_object('at', x.occurred_at, 'from', x.v_from, 'to', x.v_to, 'by', x.actor, 'kind', x.changes->>'kind', 'reason', x.reason) ORDER BY x.id), '[]') FROM (
    SELECT g.*, coalesce(g.changes->'owner'->>'from', g.changes->'before'->>'owner') AS v_from, coalesce(g.changes->'owner'->>'to', g.changes->'after'->>'owner') AS v_to
      FROM crm.audit_log g WHERE (g.entity, g.entity_id) IN (('lead', crm.resolve_lead(coalesce(p_lead, (SELECT lead_id FROM crm.deals WHERE id = p_deal)))::TEXT),
             ('deal', coalesce(p_deal, crm.conversation_deal(p_lead))::TEXT))
       AND (g.action = 'handoff' OR (g.action = 'update' AND g.changes->'before' ? 'owner'))) x
   WHERE x.v_from IS DISTINCT FROM x.v_to;
$$;

-- Repeats Part 5: a conversation Nadia has taken over stays with her, and a lead that changes hands is recorded.
CREATE OR REPLACE FUNCTION crm.on_activity_insert()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
  d         crm.deals%ROWTYPE;
  v_owner   TEXT;
  v_contact UUID := NEW.contact_id;
  v_from    TEXT;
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
      -- Adrian takes over, unless the conversation was handed to Nadia: a friendly answer does not undo that.
      v_from := crm.conversation_owner(NEW.lead_id, NEW.deal_id);
      v_owner := CASE WHEN v_from = 'nadia' THEN v_from ELSE coalesce(crm.member('adrian'), d.owner) END;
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
        IF FOUND THEN
          INSERT INTO crm.audit_log (actor, task_ref, entity, entity_id, action, changes, reason)
          VALUES ('system', NEW.task_ref, 'lead', NEW.lead_id::TEXT, 'handoff',
                  jsonb_build_object('owner', jsonb_build_object('from', v_from, 'to', v_owner)),
                  'positive buyer reply (activity ' || NEW.id || ')');
        END IF;
      END IF;
      UPDATE crm.follow_ups
         SET status = 'cancelled', status_reason = 'positive reply: conversation handed to ' || v_owner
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

-- ─────────────────────────────────────────
-- 12.3 · Drafts, approvals and sends
-- One function answers for all three moments, so an approval never outlives the permission behind it.
-- ─────────────────────────────────────────
-- An admin asked for this text themselves. The agent service passes that on; no agent can claim it.
ALTER TABLE crm.sales_drafts ADD COLUMN IF NOT EXISTS asked_by TEXT REFERENCES crm.team_members(key);
-- The signature the approver saw. NULL: asked for before this upgrade, or no signature was entered.
ALTER TABLE crm.approvals ADD COLUMN IF NOT EXISTS signature TEXT;

-- The approved signature of an agent, the same on every route.
CREATE OR REPLACE FUNCTION crm.agent_signature(p_owner TEXT)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT signature FROM crm.outreach_senders WHERE owner = p_owner AND signature IS NOT NULL ORDER BY (route_key = 'outreach') DESC, route_key LIMIT 1;
$$;
CREATE OR REPLACE FUNCTION crm.is_signed(p_body TEXT, p_signature TEXT)
RETURNS BOOLEAN LANGUAGE sql IMMUTABLE AS $$
  SELECT p_signature IS NULL OR position(regexp_replace(p_signature, '\s+', ' ', 'g') IN regexp_replace(p_body, '\s+', ' ', 'g')) > 0;
$$;

-- Why this revision may not be written, approved or sent by the agent it belongs to (NULL = it may).
CREATE OR REPLACE FUNCTION crm.draft_writer_problem(p_draft UUID, p_revision INTEGER)
RETURNS TEXT LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  d crm.sales_drafts%ROWTYPE;
  r crm.sales_draft_revisions%ROWTYPE;
  v_may  TEXT[];
  v_name TEXT;
  v_has  TEXT;
BEGIN
  SELECT * INTO d FROM crm.sales_drafts WHERE id = p_draft;
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = p_draft AND revision = p_revision;
  SELECT display_name INTO v_name FROM crm.team_members WHERE key = d.owner AND kind = 'agent';
  IF r.id IS NULL OR v_name IS NULL THEN RETURN NULL; END IF;      -- a person writes for themselves
  v_may := crm.agent_purposes(d.owner);
  IF cardinality(v_may) = 0 THEN RETURN v_name || ' has no permission to write to buyers'; END IF;
  -- An admin may change anything in a draft. An agent may not.
  IF EXISTS (SELECT 1 FROM crm.team_members WHERE key = r.created_by AND kind = 'agent') THEN
    IF r.created_by <> d.owner THEN RETURN r.created_by || ' does not write in the name of ' || d.owner; END IF;
    IF NOT 'commercial_terms' = ANY (v_may) AND coalesce(r.commercial_terms, 'null') NOT IN ('null', '{}') THEN RETURN v_name || ' does not draft commercial terms; Adrian does'; END IF;
    IF 'strategic' = ANY (v_may) AND crm.commits_terms(concat_ws(E'\n', r.subject, r.body)) THEN
      RETURN 'the text commits to a price, a discount, a date or a result; leave it out, or let Adrian draft the terms';
    END IF;
    SELECT min(x.display_name) INTO v_has FROM (SELECT display_name FROM crm.outreach_senders WHERE owner <> d.owner AND display_name IS NOT NULL
        UNION SELECT display_name FROM crm.team_members WHERE key <> d.owner) x
     -- Not the first line: that is a greeting, and buyers may share a name with us.
     WHERE EXISTS (SELECT 1 FROM regexp_split_to_table(trim(r.body, E' \t\r\n'), E'\n') WITH ORDINALITY l(line, n) WHERE n > 1 AND lower(trim(line, E' \t\r,.')) = lower(x.display_name));
    IF v_has IS NOT NULL THEN RETURN 'the text is signed with the name of ' || v_has; END IF;
  END IF;
  v_has := crm.conversation_owner(d.lead_id, d.deal_id);
  IF v_has <> d.owner AND cardinality(crm.agent_purposes(v_has)) > 0 THEN RETURN 'this conversation belongs to ' || v_has || '; it has to be handed over first'; END IF;
  -- The same person under another record. Raka's cold emails are looked after in 9.3.
  SELECT x.owner INTO v_has FROM crm.draft_send_attempts a JOIN crm.sales_drafts x ON x.id = a.draft_id
   WHERE r.channel = 'email' AND a.recipients && crm.draft_addresses(d.id, r.revision) AND a.state IN ('reserved', 'accepted', 'uncertain') AND a.checked_at > now() - interval '30 days'
     AND x.owner <> d.owner AND x.owner IN ('adrian', 'nadia') AND crm.conversation_owner(x.lead_id, x.deal_id) = x.owner LIMIT 1;
  IF v_has IS NOT NULL THEN RETURN v_has || ' is already in conversation with this person; it has to be handed over first'; END IF;
  IF 'strategic' = ANY (v_may) AND r.channel = 'email' AND d.asked_by IS NULL AND crm.outreach_purpose(d.id, r.revision) = 'prospecting' THEN
    RETURN 'nothing shows that this person was in contact with us. A first contact follows the rules for cold email and belongs to Raka, also when it is strategic';
  END IF;
  RETURN NULL;
END;
$$;

CREATE OR REPLACE FUNCTION crm.guard_draft_writer()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE why TEXT := crm.draft_writer_problem(NEW.draft_id, NEW.revision);
BEGIN
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot draft: %', why USING ERRCODE = 'check_violation'; END IF;
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS sales_draft_revisions_writer ON crm.sales_draft_revisions;
CREATE TRIGGER sales_draft_revisions_writer AFTER INSERT ON crm.sales_draft_revisions
  FOR EACH ROW EXECUTE FUNCTION crm.guard_draft_writer();

-- Runs after the other checks of an approval (triggers of one table run in the order of their names).
CREATE OR REPLACE FUNCTION crm.guard_approval_writer()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  v_owner TEXT := (SELECT owner FROM crm.sales_drafts WHERE id = NEW.draft_id);
  r crm.sales_draft_revisions%ROWTYPE;
  v_do CONSTANT TEXT := CASE TG_OP WHEN 'INSERT' THEN 'ask for approval' ELSE 'approve' END;
  why TEXT;
BEGIN
  IF NEW.draft_id IS NULL OR (TG_OP = 'UPDATE' AND (NEW.status = OLD.status OR NEW.status <> 'approved')) THEN RETURN NEW; END IF;
  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = NEW.draft_id AND revision = NEW.revision;
  why := crm.draft_writer_problem(NEW.draft_id, NEW.revision);
  IF TG_OP = 'INSERT' THEN
    IF NEW.requested_by NOT IN (v_owner, 'nadia') AND EXISTS (SELECT 1 FROM crm.team_members WHERE key = NEW.requested_by AND kind = 'agent') THEN why := NEW.requested_by || ' did not write this draft'; END IF;
    NEW.signature := CASE WHEN r.channel = 'email' THEN crm.agent_signature(v_owner) END;
    IF why IS NULL AND NOT crm.is_signed(r.body, NEW.signature) THEN why := 'the email is not signed as ' || replace(NEW.signature, E'\n', ' / '); END IF;
  ELSIF why IS NULL AND NEW.signature IS NOT NULL AND NEW.signature IS DISTINCT FROM crm.agent_signature(v_owner) THEN
    why := 'the signature changed since this was put up for approval; ask for approval again';
  END IF;
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot %: %', v_do, why USING ERRCODE = 'check_violation'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS approvals_writer ON crm.approvals;
CREATE TRIGGER approvals_writer BEFORE INSERT OR UPDATE OF status ON crm.approvals
  FOR EACH ROW EXECUTE FUNCTION crm.guard_approval_writer();

-- The last look before the email leaves: permission, owner and signature as they are now.
CREATE OR REPLACE FUNCTION crm.guard_send_writer()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  a crm.approvals%ROWTYPE;
  v_body TEXT;
  v_signature TEXT := crm.agent_signature((SELECT owner FROM crm.sales_drafts WHERE id = NEW.draft_id));
  why TEXT;
BEGIN
  IF NEW.state <> 'reserved' THEN RETURN NEW; END IF;
  SELECT * INTO a FROM crm.approvals WHERE draft_id = NEW.draft_id AND revision = NEW.revision AND status = 'approved' ORDER BY decided_at DESC LIMIT 1;
  SELECT body INTO v_body FROM crm.sales_draft_revisions WHERE draft_id = NEW.draft_id AND revision = NEW.revision;
  why := coalesce(crm.draft_writer_problem(NEW.draft_id, NEW.revision), CASE
    WHEN a.signature IS NOT NULL AND a.signature IS DISTINCT FROM v_signature THEN 'the signature changed after the approval; it needs a new one'
    WHEN NOT crm.is_signed(v_body, coalesce(a.signature, CASE WHEN NEW.purpose = 'prospecting' THEN v_signature END)) THEN 'the email does not carry the approved signature' END);
  IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot send: %', why USING ERRCODE = 'check_violation'; END IF;
  RETURN NEW;
END;
$$;
DROP TRIGGER IF EXISTS draft_send_attempts_writer ON crm.draft_send_attempts;
CREATE TRIGGER draft_send_attempts_writer BEFORE INSERT OR UPDATE OF checked_at ON crm.draft_send_attempts
  FOR EACH ROW EXECUTE FUNCTION crm.guard_send_writer();

-- Repeats 11.3 for every change of person, not only after a cold email: the agent this buyer heard from last, when
-- another one is about to write.
CREATE OR REPLACE FUNCTION crm.outreach_takes_over_from(p_owner TEXT, p_to TEXT[])
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT split_part(trim(m.display_name), ' ', 1)
    FROM (SELECT d.owner FROM crm.draft_send_attempts a JOIN crm.sales_drafts d ON d.id = a.draft_id
           WHERE a.state = 'accepted' AND a.recipients && p_to ORDER BY a.checked_at DESC LIMIT 1) x JOIN crm.team_members m ON m.key = x.owner AND m.kind = 'agent'
   WHERE x.owner <> p_owner AND EXISTS (SELECT 1 FROM crm.team_members WHERE key = p_owner AND kind = 'agent');
$$;

-- ─────────────────────────────────────────
-- 12.4 · Sender identities
-- ─────────────────────────────────────────
ALTER TABLE crm.outreach_senders ADD COLUMN IF NOT EXISTS version    INTEGER NOT NULL DEFAULT 1;
ALTER TABLE crm.outreach_senders ADD COLUMN IF NOT EXISTS updated_at TIMESTAMPTZ NOT NULL DEFAULT now();

CREATE OR REPLACE FUNCTION crm.outreach_sender_problem(r crm.outreach_routes, s crm.outreach_senders)
RETURNS TEXT LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT CASE
    WHEN r.purpose <> 'prospecting' THEN NULL
    WHEN r.inbox_mode = 'shared' AND s.reply_to IS DISTINCT FROM r.mailbox THEN 'with a shared inbox every reply address is that mailbox'
    WHEN r.smtp_host IS NOT NULL AND s.address = r.mailbox THEN 'the sender address and the receiving mailbox have to differ'
    WHEN s.address = ANY (r.reserved_addresses) THEN s.address || ' is reserved; no agent sends from it'
    WHEN split_part(s.address, '@', 2) <> r.sender_domain THEN 'a sender address is outside the verified sending domain'
    WHEN s.enabled AND crm.outreach_sender_refused(s.owner) IS NOT NULL THEN s.owner || ' cannot be switched on: ' || crm.outreach_sender_refused(s.owner)
    WHEN r.smtp_host IS NULL THEN NULL
    WHEN s.display_name IS NULL OR s.signature IS NULL THEN 'every sender needs the name and the signature the recipient sees'
    -- Nobody writes under the name of somebody else, and nobody passes for a person.
    WHEN m.kind IS DISTINCT FROM 'agent' THEN 'a sender belongs to one of the agents'
    WHEN lower(split_part(s.display_name, ' ', 1)) <> n.first THEN 'an agent writes under its own name, not as ' || s.display_name
    WHEN lower(s.signature) !~ ('\m' || n.first || '\M') THEN 'the signature does not carry the name of the agent'
    WHEN split_part(s.signature, E'\n', 1) <> s.display_name THEN 'the first line of the signature is the name the recipient sees: ' || s.display_name
    WHEN s.signature !~ '\mScaleJade\M' THEN 'the signature does not name ScaleJade'
    WHEN s.signature !~ '\mAI\M' THEN 'the signature has to say that this is an AI, for example “AI business development representative”'
  END FROM (SELECT 1) one LEFT JOIN crm.team_members m ON m.key = s.owner
    CROSS JOIN LATERAL (SELECT lower(split_part(trim(m.display_name), ' ', 1)) AS first) n;
$$;

-- Repeats 11.1: identities that did not change stay as they are, with their version.
CREATE OR REPLACE FUNCTION crm.save_outreach_route(p JSONB, p_actor TEXT)
RETURNS crm.outreach_routes LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
DECLARE
  b crm.outreach_routes%ROWTYPE;
  n crm.outreach_routes%ROWTYPE;
  r crm.outreach_routes%ROWTYPE;
  v_before JSONB;
  v_after JSONB;
  v_moved BOOLEAN;
  v_ordinary TEXT;
  why TEXT;
BEGIN
  PERFORM crm.outreach_require_admin(p_actor);
  SELECT * INTO b FROM crm.outreach_routes WHERE key = p->>'key' FOR UPDATE;
  IF b.key IS NULL THEN RAISE EXCEPTION 'route not found' USING ERRCODE = 'no_data_found'; END IF;
  SELECT coalesce(jsonb_agg(to_jsonb(s) - '{route_key,version,updated_at}'::TEXT[] ORDER BY address), '[]') INTO v_before FROM crm.outreach_senders s WHERE route_key = b.key;
  IF jsonb_typeof(p->'senders') = 'array' THEN
    DELETE FROM crm.outreach_senders s WHERE route_key = b.key AND NOT EXISTS (SELECT 1 FROM jsonb_array_elements(p->'senders') x WHERE x->>'owner' = s.owner AND lower(trim(x->>'address')) = s.address);
    IF EXISTS (SELECT 1 FROM jsonb_array_elements(p->'senders') x JOIN crm.outreach_senders s ON s.address = lower(trim(x->>'address')) AND s.route_key <> b.key)
       OR (SELECT count(*) <> count(DISTINCT lower(trim(x->>'address'))) FROM jsonb_array_elements(p->'senders') x) THEN
      RAISE EXCEPTION 'two senders cannot share one address' USING ERRCODE = 'unique_violation';
    END IF;
    INSERT INTO crm.outreach_senders (address, route_key, owner, reply_to, display_name, signature, enabled)
    SELECT lower(trim(x->>'address')), b.key, x->>'owner', lower(trim(coalesce(nullif(x->>'reply_to', ''), x->>'address'))), nullif(trim(x->>'display_name'), ''), nullif(trim(x->>'signature'), ''),
           coalesce((x->>'enabled')::BOOLEAN, true)
      FROM jsonb_array_elements(p->'senders') x
    ON CONFLICT (address) DO UPDATE SET reply_to = EXCLUDED.reply_to, display_name = EXCLUDED.display_name, signature = EXCLUDED.signature, enabled = EXCLUDED.enabled;
  END IF;
  n := b;
  IF p ? 'provider' THEN n.provider := nullif(trim(p->>'provider'), ''); END IF;
  IF p ? 'mailbox' THEN n.mailbox := nullif(lower(trim(p->>'mailbox')), ''); END IF;
  IF p ? 'smtp_host' THEN n.smtp_host := nullif(lower(trim(p->>'smtp_host')), ''); END IF;
  IF p ? 'sender_domain' THEN n.sender_domain := nullif(lower(trim(p->>'sender_domain')), ''); END IF;
  IF p ? 'inbound_provider' THEN n.inbound_provider := nullif(trim(p->>'inbound_provider'), ''); END IF;
  IF p ? 'inbox_mode' THEN n.inbox_mode := coalesce(nullif(p->>'inbox_mode', ''), 'dedicated'); END IF;
  IF jsonb_typeof(p->'reserved_addresses') = 'array' THEN n.reserved_addresses := ARRAY(SELECT lower(trim(x)) FROM jsonb_array_elements_text(p->'reserved_addresses') x WHERE trim(x) <> ''); END IF;
  IF n.inbox_mode = 'shared' AND jsonb_typeof(p->'senders') IS DISTINCT FROM 'array' THEN
    -- The identities move along with the domain and the mailbox. All of it needs new evidence anyway.
    UPDATE crm.outreach_senders SET reply_to = coalesce(n.mailbox, reply_to), address = CASE WHEN split_part(address, '@', 2) = b.sender_domain THEN split_part(address, '@', 1) || '@' || coalesce(n.sender_domain, b.sender_domain) ELSE address END
     WHERE route_key = b.key;
  END IF;
  SELECT coalesce(jsonb_agg(to_jsonb(s) - '{route_key,version,updated_at}'::TEXT[] ORDER BY address), '[]') INTO v_after FROM crm.outreach_senders s WHERE route_key = b.key;
  IF n.purpose = 'prospecting' THEN
    SELECT mailbox INTO v_ordinary FROM crm.outreach_routes WHERE key = 'correspondence';
    why := CASE
      WHEN coalesce(n.provider, '') ~* 'hostinger' OR coalesce(n.smtp_host, '') ~ '(hostinger|titan\.email)' THEN 'Hostinger may receive answers, but it never sends unsolicited email'
      WHEN n.smtp_host IS NOT NULL AND n.provider IS NULL THEN 'enter the provider that runs the sending server'
      WHEN n.smtp_host IS NOT NULL AND (n.provider ~* 'bulko') <> (n.smtp_host ~ '(^|\.)bulko\.io$') THEN 'the sending server does not belong to this provider'
      WHEN n.inbox_mode = 'shared' AND (n.smtp_host IS NULL OR n.inbound_provider IS NULL OR n.sender_domain IS NULL OR n.mailbox IS NULL) THEN 'a shared inbox needs the sending server, the sending domain, the receiving provider and the mailbox'
      WHEN n.inbox_mode = 'shared' AND v_ordinary IS NOT NULL AND v_ordinary <> n.mailbox THEN 'the shared inbox is not the mailbox of ordinary correspondence'
      WHEN n.inbox_mode = 'dedicated' AND v_ordinary = n.mailbox THEN 'this is the mailbox of ordinary correspondence; choose the shared inbox if you mean that'
      ELSE (SELECT min(crm.outreach_sender_problem(n, s)) FROM crm.outreach_senders s WHERE s.route_key = b.key)
    END;
    IF why IS NOT NULL THEN RAISE EXCEPTION 'cannot save this route: %', why USING ERRCODE = 'check_violation'; END IF;
  END IF;
  v_moved := v_before <> v_after OR (n.provider, n.mailbox, n.smtp_host, n.sender_domain, n.inbound_provider, n.inbox_mode)
             IS DISTINCT FROM (b.provider, b.mailbox, b.smtp_host, b.sender_domain, b.inbound_provider, b.inbox_mode);
  UPDATE crm.outreach_routes SET
    provider = n.provider, mailbox = n.mailbox, smtp_host = n.smtp_host, sender_domain = n.sender_domain, inbound_provider = n.inbound_provider, inbox_mode = n.inbox_mode, reserved_addresses = n.reserved_addresses,
    test_recipients = CASE WHEN jsonb_typeof(p->'test_recipients') = 'array' THEN ARRAY(SELECT lower(trim(x)) FROM jsonb_array_elements_text(p->'test_recipients') x) ELSE test_recipients END,
    daily_limit = coalesce((p->>'daily_limit')::INTEGER, daily_limit), min_gap_minutes = coalesce((p->>'min_gap_minutes')::INTEGER, min_gap_minutes),
    approval_days = coalesce((p->>'approval_days')::INTEGER, approval_days),
    version = version + v_moved::INTEGER, mode = CASE WHEN v_moved AND purpose = 'prospecting' THEN 'off' ELSE mode END,
    launched_by = CASE WHEN v_moved THEN NULL ELSE launched_by END, launched_at = CASE WHEN v_moved THEN NULL ELSE launched_at END,
    updated_by = p_actor, updated_at = now()
   WHERE key = b.key RETURNING * INTO r;
  IF v_moved THEN PERFORM crm.outreach_withdraw(b.key, NULL, 'the sending route changed'); END IF;
  PERFORM crm.outreach_log(p_actor, b.key, 'save_route', jsonb_build_object('before', to_jsonb(b), 'after', to_jsonb(r), 'senders', v_after, 'approvals_withdrawn', v_moved));
  RETURN r;
END;
$$;

CREATE OR REPLACE FUNCTION crm.on_sender_change()
RETURNS TRIGGER LANGUAGE plpgsql SECURITY DEFINER SET search_path = crm, pg_temp AS $$
BEGIN
  IF TG_WHEN = 'BEFORE' THEN
    NEW.version := CASE WHEN TG_OP = 'INSERT' THEN 1
      WHEN (OLD.address, OLD.reply_to, OLD.display_name, OLD.signature, OLD.enabled) IS DISTINCT FROM (NEW.address, NEW.reply_to, NEW.display_name, NEW.signature, NEW.enabled) THEN OLD.version + 1 ELSE OLD.version END;
    NEW.updated_at := CASE WHEN TG_OP = 'UPDATE' AND NEW.version = OLD.version THEN OLD.updated_at ELSE now() END;
    RETURN NEW;
  END IF;
  -- Ordinary email carries the same signature, so its open approvals were for the old one as well.
  WITH gone AS (UPDATE crm.approvals a SET status = 'expired', expired_reason = 'the signature changed' FROM crm.sales_drafts d
                 WHERE d.id = a.draft_id AND d.owner = NEW.owner AND d.status IN ('pending_approval', 'approved') AND a.status IN ('pending', 'approved') AND a.signature IS DISTINCT FROM NEW.signature AND a.signature IS NOT NULL RETURNING a.draft_id)
  UPDATE crm.sales_drafts SET status = 'draft' WHERE id IN (SELECT draft_id FROM gone);
  RETURN NULL;
END;
$$;
DROP TRIGGER IF EXISTS outreach_senders_version ON crm.outreach_senders;
CREATE TRIGGER outreach_senders_version BEFORE INSERT OR UPDATE ON crm.outreach_senders
  FOR EACH ROW EXECUTE FUNCTION crm.on_sender_change();
DROP TRIGGER IF EXISTS outreach_senders_signature ON crm.outreach_senders;
CREATE TRIGGER outreach_senders_signature AFTER UPDATE OF signature ON crm.outreach_senders
  FOR EACH ROW WHEN (OLD.signature IS DISTINCT FROM NEW.signature) EXECUTE FUNCTION crm.on_sender_change();

-- Repeats 11.1 with one answer per question: may the agent draft, for what, is the address verified and since
-- when, is it ready, and would anything leave from it right now.
CREATE OR REPLACE FUNCTION crm.outreach_sender_status(p_route TEXT)
RETURNS JSONB LANGUAGE sql STABLE SECURITY DEFINER SET search_path = crm, pg_temp AS $$
  SELECT coalesce(jsonb_agg(coalesce(to_jsonb(s), '{}') || jsonb_build_object('owner', m.key, 'name', m.display_name, 'role', m.title, 'purposes', to_jsonb(crm.agent_purposes(m.key)),
      'refused', crm.outreach_sender_refused(m.key), 'differs', q.differs, 'checks', q.checks, 'verified_at', q.verified_at,
      'verified', q.verified, 'ready', q.verified AND q.differs IS NULL AND s.enabled AND crm.outreach_sender_refused(m.key) IS NULL,
      'live', q.verified AND q.differs IS NULL AND s.enabled AND crm.outreach_sender_refused(m.key) IS NULL AND r.mode = 'live' AND r.paused_at IS NULL AND NOT EXISTS (SELECT 1 FROM crm.outreach_control WHERE paused_at IS NOT NULL),
      'sent', (SELECT count(*) FROM crm.draft_send_attempts a WHERE a.route_key = r.key AND a.state = 'accepted' AND lower(a.provider_account) = s.address)) ORDER BY coalesce(s.enabled, false) DESC, m.display_name), '[]')
    FROM crm.outreach_routes r JOIN crm.team_members m ON m.kind = 'agent' LEFT JOIN crm.outreach_senders s ON s.route_key = r.key AND s.owner = m.key
    CROSS JOIN LATERAL (SELECT crm.outreach_reported(r.key, m.key) AS setup, crm.outreach_sender_check(r.key, 'sender_identity', s.address) AS identity, crm.outreach_sender_check(r.key, 'direct_reply', s.address) AS direct) x
    CROSS JOIN LATERAL (SELECT CASE WHEN r.smtp_host IS NULL OR s.address IS NULL THEN NULL WHEN x.setup IS NULL THEN 'the agent service has not said how it is set up' ELSE 'the agent service has another ' || crm.outreach_mismatch(r.key, x.setup, s.owner) END AS differs,
        CASE WHEN r.smtp_host IS NOT NULL AND s.address IS NOT NULL THEN jsonb_build_object('sender_identity', x.identity, 'direct_reply', x.direct) END AS checks,
        s.address IS NOT NULL AND r.smtp_host IS NOT NULL AND x.identity IS NULL AND x.direct IS NULL AS verified,
        (SELECT max(c.checked_at) FROM crm.outreach_checks c WHERE c.route_key = r.key AND c.sender = s.address AND c.status = 'pass' AND c.basis <> 'simulated') AS verified_at) q
   WHERE r.key = p_route AND (m.active OR s.address IS NOT NULL);
$$;

-- `conversation_ownership`: this database records handovers and refuses a draft by anybody but the owner.
CREATE OR REPLACE FUNCTION crm.capabilities()
RETURNS JSONB LANGUAGE sql STABLE AS $$
  SELECT '{"draft_send_phases": true, "website_intake": true, "outreach_gate": true, "split_transport": true, "delivery_reports": true, "conversation_ownership": true}'::JSONB || jsonb_build_object('cold_follow_ups', crm.cold_enabled());
$$;

-- ─────────────────────────────────────────
-- 12.5 · Access
-- ─────────────────────────────────────────
DO $$
DECLARE fn RECORD;
BEGIN
  FOR fn IN SELECT p.oid::regprocedure AS sig, p.proname FROM pg_proc p WHERE p.pronamespace = 'crm'::regnamespace
             AND p.proname = ANY (ARRAY['agent_purposes', 'commits_terms', 'conversation_deal', 'conversation_owner', 'owner_change_refused', 'on_conversation_owner', 'transfer_conversation', 'conversation_handoffs',
                  'agent_signature', 'is_signed', 'draft_writer_problem', 'guard_draft_writer', 'guard_approval_writer', 'guard_send_writer', 'on_sender_change']) LOOP
    EXECUTE format('REVOKE ALL ON FUNCTION %s FROM PUBLIC, anon, authenticated, service_role', fn.sig);
    IF fn.proname = ANY (ARRAY['transfer_conversation', 'conversation_handoffs', 'owner_change_refused', 'conversation_owner']) THEN
      EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO service_role', fn.sig);
    END IF;
    -- change_deal and the activity trigger run with the rights of the person who is signed in.
    IF fn.proname = ANY (ARRAY['owner_change_refused', 'conversation_owner']) THEN EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO authenticated', fn.sig); END IF;
  END LOOP;
END $$;

NOTIFY pgrst, 'reload schema';
