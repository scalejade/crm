-- Release check for upgrades 004, 005 and 006. It only reads.
--
-- Run it in the SQL Editor right before 004 and again right after 006, and save both results.
--   keep   the value has to be the same both times: the upgrade changed no existing record
--   stop   has to be 0 (or 'ok') before you go on
--   look   for your information
-- The fingerprints leave out the columns that the upgrades add. A person or the website saving something
-- between the two runs also changes them, so keep the time between them short.
WITH prints AS (
  SELECT 'leads' AS name, count(*) AS n, md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) AS print FROM crm.leads t
  UNION ALL SELECT 'contacts', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) FROM crm.contacts t
  UNION ALL SELECT 'companies', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) FROM crm.companies t
  UNION ALL SELECT 'deals', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) FROM crm.deals t
  UNION ALL SELECT 'activities', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) FROM crm.activities t
  UNION ALL SELECT 'follow-ups', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) FROM crm.follow_ups t
  UNION ALL SELECT 'drafts', count(*), md5(coalesce(string_agg(md5((to_jsonb(t) - '{contact_basis,contact_basis_by,asked_by}'::TEXT[])::TEXT), '' ORDER BY t.id), '')) FROM crm.sales_drafts t
  UNION ALL SELECT 'draft texts', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) FROM crm.sales_draft_revisions t
  UNION ALL SELECT 'approvals', count(*), md5(coalesce(string_agg(md5((to_jsonb(t) - '{purpose,send_route,route_version,send_from,reply_to,send_to,from_name,send_via,signature}'::TEXT[])::TEXT), '' ORDER BY t.id), '')) FROM crm.approvals t
  UNION ALL SELECT 'send attempts', count(*), md5(coalesce(string_agg(md5((to_jsonb(t) - '{purpose,route_key,route_mode,gate_at,route_version,transport,delivery,delivery_at,delivery_code}'::TEXT[])::TEXT), '' ORDER BY t.id), '')) FROM crm.draft_send_attempts t
  UNION ALL SELECT 'cold threads', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.id), '')) FROM crm.cold_threads t
  UNION ALL SELECT 'team', count(*), md5(coalesce(string_agg(md5(to_jsonb(t)::TEXT), '' ORDER BY t.key), '')) FROM crm.team_members t
)
SELECT 'keep' AS what, name, n || ' · ' || left(print, 12) AS value FROM prints
UNION ALL SELECT 'stop', 'emails to check (sends without a clear ending)', count(*)::TEXT FROM crm.draft_send_attempts WHERE state IN ('reserved', 'uncertain')
UNION ALL SELECT 'stop', 'agents missing or switched off', coalesce(string_agg(k, ', '), 'ok') FROM unnest('{nadia,adrian,raka,clara,maya,daniel,victoria}'::TEXT[]) k
  WHERE NOT EXISTS (SELECT 1 FROM crm.team_members m WHERE m.key = k AND m.kind = 'agent' AND m.active)
UNION ALL SELECT 'stop', 'a person can approve in Lark', CASE WHEN count(*) > 0 THEN 'ok' ELSE 'nobody has approval rights and a Lark ID' END FROM crm.team_members WHERE can_approve AND active AND lark_user_id IS NOT NULL
UNION ALL SELECT 'look', 'what this database can do', crm.capabilities()::TEXT
UNION ALL SELECT 'look', 'cold email follow-ups', CASE WHEN crm.cold_enabled() THEN 'switched on' ELSE 'off' END
UNION ALL SELECT 'look', 'cold threads: ' || status, count(*)::TEXT FROM crm.cold_threads GROUP BY status
UNION ALL SELECT 'look', 'cold emails approved and not sent (need a new approval once outreach is live)', count(*)::TEXT FROM crm.sales_drafts WHERE cold_thread_id IS NOT NULL AND status = 'approved'
ORDER BY 1, 2;
