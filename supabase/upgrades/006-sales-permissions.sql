-- ═════════════════════════════════════════════════════════════════════════════
-- 006 · Sales permissions and conversation ownership (incremental upgrade)
--
-- Run after 005-split-transport.sql. A clean install only needs setup.sql, which contains the same
-- statements; tests/schema.test.mjs checks that both paths end in the same schema.
--
-- Additive and safe to re-run, in one transaction. It adds no table, two nullable columns and two with a
-- default, six triggers, and replaces nine functions of earlier parts. No existing record is changed.
--
-- What is different the moment it has run: only Raka, Adrian and Nadia may write drafts, each in their own
-- name; a draft is refused while another agent owns the conversation; an agent changes an owner only within
-- its role. Nothing here is switched on, and no sender identity is entered.
-- Re-running 001 to 005 afterwards restores their older functions: run this file again after them.
-- Order, dry run and rollback: docs/rollout-2027.md.
-- ═════════════════════════════════════════════════════════════════════════════
BEGIN;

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

COMMIT;
