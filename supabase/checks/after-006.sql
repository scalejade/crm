-- Run after 006. It only reads. Every row has to say ok, except the last one, which may name emails to look at.
SELECT name, CASE WHEN good THEN 'ok' ELSE 'WRONG: stop here' END AS result FROM (VALUES
  ('all three upgrades are in place', (SELECT c->>'outreach_gate' = 'true' AND c->>'split_transport' = 'true' AND c->>'delivery_reports' = 'true' AND c->>'conversation_ownership' = 'true' FROM crm.capabilities() c)),
  ('ordinary email is allowed', (SELECT count(*) = 1 FROM crm.outreach_routes WHERE key = 'correspondence' AND mode = 'live' AND paused_at IS NULL)),
  ('cold outreach is off', NOT EXISTS (SELECT 1 FROM crm.outreach_routes WHERE purpose = 'prospecting' AND mode <> 'off')),
  ('no sending provider is entered', NOT EXISTS (SELECT 1 FROM crm.outreach_routes WHERE smtp_host IS NOT NULL)),
  ('first drafts are not prepared by themselves', (SELECT NOT draft_preparation FROM crm.outreach_control)),
  ('no country is released for cold email', NOT EXISTS (SELECT 1 FROM crm.outreach_markets WHERE status = 'allowed')),
  ('no provider reports yet', NOT EXISTS (SELECT 1 FROM crm.provider_events)),
  ('only Raka, Adrian and Nadia write to buyers', (SELECT string_agg(key, ',' ORDER BY key) = 'adrian,nadia,raka' FROM crm.team_members WHERE kind = 'agent' AND cardinality(crm.agent_purposes(key)) > 0)),
  ('no sender identity is entered yet', NOT EXISTS (SELECT 1 FROM crm.outreach_senders)),
  ('visitors without a login read nothing', NOT has_table_privilege('anon', 'crm.outreach_routes', 'SELECT') AND NOT has_table_privilege('anon', 'crm.provider_events', 'SELECT'))
) AS checks(name, good)
UNION ALL
-- Written before the rule of one owner per conversation. They stay as they are, and the CRM refuses to send them.
SELECT 'open emails that the new rules hold back', CASE WHEN count(*) = 0 THEN 'ok' ELSE 'look: ' || string_agg(format('%s (%s): %s', d.id, d.owner, crm.draft_writer_problem(d.id, d.current_revision)), '; ' ORDER BY d.id) END
  FROM crm.sales_drafts d WHERE d.status IN ('pending_approval', 'approved') AND crm.draft_writer_problem(d.id, d.current_revision) IS NOT NULL;
