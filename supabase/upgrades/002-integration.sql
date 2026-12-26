-- ═════════════════════════════════════════════════════════════════════════════
-- 002 · Integration with the agent service and the website (incremental upgrade)
--
-- Run after 001-commercial-crm.sql. A clean install only needs setup.sql, which contains the
-- same statements; tests/schema.test.mjs checks that both paths end in the same schema.
--
-- Additive and safe to re-run, in one transaction. It adds two tables and one column, replaces
-- one unique index (a listing page may now hold two named projects) and updates the functions
-- below. No existing row is changed. It switches nothing on: no email, form or schedule starts
-- because of it. Order and rollback: docs/rollout-2027.md.
-- ═════════════════════════════════════════════════════════════════════════════
BEGIN;

-- ─────────────────────────────────────────
-- Existing functions, updated
-- ─────────────────────────────────────────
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

CREATE OR REPLACE FUNCTION crm.on_lead_insert()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
  PERFORM crm.emit('lead.created', NULL, NEW.id, NEW.version,
                   jsonb_build_object('source_name', NEW.source_name, 'source_type', NEW.source_type, 'owner', NEW.owner,
                                      'contact_suppressed', coalesce((SELECT do_not_contact FROM crm.contacts WHERE id = NEW.contact_id), false)), NULL);
  RETURN NEW;
END;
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

COMMIT;
