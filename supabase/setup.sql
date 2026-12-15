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
CREATE UNIQUE INDEX IF NOT EXISTS leads_source_url_dedupe_idx
  ON crm.leads (user_id, source_url)
  WHERE source_url IS NOT NULL AND source_external_id IS NULL;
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
      USING ERRCODE = 'serialization_failure';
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
        USING ERRCODE = 'serialization_failure';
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
        USING ERRCODE = 'serialization_failure';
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
                   jsonb_build_object('source_name', NEW.source_name, 'source_type', NEW.source_type), NULL);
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
  d       crm.deals%ROWTYPE;
  v_owner TEXT;
BEGIN
  IF NEW.direction = 'inbound' AND NEW.kind IN ('email', 'whatsapp', 'call', 'meeting', 'other') THEN
    UPDATE crm.follow_ups
       SET status = 'paused',
           status_reason = 'buyer replied via ' || NEW.kind || ' at ' || NEW.occurred_at
     WHERE status = 'open' AND kind = 'outreach'
       AND ( (NEW.deal_id    IS NOT NULL AND deal_id    = NEW.deal_id)
          OR (NEW.lead_id    IS NOT NULL AND lead_id    = NEW.lead_id)
          OR (NEW.contact_id IS NOT NULL AND contact_id = NEW.contact_id) );

    IF NEW.buyer_signal = 'opt_out' AND NEW.contact_id IS NOT NULL THEN
      -- contacts_suppressed trigger cancels follow-ups and emits contact.suppressed
      UPDATE crm.contacts
         SET do_not_contact = true, dnc_scope = coalesce(dnc_scope, 'all'),
             dnc_reason = 'opt-out received (activity ' || NEW.id || ')', dnc_at = now()
       WHERE id = NEW.contact_id AND NOT do_not_contact;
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
                     jsonb_build_object('activity_id', NEW.id, 'channel', NEW.kind, 'buyer_signal', NEW.buyer_signal),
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
                           'forecast_status', 'closed_reason', 'value', 'currency', 'title', 'company_id', 'source'];
  k        TEXT;
  actor_m  crm.team_members%ROWTYPE;
BEGIN
  SELECT * INTO d FROM crm.deals WHERE id = p_deal_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'deal not found' USING ERRCODE = 'no_data_found'; END IF;
  IF d.version <> p_expected_version THEN
    RAISE EXCEPTION 'version conflict: expected %, current %', p_expected_version, d.version
      USING ERRCODE = 'serialization_failure';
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
    currency        = coalesce(p_patch->>'currency', currency),
    title           = coalesce(p_patch->>'title', title),
    company_id      = CASE WHEN p_patch ? 'company_id' THEN (p_patch->>'company_id')::UUID ELSE company_id END,
    source          = CASE WHEN p_patch ? 'source' THEN p_patch->>'source' ELSE source END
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
  r   crm.sales_draft_revisions%ROWTYPE;
  why TEXT;
  rec JSONB;
  cid UUID;
BEGIN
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

  SELECT * INTO r FROM crm.sales_draft_revisions WHERE draft_id = p_draft_id AND revision = p_revision;
  rec := r.recipients -> 0;
  cid := NULLIF(rec->>'contact_id', '')::UUID;

  UPDATE crm.sales_drafts SET status = 'sent', sent_at = coalesce(p_sent_at, now()), sent_revision = p_revision
   WHERE id = p_draft_id RETURNING * INTO d;

  INSERT INTO crm.activities (user_id, deal_id, lead_id, contact_id, kind, direction, visibility,
                              occurred_at, subject, body, provider, provider_account, provider_message_id, actor)
  VALUES (d.user_id, d.deal_id, d.lead_id, cid,
          CASE r.channel WHEN 'whatsapp' THEN 'whatsapp' WHEN 'email' THEN 'email' ELSE 'other' END,
          'outbound', 'delivered', d.sent_at, r.subject, r.body, 'manual', p_provider_account, p_provider_message_id, p_actor);

  UPDATE crm.follow_ups
     SET status = 'done', completion_evidence = 'draft ' || p_draft_id || ' revision ' || p_revision || ' sent at ' || d.sent_at
   WHERE draft_id = p_draft_id AND status IN ('open', 'paused');

  IF cid IS NOT NULL THEN UPDATE crm.contacts SET last_contacted_at = d.sent_at WHERE id = cid; END IF;

  PERFORM crm.emit('draft.sent', d.deal_id, d.lead_id, NULL,
                   jsonb_build_object('draft_id', d.id, 'revision', p_revision), NULL);
  INSERT INTO crm.audit_log (actor, entity, entity_id, action, changes)
  VALUES (p_actor, 'sales_draft', p_draft_id::TEXT, 'confirm_sent', jsonb_build_object('revision', p_revision));
  RETURN d;
END;
$$;

-- RPC: capture a lead with its evidence in one transaction. Deduplicates by
--   1. source + external id (or source URL), 2. opportunity key (company domain + project),
--   3. records merged away in duplicate review.
-- A matching lead gets the new evidence instead of a duplicate lead. `company` and
-- `contact` objects are matched by normalized domain / email or created.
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
BEGIN
  IF v_run IS NOT NULL THEN SELECT simulated INTO v_sim FROM crm.tool_runs WHERE id = v_run; END IF;

  -- Company: match by normalized domain, else create.
  IF c IS NOT NULL THEN
    v_domain := NULLIF(regexp_replace(lower(trim(coalesce(c->>'domain', ''))), '^(https?://)?(www\.)?([^/]+).*$', '\3'), '');
  END IF;
  IF v_company IS NULL AND v_domain IS NOT NULL THEN
    SELECT id INTO v_company FROM crm.companies WHERE normalized_domain = v_domain ORDER BY created_at LIMIT 1;
  END IF;
  IF v_company IS NULL AND nullif(c->>'name', '') IS NOT NULL THEN
    INSERT INTO crm.companies (name, domain, country, industry, size_range, user_id)
    VALUES (c->>'name', v_domain, c->>'country', c->>'industry', c->>'size', p_user)
    RETURNING id INTO v_company;
  END IF;
  IF v_domain IS NULL AND v_company IS NOT NULL THEN
    SELECT normalized_domain INTO v_domain FROM crm.companies WHERE id = v_company;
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

  -- Same opportunity = same company domain + same named project. Discovered prospects
  -- without a project are one opportunity per company (merged across sources); other
  -- sources without a project (listings, tenders, briefs) stay one lead per source record.
  IF v_opp IS NULL AND v_domain IS NOT NULL THEN
    IF nullif(trim(coalesce(p_lead->>'project', '')), '') IS NOT NULL THEN
      v_opp := v_domain || '|' || trim(both '-' FROM regexp_replace(lower(p_lead->>'project'), '[^a-z0-9]+', '-', 'g'));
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
     WHERE user_id = p_user AND source_url = v_url AND source_external_id IS NULL;
  END IF;
  IF v_id IS NULL AND v_opp IS NOT NULL THEN
    SELECT id INTO v_id FROM crm.leads WHERE user_id = p_user AND opportunity_key = v_opp;
  END IF;
  -- A lead merged away in duplicate review still resolves to the lead it was merged into.
  IF v_id IS NULL AND (v_ext IS NOT NULL OR v_url IS NOT NULL) THEN
    SELECT kept_id INTO v_id FROM crm.record_aliases
     WHERE entity = 'lead' AND snapshot->>'user_id' = p_user::TEXT
       AND ( (v_ext IS NOT NULL AND snapshot->>'source_name' = p_lead->>'source_name' AND snapshot->>'source_external_id' = v_ext)
          OR (v_ext IS NULL AND snapshot->>'source_url' = v_url) )
     LIMIT 1;
  END IF;

  IF v_id IS NULL THEN
    INSERT INTO crm.leads (
      user_id, title, company_id, contact_id, owner, source_type, source_name, source_external_id,
      source_url, source_published_at, captured_at, source_excerpt, source_owner, project, geography,
      buyer_role, vendor_intent, technical_fit, procurement_route, eligibility, deadline_at, unknowns,
      decision, decision_reason, status, origin, opportunity_key, company_size, decision_maker_name,
      buying_signals, inferred_needs, relevant_service, qualification_score, score_reasoning,
      recommended_action, prospecting_run_id, tool_run_id)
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
      p_lead->>'recommended_action', NULLIF(p_lead->>'prospecting_run_id', '')::UUID, v_run)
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
  SELECT * INTO l FROM crm.leads WHERE id = p_lead_id FOR UPDATE;
  IF NOT FOUND THEN RAISE EXCEPTION 'lead not found' USING ERRCODE = 'no_data_found'; END IF;
  IF l.version <> p_expected_version THEN
    RAISE EXCEPTION 'version conflict: expected %, current %', p_expected_version, l.version
      USING ERRCODE = 'serialization_failure';
  END IF;
  IF l.deal_id IS NOT NULL THEN
    SELECT * INTO d FROM crm.deals WHERE id = l.deal_id;
    RETURN d;                                   -- already converted: idempotent
  END IF;

  INSERT INTO crm.deals (title, value, stage, notes, contact_id, user_id, company_id, owner, currency,
                         source, lead_id, next_action, next_review_at)
  VALUES (coalesce(p_deal->>'title', l.title), coalesce((p_deal->>'value')::NUMERIC, 0),
          coalesce(p_deal->>'stage', CASE WHEN l.source_type IN ('inbound', 'referral') OR l.vendor_intent = 'explicit'
                                          THEN 'Discovery' ELSE 'Qualified' END),
          p_deal->>'notes', l.contact_id, l.user_id, l.company_id,
          coalesce(p_deal->>'owner', l.owner, crm.member(p_actor)), coalesce(p_deal->>'currency', 'USD'),
          l.source_name, l.id, p_deal->>'next_action', (p_deal->>'next_review_at')::TIMESTAMPTZ)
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
      UPDATE crm.leads k SET deal_id = coalesce(k.deal_id, d.deal_id)
        FROM crm.leads d WHERE k.id = p_keep AND d.id = v_drop;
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
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title,
                                               'currency', d.currency, 'value', d.value)), '[]') INTO rows
    FROM crm.deals d WHERE d.stage = 'Won' AND d.stage_changed_at BETWEEN f AND t;
  out := out || jsonb_build_object('wins', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows,
    'value_by_currency', (SELECT coalesce(jsonb_object_agg(currency, total), '{}') FROM (
        SELECT currency, sum(value) total FROM crm.deals WHERE stage = 'Won' AND stage_changed_at BETWEEN f AND t GROUP BY currency) x)));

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
  SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'deal', 'id', d.id, 'label', d.title,
                                               'currency', d.currency, 'value', d.value)), '[]') INTO rows
    FROM crm.deals d WHERE d.stage NOT IN ('Won', 'Lost') AND d.forecast_status = 'active';
  out := out || jsonb_build_object('open_pipeline', jsonb_build_object('count', jsonb_array_length(rows), 'records', rows,
    'value_by_currency', (SELECT coalesce(jsonb_object_agg(currency, total), '{}') FROM (
        SELECT currency, sum(value) total FROM crm.deals
         WHERE stage NOT IN ('Won', 'Lost') AND forecast_status = 'active' GROUP BY currency) x)));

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
