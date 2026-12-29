-- Run after 005. It only reads. Every row has to say ok.
SELECT name, CASE WHEN good THEN 'ok' ELSE 'WRONG: stop here' END AS result FROM (VALUES
  ('both upgrades are in place', (SELECT c->>'outreach_gate' = 'true' AND c->>'split_transport' = 'true' AND c->>'delivery_reports' = 'true' FROM crm.capabilities() c)),
  ('ordinary email is allowed', (SELECT count(*) = 1 FROM crm.outreach_routes WHERE key = 'correspondence' AND mode = 'live' AND paused_at IS NULL)),
  ('cold outreach is off', NOT EXISTS (SELECT 1 FROM crm.outreach_routes WHERE purpose = 'prospecting' AND mode <> 'off')),
  ('no sending provider is entered', NOT EXISTS (SELECT 1 FROM crm.outreach_routes WHERE smtp_host IS NOT NULL)),
  ('first drafts are not prepared by themselves', (SELECT NOT draft_preparation FROM crm.outreach_control)),
  ('no country is released for cold email', NOT EXISTS (SELECT 1 FROM crm.outreach_markets WHERE status = 'allowed')),
  ('no provider reports yet', NOT EXISTS (SELECT 1 FROM crm.provider_events)),
  ('visitors without a login read nothing', NOT has_table_privilege('anon', 'crm.outreach_routes', 'SELECT') AND NOT has_table_privilege('anon', 'crm.provider_events', 'SELECT'))
) AS checks(name, good);
