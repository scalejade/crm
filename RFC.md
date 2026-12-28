# RFC 001 — ScaleJade commercial CRM

**Status** Proposed for implementation by Claude

**Owner** Bisma Khomeini · **Planning year** 2027

**Scope** CRM application, database, v1 contracts, documentation and tests

## 1. Decision

Keep one CRM and one deal lifecycle. Give Bisma a daily view of the three actions most likely to move paid work forward. Let him compare domestic enterprise sales, technology partnerships and overseas projects, then follow the money from a signed order through delivery and collection.

> Engineering the systems behind critical business operations.

ScaleJade is an independent engineering firm operating from Jakarta and Singapore. A bank commissioning a monitoring platform and a Singapore agency commissioning a single API integration should both fit this system. A small paid assignment can lead to repeat work. Keep its economics visible separately from larger contracts.

### Implementation brief

Read the [shared integration contract](../INTEGRATION-RFC.md) first. CRM owns the API and data model consumed by agents and website. Follow shared sections 2–6 for field keys, caller scopes, event semantics and release order. Preserve work already in progress, including [commercial keys](lib/commercial.ts), funnel reporting, channel support, finance permissions, upgrades and tests. Verify current behavior before adding anything.

Read [CLAUDE.md](CLAUDE.md), [AGENTS.md](AGENTS.md) and the relevant installed Next.js guides under `node_modules/next/dist/docs/` before writing code. Inspect the working tree and preserve unrelated edits. The [agents RFC](../agents/RFC.md) and [website RFC](../official-website/RFC.md) describe related proposals. This document is self-contained. Avoid runtime dependencies on sibling repositories.

Implement in the order below, with independently reviewable changes. Include the integration requirements in section 6 in phases 0–1, before switching the consuming applications. If asked to implement the full RFC, continue through all phases. If asked for an MVP, deliver phases 0 and 1. Keep existing workflows usable after each phase.

| Phase | Deliverable | Completion criterion |
|---|---|---|
| 0 · Pilot | Operator guide and safe prospecting configuration | Bisma can run a small pilot without duplicate searches or paid tools. |
| 1 · Sales | Qualification, three pipeline views, daily overview, channel reporting and attribution | A lead can be followed from evidence to a real buyer reply, decision and win. |
| 2 · Money | Estimate calculator, contracts, milestones, invoices, receipts and earned revenue | Bisma can reconcile the annual target and upcoming collections to individual records. |
| 3 · Relationships and capacity | Partner history, repeat business, founder workloads and deeper reporting | Bisma can evaluate another assignment against available hours, funding and partner history. |

Keep implementation local. Leave deployments, production migrations, live record edits, profile activation, agent runs, external messages and paid calls to the operator. Do not modify the agents or website repositories. Report changed files, checks, outstanding limitations and rollout steps.

### Internal planning assumptions

- Target **Rp6 billion in earned services revenue** for 2027. Exclude product revenue. Use configurable annual goals and reporting currency. Keep business figures out of public API examples and production seeds.
- BI has two potential projects, PBBI and Advertising Monitoring. The combined estimate is Rp600 million. The split is unknown. Keep separate opportunity records and show the combined estimate once in a planning scenario, outside actual totals. Never assign Rp600 million to each deal or invent a split.
- The remaining target would be Rp5.4 billion if the full BI estimate were earned and no other revenue had been earned. ISEI is uncertain and TaxSavy pricing is unresolved. Include neither in committed business without new evidence. Preserve existing deal history.
- Bisma owns sales. Three part-time founders each have roughly 20–30 hours per week across all work. The initial growth budget is US$1,000 total. Only plan additional delivery capacity against funded work.

## 2. Phase 0 — Run a focused pilot

Document the pilot in an operator guide. The current [profile defaults](supabase/setup.sql) are active, 100 discoveries and 20 qualifications on weekdays. These are schema defaults. Verify actual settings separately before any live pilot.

1. Inventory existing CRM profiles and Nadia's agent-owned objectives. Use one scheduler per search. Use the admin integrations overview or the read-only profile API in section 6 for inspection. Polling `GET /prospecting/assignments` can queue work. Pause superseded objectives and check queued runs before enabling a recurring profile.
2. Offer an explicitly selected, initially paused pilot configuration using the existing [profile fields](lib/integrations/profile-config.ts). Leave existing profiles and legacy API defaults untouched. Treat three results as a limit in the operator brief. A discovery goal alone does not enforce a hard cap.
   Use the shared service keys in [pilot templates](lib/integrations/pilot.ts) and new profile writes. Normalize existing display labels on read. Confirm the values survive agent profile ingestion.
3. On separate days, request up to three Indonesian integrator opportunities with public evidence of a non-BI work package, then up to three overseas remote assignments. Start with Singapore and Malaysia, then Australia and the US. Keep marketplace and tender submissions on the prescribed channel.
4. Begin with paid tools and mail delivery disabled. For a ten-working-day pilot, budget seven weekly sales hours for domestic work and three for overseas work. Record research time, credible approaches, replies and reasons for rejection. Aim for at least three credible approaches among the first six candidates. If too few qualify, revisit sources. If suitable buyers never reply, check delivery and messaging before increasing volume.

The operator can begin this pilot with existing CRM functionality. No additional agents or scheduled jobs are needed.

## 3. Phase 1 — Make opportunities comparable

### Commercial fields

Use optional structured fields at capture and progressive prompts during qualification. Reuse current owner, company, evidence, geography, source, eligibility, deadline, assessment and follow-up data. Keep unclassified historical records searchable. Use stable keys behind human-readable labels.

| Dimension | Values and rules |
|---|---|
| Buyer type | Institution buying directly, agency or integrator, other direct business or founder, unknown. Classify the purchasing party for this opportunity. |
| Market | Contracting buyer's country, independent of currency and delivery location. Store timezone when known. Preserve free-text geography. Unknown country stays unclassified. |
| Service | Enterprise Systems, Applied AI & Automation, Data & Systems Integration, Engineering Partnerships. Choose one primary service for totals. Optional secondary capabilities are descriptive. |
| Engagement | Paid assessment, proof of concept, fixed-scope project, subcontracted delivery, maintenance, monthly engineering engagement. |
| Origin and channel | Preserve original source identity, source owner and any linked profile/run. Distinguish acquisition source such as referral, website, LinkedIn, marketplace, procurement, event or outbound from the channel used for each interaction. |
| Commercial evidence | Buyer problem, proposed deliverable, acceptance criteria, legitimate buying route, outstanding questions, next action, owner and review date. Reuse technical and commercial assessments for their existing fields. |
| Value | ScaleJade's fee, currency and basis. Distinguish unknown, internal estimate, quoted fee and agreed fee. Buyer budget remains a separate assessment with its existing evidence basis. |

Carry these fields through manual capture, agent intake, qualification, conversion, deal editing, context responses, filters and reports. Preserve original source identifiers for deduplication. A partner buying an integration can have buyer type “Agency or integrator” and primary service “Data & Systems Integration”.

Verify that the [manual deal form](app/dashboard/pipeline/page.tsx) and `crm.convert_lead` preserve unknown amounts as “Unpriced” and count them separately. Require an explicit currency for priced work. Keep legacy consumers compatible and flag ambiguous historical zeros for review. Never infer a currency from country alone.

### Three saved views on the existing board and list

| View | Membership | Prompts and decisions |
|---|---|---|
| Domestic Enterprise | Indonesian institution buying directly | Who sponsors the work? Record budget owner, funding status, procurement path, eligibility, existing relationship and decision deadline. |
| Technology Partnerships | Agency or integrator in any country | Identify the contracting partner, permitted end-customer information, specific work package, subcontracting permission, payment terms and repeat potential. |
| International Projects | Known buyer country outside Indonesia | Confirm remote eligibility, timezone, submission rules, currency, payment method, fees, expected hours and follow-on potential. |

Retain All opportunities, including domestic SMEs and unknowns. Combine views with existing filters and support shareable URLs. Show count, unpriced count, native-currency totals and next actions. An overseas agency appears in two views but counts once by deal ID in the overall pipeline. Never total the three view subtotals together.

### Qualification and forecast

- Keep `pursue`, `research`, `monitor` and `skip` with evidence and a reason. Pursue a specific need with plausible fit and an allowed route to the buyer. Research missing eligibility or permission. Monitor indirect signals. Skip prohibited, expired or unsuitable requests. Preserve opt-outs.
- No universal minimum budget, company revenue, headcount, regulated-industry or CTO requirement. A small task can use sample input, expected output, effort and payment terms as its brief. Unknown budget is an open question.
- Preserve the current stages from New through Won or Lost and their entry checks. Keep unverified prospects in Leads. Show active deals lacking a next action, owner or review date in a cleanup queue. Exclude monitor, disqualified, do-not-contact and closed deals from open pipeline value.
- Show priced **active pipeline** separately from **buyer-confirmed opportunities**. The latter need recorded buyer evidence of a current scope or purchase discussion. Conversion into Discovery alone is insufficient. Avoid invented close probabilities.
- Keep the existing required loss explanation. Add a reason category for no response, budget unavailable, price, no current need, incumbent, competitor, procurement ineligibility, offshore restriction, capacity, payment risk, postponed and other. A delayed buyer can remain on monitor with a review date. Never auto-close solely for inactivity.

### Daily overview and navigation

Replace the record counts on [Overview](app/dashboard/page.tsx) with the following, in order.

1. **Today's decisions** — up to three distinct actionable items, each with buyer, reason, deadline, owner, recommended action and a link to the existing decision surface. Rank unanswered buyer replies and imminent submission deadlines first, then overdue commitments and pending commercial approvals. Use deterministic due-date ordering for ties. Link to the full [Inbox](app/dashboard/inbox/page.tsx). Keep urgent overflow visible.
2. **Commercial performance** — active pipeline, unpriced opportunities, confirmed wins and stalled deals by view. Add the financial cards in phase 2 and capacity in phase 3. Show unavailable metrics as unavailable until supported.
3. **Business health** — overdue follow-ups, missing next steps, recent losses and customer concentration. Label the period and basis of every number. Every total opens its contributing records.

Group [navigation](lib/nav-items.ts) progressively into Workspace, Sales, Relationships, Commercial, Intelligence and Operations. My Actions can be a filtered Inbox. Proposals can link into existing deal and approval views. Keep Leads distinct from converted deals. Preserve route URLs, navigation preference keys, Settings access, keyboard use and mobile layouts. Add links only when their destination works.

### Channel tracking and sales reports

Verify the additive `channel` field on manual activities, draft confirmation, buyer replies, opt-outs and outbox events. Keep `kind=other` with `channel=linkedin` or `channel=marketplace`. Preserve suppression, pause behavior and deduplication. These channels stay manual. Only provider-accepted or manually confirmed submissions count as approached. A reservation alone never changes activity counts, lifecycle evidence or follow-up completion.

Extend [Reports](app/dashboard/reports/page.tsx) and the shared reporting API. Keep existing metrics stable. Add a funnel by acquisition source, buyer type, market, service, owner and prospecting profile where recorded.

| Metric | Counting rule |
|---|---|
| Approached | Distinct opportunities with a confirmed outbound message or submitted bid. Exclude drafts, tests, internal notes and retries. |
| Replied / positive | Distinct opportunities with an actual buyer reply / positive buyer signal. Show unsolicited inbound enquiries separately. |
| Meetings, proposals and wins | Show completed meetings, distinct opportunities with submitted proposals and human-confirmed wins. Revisions do not multiply opportunities. |
| Efficiency | Tracked sales hours, acquisition expenses, losses by reason and, from phase 2, collected cash and contribution. Missing costs stay unknown. |

Use a stable opportunity identity across lead conversion. For conversion rates, cohort by first confirmed approach in the selected period and count subsequent outcomes through the displayed cutoff. Show numerator, denominator and cutoff. Keep period activity counts separate. Show “—” for an empty denominator. Preserve unattributed records in an Unknown bucket.

## 4. Phase 2 — Follow the money

### Decide whether to quote

Add a compact estimate in [deal details](app/dashboard/deals/page.tsx) alongside existing assessments. Record fee, delivery hours, sales and coordination hours, direct expenses including platform fees, payment terms, first expected payment date and repeat potential. Identify estimates separately from actuals. Allow a configurable internal hourly cost for founder time. Keep the original quote assumptions available for comparison.

| Calculation | Definition |
|---|---|
| Contribution before founder labour | ScaleJade fee less direct expenses |
| Contribution per founder hour | Contribution divided by total founder delivery, sales and coordination hours |
| Estimated result after founder labour | Contribution less total founder hours multiplied by the internal hourly cost |
| Margin after founder labour | Estimated result after founder labour divided by fee |

Show the missing inputs if calculations are incomplete. Never divide by zero or treat unknown labour cost as free. Count an expense only once. A platform fee deducted at settlement must not also reduce the quoted fee. Compare expected and actual costs and hours on completion.

### Contract and payments

Keep Won as the sales outcome. Preserve the existing handoff and event. Add a linked commercial panel with one contract summary per won engagement, dated amendments, payment milestones, invoices, receipt allocations, earned amounts and actual costs. Let an admin record a small fixed-fee order in one form. Reuse handoff milestones as suggestions only.

| Dashboard measure | Source and date |
|---|---|
| Signed orders | Confirmed ScaleJade contract amount on signing date plus dated approved adjustments. Require supporting order or agreement reference. A win alone creates no financial entries. |
| Expected collections | Open payment milestones by expected date. Once billed, replace the billed portion with the unpaid invoice balance. Flag overdue items. |
| Invoiced | Issued invoices less credits, using document dates. Keep drafts out of totals. |
| Cash collected | Confirmed amounts received less refunds by settlement date. Track withheld fees separately from the amount applied to an invoice. |
| Outstanding | Issued amounts less credits and payments applied. Show unapplied deposits separately until allocated. Allocating an existing receipt never creates another cash event. |
| Earned services revenue | Dated amounts explicitly confirmed by the responsible human against completed work, with evidence. Deposits, signatures and invoices alone never mark revenue earned. |
| Remaining target | Annual target less earned services revenue during the reporting year. Show any excess as above target. |

Use decimal money and ISO currencies. Keep native totals alongside any IDR rollup. Require a dated rate, direction, source and recorded conversion basis for each converted amount. Preserve historical conversions. Flag missing rates, list excluded amounts and label affected totals and gaps incomplete. Keep all reporting boundaries consistent with Asia/Jakarta and store timestamps in UTC.

Support partial payments, advance deposits, credits and corrections with linked adjustments and audit history. Validate against duplicate settlement references, mismatched currencies and over-allocation. Reopening a deal must preserve financial history and flag reconciliation. This is an internal management view. Full accounting, tax calculations, payment processing and automatic invoice delivery are outside scope.

## 5. Phase 3 — Repeat business and delivery capacity

**Partners.** Extend [Companies](app/dashboard/companies/page.tsx) with a partner view and independent relationship status. Use Identified → Introduced → Capabilities discussed → Partnership established → First paid engagement → Repeat partner. Track owner, last contact, next check-in, permitted work, commercial terms, linked projects, receipts and open opportunities. Count distinct paid engagements using confirmed receipts. Two payments for one project count as one engagement. Losing an opportunity leaves the relationship intact. Preserve partner links through company merges.

**Capacity.** Maintain editable weekly hours by founder. Subtract sales, administration, other commitments and allocated delivery from availability. Show confirmed workload separately from proposed assignments and flag weeks that would exceed capacity. BI's projected three to four months of delivery does not establish weekly hours. Enter actual estimates before claiming availability. Show additional contractor costs alongside confirmed funding and expected collections. Never create hiring commitments automatically.

**Business health.** Report earned revenue concentration by contracting customer, repeat business, first assignment to expansion, service contribution, unpaid balances by age and founder time spent by source. Link repeat opportunities to the original relationship and deal. Use the same dates, currency rules and permissions as the underlying records.

## 6. Integration and access requirements

### CRM deliverables for the other repositories

All routes below use `/api/v1/`. Publish exact request, response and failure fixtures in the CRM repository and update both API references. Treat proposed routes as additions. Preserve compatible implementations already present.

| Interface | Implementation and evidence |
|---|---|
| `POST leads/`, qualification and conversion | Accept the shared commercial keys and existing nested company/contact fields. Add optional `agent_objective_ref`. Preserve source IDs, evidence, CRM run attribution, buyer-provided metadata and original contact links through conversion and merge. Check two distinct projects using one listing page. Keep conversion human-controlled in this rollout. |
| `GET leads/{id}/` | Add exact and alias-aware retrieval alongside PATCH. Return the permitted record with contact, evidence, owner, suppression, version and linked deal. Deny unauthorized access and distinguish missing records. |
| `GET prospecting/profiles/` | Provide Nadia with scoped read-only inventory and queue indicators. No enqueuing, claiming, provider calls, credentials or unrelated admin settings. |
| `GET reports/funnel/` | Verify supported grouping, cutoff, timezone, inbound separation and unique opportunity counting. Preserve `GET reports/`. Exclude private financial data from agent responses. Present any cost, cash and contribution analysis through separately authorized human views. |
| `GET capabilities/` and `POST drafts/{id}/sent/` | Implement the shared section 4 reservation and finalization protocol. Advertise `draft_send_phases` only when operational. Preserve confirmed manual sends. Require a matching approved revision, human authorization and suppression check before dispatch. Deduplicate reservations and outcomes. Reject unphased automated confirmations after cutover. |
| `POST intake/website/` | Build the restricted website-only receiver in shared section 5. Use a dedicated server secret and positive field allowlist. Reuse transactional capture internally. Enforce unique submission ID plus payload consistency, persist enquiry metadata, route to Adrian and emit once. Give the website only an opaque receipt. No general agent credential or user-selectable actor. |

Validate server permissions for each role on every relevant route, including shared reports and direct database access. Verify Bisma's configured approver mapping. Limit Daniel to assigned delivery context, internal notes and follow-ups. Limit Victoria to authorized usage. Route to Bisma if a role is unavailable. Verify retries and event ordering across suppression, reassignment, Won and handoff.

- Extend [setup.sql](supabase/setup.sql) for clean installs and supply a reviewable incremental upgrade for existing databases. Keep new classifications nullable or explicitly unknown. Preserve IDs, evidence, history, approvals, assignments and suppressions. Test both paths on disposable data.
- Check `capture_lead`, `convert_lead`, `change_deal`, `confirm_draft_sent`, activity triggers, company merges and `sales_report` together with their [v1 routes](app/api/v1), [types](types/database.ts) and direct dashboard writes. Keep field allowlists consistent. Preserve idempotency keys, version conflicts, evidence rules, audit logging and exact-revision approvals. Verify manual and API workflows give equivalent results.
- Keep the [report endpoint](app/api/v1/reports/route.ts) compatible. Restrict sensitive financial details, labour rates and targets to authorized human admins by default. Enforce this in database policies, functions and server routes, including direct Supabase access. Avoid copying the broad pilot access policies onto financial tables. Keep sensitive fields out of shared deal context, agent reports, public docs and general event payloads.
- Nadia prioritizes, Raka researches, Clara checks records and outcomes, Adrian handles buyer conversations and Maya estimates effort. Bisma approves decisions and routes finance or capacity questions to Victoria or Daniel. Preserve current caller permissions. Their management roles do not imply CRM credentials. Do not add automatic outreach, new agent permissions or a parallel approval path.
- Update [API guide](docs/api-v1.md) and [OpenAPI](docs/openapi-v1.yaml) together. Use fictional data. Document additive fields, authorization, idempotency, feature negotiation, migration order and how to disable each client independently.

## 7. Acceptance checks and rollout

Run the CRM side of [I1–I8](../INTEGRATION-RFC.md#6-compatibility-tests-and-handoff-to-claude) and the repository's `npm test` suite in isolation. Verify that the intake credential cannot read records, publication of a new CRM capability never enables sending, unavailable actors leave actionable work, and a replayed finalization neither duplicates activity nor completes an unrelated follow-up.

Add repeatable isolated tests for calculations, database rules, role access and API compatibility. Include fixtures or a documented smoke test for the following cases.

| Case | Expected result |
|---|---|
| Two projects at one institution | Both remain distinct after re-import. Retrying intake or conversion creates no duplicates. An unknown split never doubles the planning estimate. |
| Singapore agency buys a US$500 integration | Appears in Partnerships and International, once overall. No size rejection. Partner's end-client contract is excluded. |
| Unpriced referral starts in Discovery | Appears as unpriced, with no invented USD amount, positive reply, confirmed scope or earned revenue. |
| LinkedIn reply after conversion | Retains channel and origin. Outreach pauses across channels. A positive reply routes to Adrian. Marketplace opt-out and subsequent send attempts respect suppression. |
| Proposal revised twice | One submitted opportunity in reports. Approval of an earlier revision cannot authorize a later one. Only a human approver can mark Won. |
| US$1,000 fee, US$100 expenses, 16 delivery and 4 coordination hours | US$900 contribution and US$45 per founder hour before labour. Zero hours gives an unavailable hourly result. |
| Rp100m order, Rp50m invoice, Rp30m received, Rp20m earned | Rp20m outstanding on the invoice. Only Rp20m reduces the annual gap. A replayed receipt changes nothing. |
| Foreign receipt without a rate | Native amount remains visible. IDR rollup shows incomplete coverage. A later documented conversion is traceable. |
| Restricted caller | An agent or ordinary user cannot read private rates, post cash, confirm earned revenue or bypass restrictions through shared reports. |
| Repeat partner and overloaded week | A lost third project preserves two previous paid engagements. Proposed hours flag the conflict without changing confirmed allocations. |

Run `npm run lint`, `npx tsc --noEmit` and `npm run build` with isolated configuration. Document the test command added for the new checks. Inspect desktop and mobile layouts, empty states, filter links, permissions and a full lead-to-collection walkthrough. Report unrelated baseline failures separately. Never use live buyer data for tests.

For rollout, document backup, migration order, reconciliation of pre-existing pipeline totals per currency, a small manual classification pass and a pilot review before wider activation. Keep rollback additive. Restore the previous UI and API where compatible, disable new writes and retain commercial history for reconciliation. Never drop payment records to reverse a release.
