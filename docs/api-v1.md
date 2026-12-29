# CRM integration API v1

For AI agents: start at `/llms.txt`. This guide is served as Markdown at `/api/v1/docs/` and the
contract as YAML at `/api/v1/openapi/`. Both are public and contain no secrets.

The contract between `scalejade-crm` and the agent service (`scalejade-agents`).
The machine-readable version is [`openapi-v1.yaml`](./openapi-v1.yaml). Change both together,
and bump `info.version` in the OpenAPI file for any breaking change.
[`contract-fixtures.json`](./contract-fixtures.json) holds example requests with the exact answers. The agent service and the
website keep copies and test against them. After a change, run `node tests/contract-check.mjs` against a local CRM with an
empty, disposable database, then copy the file to both.

Base URL: `/api/v1/`. The site uses trailing slashes, so call paths with a final `/`
(`/api/v1/leads/`) or follow `308` redirects, which keep the method and body. All bodies are JSON. Times are ISO 8601 in UTC. Money is a decimal
string plus an ISO 4217 currency code (`"12000.00"`, `"SGD"`).

The older `/api/contacts`, `/api/emails`, … routes are unchanged (see `api-overview.md`).

## Authentication

| Caller | Header | Can do |
|---|---|---|
| Agent service | `Authorization: Bearer $CRM_API_TOKEN` + `X-Actor: <agent key>` | Everything except deciding approvals, converting a lead and marking a deal Won. Daniel and Victoria are limited further, see below. |
| Website server | `Authorization: Bearer $CRM_WEBSITE_INTAKE_TOKEN` | Only `POST /intake/website`. No other token opens that route. |
| Lark gateway | `Authorization: Bearer $CRM_LARK_GATEWAY_TOKEN` | Only `POST /approvals/{id}/decision`, with the `lark_user_id` that clicked the card. Accepted only if it belongs to an active admin (set per person in Settings → Users → Edit, or `PUT /admin/members/{key}/lark`). |
| Admin in the CRM | `Authorization: Bearer <Supabase access token>` | Everything, including approvals and confirming a send |

Optional agent headers: `X-Initiator` (who asked, e.g. `admin`), `X-Task-Ref` (agent-service task id).
Both are stored in the audit log.

`X-Actor` must be an active **agent** in `crm.team_members`: `nadia`, `raka`, `maya`, `adrian`, `clara`,
`daniel` or `victoria`.

- **Daniel** (delivery) may read the context of won deals, record internal notes on them, and list, create and update his own
  delivery follow-ups. He sees the handoff, not commercial records.
- **Victoria** (operations) may read provider usage and her own tool list.
- Anything else answers `403` for these two.

A model worker should never hold either token. The coordinator applies validated results.

## Write safety

- **Idempotency.** Send `Idempotency-Key: <stable key>` on every write. A retry with the same key and
  body returns the stored response (`Idempotent-Replay: true`). The same key with a different body is a `422` error.
- **Optimistic concurrency.** Deal, lead and follow-up updates require `expected_version`. A stale
  version returns `409` and includes `current_version`. Re-read the record and retry.
- **Conflicts.** A `409` is final for that request. Read the record again before deciding what to do.
- **Natural dedupe.** Leads dedupe on `(source_name, source_external_id)` (or on `source_url` and
  `project` when there is no external id, so two projects on one page stay separate).
  Activities dedupe on `(provider_account, provider_message_id)`. A duplicate returns `200` with `created: false`.

## Rules enforced by the database

These hold for UI edits too, not only API calls.

- Only a human team member with `can_approve` (the admin) can decide an approval. An agent can never be given `can_approve`.
- A new draft revision expires every approval of older revisions. The draft returns to `draft`.
- Revisions (`sales_draft_revisions`, `deal_assessments`) are immutable.
- A draft cannot be approved or marked sent while a recipient has opted out for that channel.
- An inbound buyer message on any channel pauses open outreach follow-ups for that deal, lead or contact.
- `buyer_signal: "opt_out"` suppresses the contact and cancels their outreach and reply follow-ups.
- Moving a deal to Won, or reopening a closed deal, needs an approver. Lost needs `closed_reason`.
- `vendor_intent: "explicit"` needs `vendor_request`, `buyer_brief`, `tender_notice` or `conversation` evidence.
  A job post or directory match alone is not enough.
- A follow-up linked to a draft closes only when that draft is confirmed sent.
- Inbound buyer messages (`POST /activities` with `direction: "inbound"`) act on `buyer_signal`
  in the same transaction:
  - **any reply** pauses open outreach for that buyer on every channel. An `ambiguous` reply stays paused for review.
  - **`positive`** moves the conversation to Adrian, cancels Raka's pending follow-ups, and moves an early-stage deal to Discovery.
  - **`rejection`** closes the deal as Lost with the reason. A lead is marked skipped.
  - **`reconnect_later`** creates a reminder at `reconnect_at` (default: 30 days).
  - **`opt_out`** suppresses the contact.
- New leads from `inbound` or `referral` sources go to Adrian. Other leads go to Raka. Converting a warm
  inquiry starts the deal in Discovery.
- Lifecycle entry evidence:
  - **Contacted** needs a delivered outgoing message, a submission or a meeting on the timeline.
  - **Proposal sent** needs a proposal confirmed as sent.
  - **Won**, and reopening a closed deal, need the admin.
  - **Lost** needs `closed_reason`.

  These rules apply to dashboard edits too.
- Marking a deal Won creates a delivery handoff (scope, exclusions, contacts, milestones, open risks) and emits
  `deal.handoff_ready`.
- Merging duplicates keeps the original record's id and fields in `record_aliases`. Searches and re-imports
  of the merged record resolve to the kept one.
- Signed-in users' dashboard edits are written to the audit log with the changed fields.

## Endpoints

| Operation | Endpoint | Notes |
|---|---|---|
| Resolve identity | `GET /contacts/search?email=&phone=&whatsapp_id=&domain=&name=` | Returns candidates with `match_reasons`, plus `ambiguous` and `escalate`. A domain match is always weak. |
| Flag duplicate | `POST /duplicates` | `{entity, record_a, record_b, match_reasons}`. Records are never merged automatically. |
| Resolve duplicate | `POST /duplicates/{id}/decision` | Admin or Clara. `{decision: merged / distinct, keep?}`. A merge keeps `keep` and moves all history to it. |
| Capture lead | `POST /leads` | `{title, source_type, source_name, source_external_id?, source_url?, …, evidence: [{kind, strength, url, excerpt}]}` |
| Read one lead | `GET /leads/{id}` | The exact lead, any age, with evidence, contact, company, website enquiry, `suppression {suppressed, scope, since}` and `deal`. A merged id returns the kept lead with `resolved_from`. Use this for a late reply, never the list. |
| List leads | `GET /leads?status=&owner=` | The newest, at most 200 |
| Qualify lead | `PATCH /leads/{id}` | `expected_version`, and `decision` + `decision_reason` (pursue / research / monitor / skip) |
| Delete lead | `DELETE /leads/{id}` | Signed-in admins only; the service token gets `403`. `{expected_version}`. Erases the lead with its evidence, activities, follow-ups and drafts; the company, contact and opt-outs stay. `422` when it became a deal, has costs or hours, is or was in cold outreach (unless that was stopped), or has an email on its way. |
| Convert lead | `POST /leads/{id}/convert` | Signed-in people only; the service token gets `403`. Creates a deal, and a repeat returns the same one. Earlier activities, follow-ups and drafts move to it. |
| Deal context | `GET /deals/{id}/context` | Deal, participants, lead and evidence, latest activities, open follow-ups, current drafts, assessments, proposals, stage history, delivery handoff, `version` |
| Change deal | `PATCH /deals/{id}` | `expected_version`, any of `stage, owner, next_action, next_review_at, waiting_reason, forecast_status, closed_reason, value, value_status, currency, …`, any classification field, `reason`, `cancel_previous_owner_outreach` |
| Record assessment | `POST /deals/{id}/assessments` | `kind: technical / commercial`. List items are `{statement, basis: buyer_confirmed / estimate / unknown}`. |
| Record interaction | `POST /activities` | `kind, channel?, direction, visibility, buyer_signal?, reconnect_at?, provider_account?, provider_message_id?` |
| Create follow-up | `POST /follow-ups` | `{action, owner, due_at, time_zone, kind: outreach / reply / internal / reminder, deal_id / lead_id / contact_id, draft_id?}` |
| List follow-ups | `GET /follow-ups?status=open&due_before=&owner=` | Answers "who needs a reply today?" |
| Update follow-up | `PATCH /follow-ups/{id}` | `expected_version`. Reschedule, reassign or change status (`done` needs `completion_evidence`, while `paused` and `cancelled` need `status_reason`). |
| Hand over a conversation | `POST /conversations/transfer` | `{lead_id / deal_id, to: raka / adrian / nadia, reason, kind?: routine / partnership / executive / high_value / escalation / requested}`. See [Who writes and who owns](#who-writes-and-who-owns). |
| Create draft | `POST /drafts` | `{owner, deal_id / lead_id, purpose, channel, recipients, subject, body, attachments, commercial_terms, follow_up_id?, rationale?, cold_outreach? / cold_thread_id?}` creates revision 1. The last three: see [Cold email follow-ups](#cold-email-follow-ups) |
| Read draft | `GET /drafts/{id}` | The draft with its `current` revision |
| Revise draft | `POST /drafts/{id}/revisions` | `revision` must equal `current_revision + 1` |
| Confirm a manual send | `POST /drafts/{id}/sent` | Any admin (or the agent service with `X-Initiator: <that admin's team key>`, e.g. `admin`). `{revision, sent_at?, provider_account?, provider_message_id?}` |
| Send email automatically | `POST /drafts/{id}/sent` with `phase` | See [Automated email](#automated-email) |
| Supported features | `GET /capabilities` | `{data: {draft_send_phases: true, cold_follow_ups: false, outreach_gate: true, split_transport: true, delivery_reports: true, conversation_ownership: true}}`. A missing or false value, or `404`, means: do not try. |
| Receive a website enquiry | `POST /intake/website` | See [Website enquiries](#website-enquiries) |
| Create proposal | `POST /proposals` | New revision. Older unsent revisions are superseded. |
| Confirm proposal submitted | `POST /proposals/{id}/sent` | Any admin (or `X-Initiator: <admin's team key>`). Needs an approved proposal. Moves the deal to Proposal sent. |
| Pipeline metrics | `GET /reports?from=&to=` | Each metric has `count` and the `records` behind it. Money is grouped by currency. Unpriced deals are in `open_pipeline.unpriced_count` and in no total. |
| Sales funnel | `GET /reports/funnel?group_by=&from=&to=&cutoff=` | See [Funnel](#funnel) |
| Request approval | `POST /approvals` | `{draft_id, revision}` or `{proposal_id}`. A repeated request returns the open request. |
| List approvals | `GET /approvals?status=pending` | |
| Decide approval | `POST /approvals/{id}/decision` | `{decision: approved / changes_requested / rejected, revision, comment?, lark_user_id?, confirm_cold?}`. A repeated click returns the stored result. `confirm_cold: {country?, time_zone?}` also confirms a proposed cold email in the same transaction; it is refused for any other draft. |
| Existing relationship | `POST /drafts/{id}/basis` | Signed-in admins only. `{basis}` says how the recipient already knows us, so an ordinary email is not held as a first approach. |
| Sending, routes and review | `/outreach…` | See [Outreach routes and the send gate](#outreach-routes-and-the-send-gate) |
| Delivery reports from Bulko | `POST /webhooks/bulko` | Signed by Bulko, no token. See [Delivery reports](#delivery-reports) |
| Ban or unban a login | `POST /admin/users/{id}/ban` | Admin signed in to the CRM only. `{banned: true / false}`. Banning blocks sign-in and removes the person's role. |
| Set a person's Lark ID | `PUT /admin/members/{key}/lark` | Admin only, from the CRM. `{lark_user_id: "ou_…" or null}`. Lets that admin approve from Lark cards. |
| Cold email follow-ups | `/cold-outreach…` | See [Cold email follow-ups](#cold-email-follow-ups) |
| Deliver events | `POST /outbox/dispatch` | Service token. Call every minute from a scheduler. |

### Who writes and who owns

Checked in the database when a draft is written, when approval is asked and given, and right before the email leaves.
A CRM without `conversation_ownership` in `/capabilities` does not know these rules.

| Agent | Writes to | Hands over |
|---|---|---|
| Raka | First contacts (cold rules) and people he is in touch with | His own to Adrian |
| Adrian | People we are in touch with, including prices and terms | His own to Nadia |
| Nadia | People we are in touch with: partnerships, executives, escalations. No prices, discounts, dates or scope, and no first contact | Any |
| Maya, Clara, Victoria, Daniel | Nobody | None |

- An agent writes and revises only in its own name (`403`), and only while no other agent owns the conversation (`422`,
  "this conversation belongs to …"). The owner is the owner of the deal, or of the lead while there is no deal.
- Agents do not change `owner` with `PATCH /leads/{id}` (`403`). `POST /conversations/transfer` does it in one transaction:
  open follow-ups move, outreach follow-ups and drafts of the previous owner end, their approvals expire, and the handover
  is on record. `GET /leads/{id}` and `GET /deals/{id}/context` return it as `handoffs`.
- Somebody who never answered a cold email stays with Raka. A closed deal is not handed over.
- After a handover the first email of the new owner has to name the previous one ("I take over from Adrian").
- A positive reply moves the conversation to Adrian, unless Nadia owns it.
- When a signature is entered for an agent, all its emails carry exactly that text. Changing it withdraws open approvals.
- `asked_by` on a draft names the admin who asked for it (`X-Initiator`). It approves nothing.

### Commercial classification (optional)

Every field below is optional, so clients that don't send them keep working. They are accepted by
`POST /leads`, `PATCH /leads/{id}`, `POST /leads/{id}/convert` and `PATCH /deals/{id}`, carried from the lead
to the deal on conversion, and returned by `GET /deals/{id}/context`.

| Field | Values |
|---|---|
| `buyer_type` | `institution`, `agency_integrator`, `direct_business`. Classify the party that pays ScaleJade for this opportunity. |
| `market_country` | Two-letter country of the contracting buyer (`SG`). `geography` stays free text. |
| `market_time_zone` | IANA name (`Asia/Singapore`) |
| `service` | `enterprise_systems`, `applied_ai`, `data_integration`, `engineering_partnerships` |
| `secondary_capabilities` | List of short labels |
| `engagement_type` | `paid_assessment`, `proof_of_concept`, `fixed_scope`, `subcontracted`, `maintenance`, `monthly` |
| `acquisition_channel` | `referral`, `website`, `linkedin`, `marketplace`, `procurement`, `event`, `community`, `outbound`, `other`. Left out at capture, it is set from `source_type` where that is clear. |
| `commercial_brief` | Object of text answers, merged key by key. Any opportunity: `buyer_problem`, `proposed_deliverable`, `acceptance_criteria`, `buying_route`, `open_questions`. Direct institutions: `sponsor`, `budget_owner`, `funding_status`, `procurement_path`, `eligibility`, `existing_relationship`, `decision_deadline`. Partners: `contracting_partner`, `end_customer`, `work_package`, `subcontracting_permission`, `payment_terms`, `repeat_potential`. Overseas: `remote_eligibility`, `submission_rules`, `payment_method`, `fees`, `expected_hours`, `follow_on_potential`. |

Leave out what you don't know. `"unknown"` is accepted and stored as `null`. Never guess a currency from a country.

**Value.** A deal's `value` and `currency` can be `null`. `value_status` says what the amount is: `unknown`,
`internal_estimate`, `quoted` or `agreed`. Clients that send only `value` and `currency` get
`internal_estimate`. A value of `0` or `null` means unpriced. An amount without a currency is a `422`.

**Deals only.** `loss_category` goes with `closed_reason`. `scope_confirmed_activity_id` points to an inbound message or
a meeting on the same deal in which the buyer confirmed the scope. `repeat_of_deal_id` links a repeat order to the earlier deal.

**Interaction channel.** `channel` on `POST /activities` keeps `linkedin` and `marketplace` apart when `kind` is
`other`. It defaults from `kind`. The `buyer.replied` event reports the same channel.

```json
{
  "title": "Order API integration",
  "source_type": "marketplace", "source_name": "example-market", "source_external_id": "job-1042",
  "buyer_type": "agency_integrator", "market_country": "SG", "market_time_zone": "Asia/Singapore",
  "service": "data_integration", "engagement_type": "subcontracted",
  "commercial_brief": { "work_package": "Sync orders between two systems", "payment_terms": "Unknown, ask" }
}
```

### Funnel

`data.groups[]` has `key`, `approached` and `inbound`; `data.total` has the same two parts. Each part has
`opportunities`, `replied`, `positive`, `meetings`, `proposals`, `wins` and `losses`, all with `count` and `records`.
A part with no opportunities is `null`.

- `approached` holds opportunities whose first contact was our confirmed message or submitted bid, between `from` and `to`.
  Drafts, internal notes, simulated leads and repeated messages are not counted. Buyers who wrote first are under `inbound`.
- Outcomes are counted up to `cutoff` (default: now), even when they fall after `to`.
- A lead and the deal it became are one opportunity. Proposal revisions count once.
- Records without a value for the chosen `group_by` are under `unknown`.

Contracts, invoices, receipts, costs, hourly rates, targets, partner terms and founder capacity are not in this API. They are
visible only to signed-in CRM admins in the dashboard.

### Automated email

One approved draft revision is sent in two steps, so the timeline shows only mail that a mail server accepted.

1. Check `GET /capabilities`. Stop unless `draft_send_phases` is `true`.
2. **Reserve**: `{phase: "reserve", revision, provider_account, provider_message_id}` with `X-Actor` set to the draft's owner and
   `X-Initiator` to the approver's team key. The CRM checks the approval, the revision, that you own the draft, and every recipient, including
   opt-outs, paused outreach and the [send gate](#outreach-routes-and-the-send-gate). Send only if the answer has `state: "reserved"`. Repeat the call right before each attempt.
3. Send the message with that message id.
4. **Finalize**: `{phase: "finalize", reservation_id, provider_message_id, revision, outcome, occurred_at, detail?}`

| `outcome` | Use it when | Effect |
|---|---|---|
| `accepted` | The mail server took the message | One sent activity, linked follow-ups closed, one `draft.sent` event. It doesn't mean the message was delivered. |
| `failed` | It certainly did not go out | The draft stays approved. A new attempt needs a new message id. |
| `uncertain` | Nobody can tell | No new attempt until a person settles it in the Inbox, under *Emails to check* |

With `outcome: "failed"` the agent service may add `code`, when the sending server refused the email itself:

- `recipient_suppressed`: the provider has the address on its own list. The CRM adds it to the local list and stops the thread.
- `policy_rejected`: the provider refused the content. The approval ends, the draft goes back to *draft* and the thread waits for a person. Nothing is sent again by itself.

Repeat *finalize* until it is answered. The same outcome again changes nothing, and a different one is a `409`. Both phases are answered
from the attempt's current state, not from a stored reply. An opt-out after `accepted` does not erase the activity.

Set `CRM_REQUIRE_DRAFT_SEND_PHASES=true` once the agent service uses two steps. The CRM then refuses one-step confirmations from the
service token. People can still confirm manual sends.

### Cold email follow-ups

The CRM decides if and when a silent cold email gets a follow-up. Everything is off until an admin switches it on, and nothing here
sends: every email is a draft that one named approver approves and that goes out through [Automated email](#automated-email).

| Route | Who | What it does |
|---|---|---|
| `GET /cold-outreach` | People | Settings, volume and every thread with its draft, last email and next step |
| `POST /cold-outreach` | People, Raka | Marks an unsent draft, lead or deal as cold: `{segment, signal, signal_url, draft_id / lead_id / deal_id, contact_id?, country?, time_zone?, permitted_route?}`. The approver still confirms it. |
| `POST /cold-outreach/{id}/actions` | See below | One decision on one thread |
| `POST /cold-outreach/run` | Agent service | Archives and resumes what is due, and returns the follow-ups to prepare now. Safe to repeat. Answers `[]` while off. |
| `POST /cold-outreach/mail` | Agent service, people | What a mailbox received: `{kind, provider_message_id, references?, address?, needs_thread?, occurred_at?, return_on?, cold_thread_id?}`. Ids and kinds only, never the text. |
| `GET /cold-outreach/settings` | People | Switch, dates, calendars, open pilot |
| `PATCH /cold-outreach/settings` | Admins | Exactly one of `settings`, `calendar` or `pilot` |

- **Segments:** `bank_fintech`, `integrator_id`, `agency_overseas`, `startup_sme`, `public_institution` (needs `permitted_route`).
- **Mail kinds:** `reply`, `opt_out`, `auto_reply` (`return_on` = first day back), `bounce`, `delivery_problem`, `complaint`. The answer is
  `{matched: false}` or `{matched: true, new, cold_thread_id, status, reason_code, lead_id, deal_id, contact_id}`. The same kind and message id
  again changes nothing. An opt-out suppresses the person at once. `needs_thread: true` matches by `references` only: use it for a plain "no".
  The answer also has `owner` (who handles the thread) and `ambiguous: true` when a person has to decide what the message means; the outreach is paused until then.
  Without a thread it can say `suppressed: true` (an opt-out from an address without a thread) or `held: <n>` (outreach to that company that now waits).
- **Actions:** `assess` and `skip` for the owner or the approver; `confirm`, `decline`, `postpone`, `resume`, `archive` and `reconsider` for the approver only;
  `pause` and `stop` for any admin. People send `expected_version`.
- **Drafts:** `cold_outreach: {segment, country?, time_zone?, signal, signal_url, permitted_route?}` on the first email, or `cold_thread_id` on the
  follow-up that is due, never both. The CRM sets the subject and `in_reply_to` of a follow-up. `rationale: {signal, signal_url?, whats_new?, why_now?}` is for the approver.
- **`425`** on *reserve* means approved, but not now (outside the recipient's working hours, or before the due date). `details` is the time to try again. Keep the approval.
- Eligibility is checked when a step is planned, drafted, approved and reserved. If anything is unknown, the answer is no.

Statuses: `proposed`, `active`, `paused`, `archived`, `stopped`. Steps: `first_email`, `day4`, `day10`, `archive`.

### Outreach routes and the send gate

`outreach_gate: true` in `GET /capabilities` means that this CRM decides which emails may leave, and from where. The checks run in the
database, when an approval is asked for, when it is given and when a send is reserved.

- **Two routes.** `correspondence` is ordinary mail. `outreach` is a separate provider and mailbox for people who have not been in contact with
  us. Neither replaces the other. `outreach` is off after the upgrade and has no provider.
- **What counts as prospecting:** every email in a cold thread, and every email to somebody the records don't show as known. Known means a
  meeting, a received message, a real enquiry or referral, or a deal in Discovery or later. A lead that an agent found is not known, whatever
  its label says. An unmarked first approach is refused with `422` until it is marked as cold, or an admin records the relationship.
- **What an approval covers:** the revision, the kind of email, the route, the sender, the reply address and the recipient. If one of them
  changes, the approval no longer counts. Approvals for outreach expire after `approval_days`.
- **`425` on *reserve*** keeps the approval. `details` is the time to try again and `hint` the reason: `paused`, `mailbox` (the return mailbox
  was not read in the last 15 minutes), `limit` (emails in 24 hours) or `spacing`. Cold working hours have no hint. `health` means
  that a received message or a delivery report is not processed yet, or that the login at the sending server was not confirmed in 24 hours.
- **One provider sends, another mailbox receives.** That is so as soon as the route names a `smtp_host` (`split_transport: true`). `inbox_mode: "shared"` says
  that answers arrive in the mailbox ordinary mail uses; nothing assumes it. *Reserve* then needs
  `transport: {smtp_host, mailbox, inbox_mode, from_name, reply_to, route_version}`, as the agent service is about to send. If one value differs from the
  route or from what was approved, the answer is `422` and nothing may be sent. The recipient sees `display_name`, and every body has to carry the `signature` of that sender.
- **One sender per agent.** `sender` in `PATCH /outreach/settings` changes one identity: own name, a signature that says it is an AI, an address on the sending domain that is not in
  `reserved_addresses`. It starts with `enabled: false`. Only an agent with `may_send` can be enabled. A change withdraws that sender's open approvals. Evidence for `sender_identity` and
  `direct_reply` belongs to one address (`check.sender`).
- **One conversation, one sender.** A follow-up from another address or name than the last accepted email is refused with `422`. So is the approval request for the first ordinary email of
  another agent to that person when the text doesn't name who wrote before.

| Route | Who | What it does |
|---|---|---|
| `GET /outreach` | Everyone in the team, agents | Paused or not, and the mode of each route. No buyer data. |
| `POST /outreach/pause` | `paused: true` everyone; `false` admins only | `{paused, route?, reason?}`. Stops everything or one route. Receiving mail, opt-outs and *finalize* go on. |
| `POST /outreach/health` | Agent service | `{mailboxes: [{route_key, ok, error_code?, unsettled, oldest_unprocessed_at?, outbound?, setup?}]}`, every minute. Codes only. `outbound: {ok, error_code?}` after the sending login was tried; `setup: {smtp_host, mailbox, inbox_mode, senders}` is what the service is set up with, and is compared with the route. |
| `GET /outreach/summary` | Everyone in the team, agents | How many emails wait, for the private digest. Never who. |
| `GET /outreach/review` | People | The review queue, in the order to decide it |
| `GET /outreach/candidates` | Everyone in the team, agents | Qualified leads that may get one first draft today, and how many are held for which reason. Reading it creates nothing. |
| `POST /outreach/contacts` | Agents, admins | `{contact_id, address?, source_url}` records where an address was published. Only an admin records `basis: permission` or `introduced`. |
| `GET /outreach/weekly?from=&to=` | Everyone in the team, agents | Counts per country and segment. `null` means unknown. |
| `GET /outreach/readiness` | People | Every requirement with its evidence, problem, owner and fix |
| `PATCH /outreach/settings` | Admins | Exactly one of `route`, `sender`, `mode`, `check`, `market` or `control` |
| `GET /outreach/events` | People | Status of the webhook, reports that failed or matched nothing, counts |
| `POST /outreach/events` | Admins | `{type, address, bounce_type?, message_id?, occurred_at?}` enters a report that only shows in the provider's dashboard |
| `POST /outreach/events/{id}` | Admins | `{action: "replay" / "dismiss", reason?}` |

`POST /leads` records `contact.source_url` with the contact's address. Without a recorded source a cold email to that person is held.

### Delivery reports

`POST /webhooks/bulko/` takes the events `delivered`, `bounced`, `complained` and `unsubscribed` ([Bulko's description](https://bulko.io/en/kb/api/webhooks/), read on
28 December 2026). Register the address **with the final slash**: Bulko doesn't follow redirects.

- **Signature:** `Bulko-Signature: t=<unix>,v1=<hex>`, HMAC-SHA256 of `<t>.<exact body>` with `BULKO_WEBHOOK_SECRET`, valid for five minutes. No token opens
  this route, and the secret opens no other. It has to differ from every other secret, or the route answers `503`.
- **Answers:** `200 {data: {received, duplicate, state}}` means stored. `401`, `413` and `422` are refused and only counted. After `500` or `503` Bulko tries again.
- **Stored once per event id**, then applied in the same transaction. States: `applied`, `ignored`, `unmatched`, `failed`, `dismissed`. What failed is tried again by
  `/api/v1/outbox/dispatch`, and holds outreach back until it is solved. The address is erased once the event is applied. The server's own words are never stored.
- **Matching** needs the message id *and* the address. An `unsubscribed`, a `complained` or a hard bounce counts for the address even without a match.
- **Delivery and acceptance are different things.** *Finalize* says that the server took the message. A report adds `delivery` to the attempt and never settles an `uncertain` one.
- Events can come late, twice or in another order. A later `delivered` never removes a complaint, an opt-out or a hard bounce.
- Nothing takes an address off the list.

### Website enquiries

`POST /intake/website` takes one enquiry from the website's server, with `Idempotency-Key: website:<submission_id>`.

```json
{
  "submission_id": "7a961cb7-2fa9-4808-83f6-5a68d8156baf", "email": "buyer@example.com", "organization": "Example Agency",
  "intent": "partner", "service": "data_integration", "locale": "en", "origin_path": "/partners",
  "description": "We need a partner to integrate two order APIs.", "budget_text": "500–750", "currency": "USD", "timeline": "Next month"
}
```

- Required: `submission_id`, `email`, `intent`, `locale` and `description`. Unknown fields are refused.
- The answer is `{"data": {"id": "<receipt>"}, "created": true}` and says nothing about the CRM's records.
- The same content again returns `200` and the same receipt. Different content under the same id is a `409` and changes nothing.
- The enquiry becomes an inbound lead for Adrian. If Adrian is not active or the contact has opted out, it goes to the admin.
- The original enquiry stays on the lead (`website_enquiries`) and is kept after conversion. The budget stays text, the organization is not
  matched to a company, and the language never sets a country.
- Without `CRM_WEBSITE_INTAKE_TOKEN`, or when it equals another token, the route answers `503`.

### Errors

`{ "error": "message", "details": … }` with status `400` (bad JSON), `401` (bad or missing token),
`403` (not allowed), `404`, `409` (version or revision conflict, or already decided), `422` (validation or rule violated), `425` (approved, but not yet: `details` is the time to try again), `429`
(too many enquiries) or `503` (website intake not configured).

## Integrations and agent tools

The CRM owns provider credentials, grants, budgets and execution. Agents discover tools and
run them through the CRM. They never see credentials, account ids or Apify Actor ids.

| Operation | Endpoint | Notes |
|---|---|---|
| List my tools | `GET /agent-tools` | `data`: tools available now (schema, limits, cost, remaining allowance, allowed result fields). `unavailable`: granted tools that are paused, disabled or out of budget, with the reason, so blocked coverage can be reported. |
| Tool details | `GET /agent-tools/{id}` | Same as one list entry, plus `enabled` and `account_status` |
| Start a run | `POST /agent-tool-runs` | `Idempotency-Key` is **required**. `{tool_id, arguments, task_id?, profile_id?, prospecting_run_id?}` returns `202` with the run. Same key and payload return the original run; a different payload is `409`. |
| Run status | `GET /agent-tool-runs/{id}` | State, timestamps, cost `{unit, reserved, actual}` and a sanitized error. Reading an active run also advances it: it polls the provider and pages results from a checkpoint. |
| Results | `GET /agent-tool-runs/{id}/results?cursor=&limit=` | Normalized candidates `{source, company, contact, evidence}` filtered to your grant's fields, plus `crm_match.status`: `new`, `existing_company`, `existing_contact`, `existing_lead` or `suppressed`. Also returns `simulated` and `partial`. |
| Cancel | `POST /agent-tool-runs/{id}/cancel` | Only the run's agent. Reports any cost already incurred. |
| Advance runs | `POST /agent-tool-runs/process` | Call every minute or so from the agent service |
| Usage | `GET /agent-tools/usage?from=&to=` | Nadia and Victoria see all runs by provider, period and run. Other agents see only their own. |

Run errors carry `details.code`:

| Code | Status | Meaning |
|---|---|---|
| `not_granted` | 403 | The agent is not granted this tool |
| `unavailable` | 423 | The tool is disabled or the provider account is paused |
| `limit_reached` | 429 | The concurrency or rate limit was reached |
| `budget_exhausted` | 402 | The per-run cap or the daily or monthly budget would be exceeded, or the cost cannot be bounded |
| `invalid_arguments` | 422 | An argument is unexpected, out of range, or a URL outside the allowed domains |
| `suppressed` | 422 | Enrichment of an opted-out contact |
| `idempotency_conflict` | 409 | The idempotency key was reused with a different request |

Run states: `reserved` → `launching` → `running` → `succeeded`, `partial`, `failed` or `cancelled`. A run can
also end as `blocked`, when its access was revoked before launch, or `uncertain`, when the launch timed out. An
`uncertain` run is never resubmitted automatically; an admin reconciles it in Settings → Integrations → Usage.
A completed search with zero matches is `succeeded` with `result_count: 0`.

The maximum charge is reserved atomically before every dispatch:
- **Concurrent runs** can't exceed the tool or account budgets.
- **USD and credits** are separate ledgers.
- **Simulated accounts** never call the provider, cost nothing and label their runs, results and lead evidence `simulated`.
- **Apify runs** are also capped on Apify's side with `maxItems`, `timeout` and `maxTotalChargeUsd`.

### Prospecting

| Operation | Endpoint | Notes |
|---|---|---|
| Get work | `GET /prospecting/assignments` | Queues every scheduled window that is due (one run per profile and window, never twice) and returns queued runs, with their profile, for profiles you own or are accountable for. |
| See what is scheduled | `GET /prospecting/profiles` | Nadia and Raka. Only reads: `scheduler`, `queued_runs`, `running_runs`, `last_run`, and `services_to_review` for service names the CRM doesn't know. Check it before starting a similar search. |
| Claim | `POST /prospecting-runs/{id}/claim` | Exactly one claimant wins. A repeat by the same agent returns the claim. |
| Report | `PATCH /prospecting-runs/{id}` | `{status: completed / partial / blocked / failed, summary}`. The summary covers sources searched, unique candidates, duplicates, qualified, spend per unit, shortfalls, failures, coverage warnings and next steps. A successful empty search is `completed` with `qualified: 0`. |
| Run details | `GET /prospecting-runs/{id}` | Includes the tool runs linked to it |

Discovered leads go through `POST /leads` with:
- `source_type: "discovery"` and `source_name`
- `source_external_id`: the provider record id
- `tool_run_id` and `prospecting_run_id`, only when the CRM made them. A search the agent service scheduled itself goes in
  `agent_objective_ref` (`O-7`). All three stay on the lead after conversion.
- the qualification fields: `qualification_score` (0–100), `score_reasoning`, `buying_signals`, `inferred_needs`, `relevant_service`, `recommended_action`, `company_size` and `decision_maker_name`
- `company: {name, domain, country, industry, size}` and `contact: {name, title, email, email_status, linkedin_url}`

Companies are matched by domain and contacts by email, or created if they don't exist. Discovery leads for the same
company merge into one lead, keeping the evidence from every source. Leads naming different `project`s at the same
company stay separate.

### Admin (CRM admins signed in to the dashboard)

| Operation | Endpoint |
|---|---|
| Overview: accounts, tools, grants, runs, spend, profiles | `GET /admin/integrations` |
| Connect an account and test it (`mode: live` or `simulated`) | `POST /admin/integrations` |
| Change label, budgets or limits; enable or pause; rotate credentials (tested before they replace the old ones) | `PATCH /admin/integrations/{id}` |
| Remove an account (credentials destroyed, tools disabled, history kept) | `DELETE /admin/integrations/{id}` |
| Re-test an account | `POST /admin/integrations/{id}/test` |
| Add a tool (built-in operation or approved Apify Actor or task) | `POST /admin/tools` |
| Edit a tool; replace its grants `[{agent_key, allowed_fields}]` | `PATCH /admin/tools/{id}` |
| Reconcile an uncertain run | `POST /admin/tool-runs/{id}/resolve` |
| Prospecting profiles: create, edit, pause or resume, run now | `POST /admin/prospecting-profiles`, `PATCH /admin/prospecting-profiles/{id}`, `POST /admin/prospecting-profiles/{id}/run` |

Default grants when a tool is created (editable):

| Category | Agents |
|---|---|
| Company discovery | Nadia, Raka |
| Contact enrichment | Nadia, Raka, Adrian, Clara |
| Technical research | Nadia, Raka, Maya |
| Lead qualification | Nadia, Raka, Maya, Adrian |

Credentials are encrypted with AES-256-GCM using `CRM_CREDENTIALS_KEY` (base64, 32 bytes), which is kept outside
the database. To rotate the key, set `CRM_CREDENTIALS_KEY_VERSION` and list old keys in
`CRM_CREDENTIALS_PREVIOUS_KEYS` (`"1:<base64>"`). Credentials never appear in API responses, audit entries, logs
or anything sent to agents.

Installed providers: **Apify**, **Apollo** and **Instantly**. Instantly is read-only: lead lists and their leads,
with no campaign, send or enroll operations. Hunter.io, Google Maps and Reddit are listed in the UI as coming later.

## Events (CRM → agent service)

The outbox writes events in the same transaction as the change. `POST /outbox/dispatch` delivers
them in order to `AGENT_EVENTS_URL` with `X-Signature: sha256=<HMAC-SHA256(AGENT_EVENTS_SECRET, body)>`.
Failures back off exponentially. The receiver must verify the signature, deduplicate by `event_id`,
persist the event, then acknowledge with a 2xx. Envelopes never contain message bodies. Fetch them
through `GET /deals/{id}/context`.

```json
{
  "event_id": "8a1c…",
  "type": "buyer.replied",
  "schema_version": 1,
  "occurred_at": "2026-12-14T04:00:00Z",
  "deal_id": "…",
  "lead_id": null,
  "record_version": 12,
  "correlation_id": "task_75",
  "data": { "activity_id": "…", "channel": "whatsapp", "buyer_signal": "positive" }
}
```

Types: `tool_run.reserved`, `prospecting.requested`, `prospecting.reported`, `lead.created`, `deal.created`, `deal.stage_changed`, `deal.owner_changed`, `lead.owner_changed`, `deal.closed`,
`deal.handoff_ready`, `buyer.replied`, `contact.suppressed`, `follow_up.created`, `follow_up.updated`,
`follow_up.overdue`, `draft.revised`, `draft.sent`, `proposal.sent`, `approval.requested`,
`approval.decided`, `duplicate.resolved`, `cold_outreach.updated`.

`follow_up.overdue` comes from `crm.escalate_overdue_follow_ups()`, which pg_cron runs every 15 minutes
with no model involved. It carries `escalate_to: "nadia"`.

`lead.created` carries `source_type`, `source_name`, `owner` and `contact_suppressed`, so a receiver can tell whether an agent may
reply. `deal.handoff_ready` is written once per deal, even if the deal is reopened and won again.

`cold_outreach.updated` carries `cold_thread_id`, `status`, `step` and `reason_code`. Cancel open work for the thread unless the status is `active` or `proposed`.

## Setup

1. New installation: run `supabase/setup.sql` in the Supabase SQL Editor (safe to re-run). Existing one: back up, then run the files in
   `supabase/upgrades/` in number order. See [rollout-2027.md](./rollout-2027.md).
2. Set environment variables on the CRM deployment (see `.env.example`):

   | Variable | Purpose |
   |---|---|
   | `SUPABASE_SERVICE_ROLE_KEY` | Required by `/api/v1` |
   | `ADMIN_EMAIL`, `ADMIN_PASSWORD` | Admin login. The account is created on the first API call if it doesn't exist, then linked to the `admin` team member. This account owns every record agents create. Every user with the Admin role can approve or decline. The password is only used at creation, so changing it later in env does not reset it. |
   | `CRM_API_TOKEN` | Agent service token (long random string) |
   | `CRM_LARK_GATEWAY_TOKEN` | Separate token held only by the Lark gateway |
   | `CRM_WEBSITE_INTAKE_TOKEN` | Held by the website's server. Opens `POST /intake/website` only. Must differ from the other tokens. |
   | `CRM_REQUIRE_DRAFT_SEND_PHASES` | `true` refuses one-step send confirmations from the agent service. Off by default. |
   | `AGENT_EVENTS_URL`, `AGENT_EVENTS_SECRET` | Event delivery target and HMAC secret |
   | `CRM_CREDENTIALS_KEY` | Encrypts provider credentials (`openssl rand -base64 32`). Keep a backup; losing it means re-entering provider keys. `CRM_CREDENTIALS_KEY_VERSION` / `CRM_CREDENTIALS_PREVIOUS_KEYS` for rotation. |

3. Schedule `POST /api/v1/outbox/dispatch` (with the agent headers) every minute.
