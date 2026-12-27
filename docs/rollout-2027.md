# Rollout: commercial CRM and integration

Steps for the operator. Nothing here has been run on production.

## What changes

- New columns on `leads`, `deals` and `activities`, all optional.
- `deals.value` and `deals.currency` can be empty. New deals no longer start at 0 USD.
- New tables for partners, contracts, invoices, receipts, earned revenue, costs, hours and capacity. The financial ones can be read
  only by signed-in admins and written only through functions that check for an admin.
- Two more tables: website enquiries, and attempts to send an approved email.
- New routes for the agent service and the website. None of them starts anything until you set its token or switch.
- Only a signed-in person can convert a lead. Daniel and Victoria can call only the routes their work needs.
- A signed-in user can no longer act as another team member through database functions.

Existing ids, versions, evidence, history, approvals, assignments and suppressions stay as they are.

## 1. Before the release

1. **Stop the agent service first**: `/pause` in Lark, then `MAIL_ENABLED=false`, `TOOLS_MODE=off` and `PROSPECTING_ENABLED=false`.
   Leave the website's `CRM_INTAKE_ENABLED` at `false`.
2. **Back up the database**, and restore the backup to a separate project to prove that it works.
3. **Record the pipeline as it is now**, in the SQL Editor. Save the results.

   ```sql
   SELECT currency, stage, forecast_status, count(*) AS deals, sum(value) AS total,
          count(*) FILTER (WHERE value = 0) AS zero_value
     FROM crm.deals GROUP BY 1, 2, 3 ORDER BY 1, 2, 3;
   SELECT count(*) FROM crm.leads;
   SELECT count(*) FROM crm.activities;
   ```

4. **Rehearse on the restored copy**: run both upgrades there first and compare the numbers.
5. Run the tests: `npm test`. They use an in-memory database.

## 2. Release, in this order

1. Run [`supabase/upgrades/001-commercial-crm.sql`](../supabase/upgrades/001-commercial-crm.sql) in the SQL Editor. It is one transaction:
   if anything fails, nothing changes. It is safe to run again. A new installation runs `supabase/setup.sql` instead.
2. Run [`supabase/upgrades/002-integration.sql`](../supabase/upgrades/002-integration.sql) the same way. It needs 001.
3. Check the result before you deploy:

   ```sql
   SELECT currency, stage, forecast_status, count(*) AS deals, sum(value) AS total,
          count(*) FILTER (WHERE value = 0) AS zero_value
     FROM crm.deals GROUP BY 1, 2, 3 ORDER BY 1, 2, 3;                    -- same as before
   SELECT count(*) FROM crm.deals WHERE value_review;                     -- the zeros to review
   SELECT crm.capabilities();                                             -- {"draft_send_phases": true}
   SELECT key, kind, active, can_approve, lark_user_id IS NOT NULL AS lark FROM crm.team_members ORDER BY kind, key;
   SELECT has_table_privilege('service_role', 'crm.contracts', 'SELECT'), -- false
          has_table_privilege('anon', 'crm.contracts', 'SELECT');         -- false
   ```

   The team list must show all seven agents as active, and the approver with the key the agent service uses
   (`bisma.crmKey` in its `config/team.json`) and a Lark ID.
4. Deploy the CRM. The previous version also works with the upgraded database, so there is no rush between these steps.
5. Sign in as an admin and as an ordinary member. The member must not see Finance or Capacity.
6. Deploy the agent service with mail, tools and prospecting still off. Follow its `docs/operations.md`.
7. Set `CRM_REQUIRE_DRAFT_SEND_PHASES=true` and redeploy the CRM. From then on it refuses the older one-step email sender.
8. Deploy the website with the form still off.

These settings keep the agents quiet, so no search runs yet. The [operator guide](./operator-guide.md#switch-the-agent-service-to-pilot-mode)
lists what to change when the pilot starts.

### Switch on the website form

1. Create a token with `openssl rand -hex 32`. It must differ from every other token.
2. Set it as `CRM_WEBSITE_INTAKE_TOKEN` in the CRM and redeploy.
3. Check it from your own computer. The first call must answer `422` and the second `401`:

   ```bash
   curl -sS -o /dev/null -w '%{http_code}\n' -X POST "$CRM/api/v1/intake/website/" -H "Authorization: Bearer $TOKEN" -H 'Content-Type: application/json' -d '{}'
   curl -sS -o /dev/null -w '%{http_code}\n' "$CRM/api/v1/leads/" -H "Authorization: Bearer $TOKEN" -H 'X-Actor: adrian'
   ```

4. On the website set `CRM_INTAKE_URL`, `CRM_INTAKE_TOKEN` (the same token) and `CRM_INTAKE_ENABLED=true`, then redeploy.
5. Send one enquiry yourself. It must appear once in the Inbox. Mark the lead as skipped afterwards.

## 3. After the release

1. **Compare the totals.** Priced totals per currency must match the numbers you saved. Deals saved as 0 are now shown
   as unpriced and are in no total. That changes counts, not sums.
2. **Review the zeros.** In the Pipeline, choose *Fee recorded as 0*. For each deal, enter the fee or save it as Unpriced.
   The upgrade keeps the 0 until you decide.
3. **Classify by hand**, starting with open deals: buyer type, buyer's country, service and how you found it. Leave
   unknowns empty. Don't derive a country from a currency. Old records work without classification.
4. **Enter the business settings**: the annual target, the founders and their hours. They are deliberately not in the SQL files.
5. **Record current contracts** and their invoices and payments. Check the total collected against the bank statement.
6. **Run the pilot** in the [operator guide](./operator-guide.md) and review it before activating more searches.

## Cold email follow-ups (upgrade 003)

A separate, later release. It needs 001 and 002, and it stays off until step 7. Nothing here has been run on production.

### Release, in this order

1. `/pause` in Lark and back up the database. Rehearse steps 2 and 3 on the restored copy.
2. Run [`supabase/upgrades/003-cold-follow-ups.sql`](../supabase/upgrades/003-cold-follow-ups.sql) in the SQL Editor. It is one transaction and safe to run
   again. **If you ever run 001 or 002 again, run 003 after them**: they put back older versions of two functions.
3. Check:

   ```sql
   SELECT crm.capabilities();                          -- {"cold_follow_ups": false, "draft_send_phases": true}
   SELECT enabled, approver_key FROM crm.cold_settings; -- false
   SELECT count(*) FROM crm.cold_threads;               -- 0: nobody was enrolled
   ```

4. Deploy the CRM, then the agent service with `COLD_FOLLOW_UPS_ENABLED=false`. Send `/resume`. Everything works as before.
5. **Dry run** on a copy of the database, never on production:
   - Point a test CRM and a test agent service with a test mailbox at the copy, and make every contact there fictional.
   - Enter a calendar, switch the feature on, mark one draft to your own second address as cold, confirm it and approve it.
   - Move the date with `UPDATE crm.cold_threads SET next_at = now() WHERE id = '…';` to see the follow-up, the review and archiving on one day.
   - Answer one email normally and one with "no". Look at both threads.
6. Work through [Before you switch cold email on](./operator-guide.md#before-you-switch-cold-email-on).
7. In production: set `MAIL_ENABLED=true` and `COLD_FOLLOW_UPS_ENABLED=true` in the agent service and restart it. Then an admin chooses the approver and
   presses **Switch on** in Settings → Cold email. Both switches are needed.
8. Mark a few first emails as cold and look at them every day for the first two weeks. Start the pilot later, for one kind of buyer.

Switching on adds nobody. Emails sent before it stay ordinary emails and get no follow-ups.

### Switches

| Switch | Off means |
|---|---|
| Settings → Cold email | Nothing is planned, drafted, approved or sent. Answers and opt-outs are still recorded. |
| `COLD_FOLLOW_UPS_ENABLED` (agent service) | No follow-up is prepared. First emails are ordinary drafts. |
| `/pause` in Lark | Approved emails wait |
| Hold on a country's calendar | Nothing goes to that country |

### Going back

1. Press **Switch off** in Settings. This stops it at once, also for approved emails.
2. Set `COLD_FOLLOW_UPS_ENABLED=false` and restart the agent service.
3. Settle *Emails to check* in the Inbox. If you also go back to an older version of the CRM or the agent service, stop every open cold thread first. The older CRM
   doesn't show them, and shows their drafts as ordinary ones.
4. Keep the new tables and columns. They hold opt-outs, sent emails and the history of decisions.

## Going back

Stop first, then go back:

- `/pause` in Lark and `MAIL_ENABLED=false` in the agent service.
- `CRM_INTAKE_ENABLED=false` on the website, then redeploy it. Visitors see the email address and the calendar again.
- Settle everything under *Emails to check* in the Inbox. The previous CRM version doesn't show that section.
- Never switch the older one-step email sender back on. Keep `MAIL_ENABLED=false` on an older agent service.

Then:

1. Redeploy the previous version of the CRM. It ignores the new columns and tables.
2. To stop new financial entries while you investigate:

   ```sql
   REVOKE EXECUTE ON FUNCTION crm.create_contract(UUID, JSONB), crm.create_invoice(UUID, JSONB),
     crm.record_receipt(UUID, JSONB), crm.confirm_earned(UUID, JSONB) FROM authenticated;
   ```

   Running the upgrade file again restores the permission.
3. **Keep the new tables and columns.** Never drop contracts, invoices, receipts, earned revenue, website enquiries or send
   attempts to undo a release: they are the record you reconcile against. Restore the backup only if existing data was damaged, and export the new
   financial tables first.

**One known limit of the previous version:** it shows an unpriced deal as 0 US dollars. If you go back, don't edit fees there.
