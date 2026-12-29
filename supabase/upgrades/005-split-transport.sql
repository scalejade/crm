-- ═════════════════════════════════════════════════════════════════════════════
-- 005 · Split transport (incremental upgrade)
--
-- Run after 004-outreach-readiness.sql. A clean install only needs setup.sql, which contains the same
-- statements; tests/schema.test.mjs checks that both paths end in the same schema.
--
-- Additive and safe to re-run, in one transaction. It adds three tables, nineteen nullable columns and three
-- with a default, five triggers, and replaces ten functions of 003 and 004. No existing record is changed.
--
-- What is different the moment it has run: the older mailer refuses an address the CRM does not know, also
-- when a person presses send. An outreach route keeps its mode and its settings; naming a sending server
-- turns it into a split route, which switches it off and needs an agent service from this release.
-- Re-running 003 or 004 afterwards restores their older functions: run this file again after them.
-- Order, dry run and rollback: docs/rollout-2027.md.
-- ═════════════════════════════════════════════════════════════════════════════
BEGIN;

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

COMMIT;
