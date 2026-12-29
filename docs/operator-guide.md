# Operator guide

For the person running sales in the CRM. It covers the first pilot, daily use and how money and hours are recorded.
API details are in [`api-v1.md`](./api-v1.md). Release steps are in [`rollout-2027.md`](./rollout-2027.md).

## 1. Run a small pilot

The pilot lasts ten working days and uses no paid tools and no sending. It works with the profiles, leads and
inbox the CRM already had; the templates only save typing.

### Switch the agent service to pilot mode

The release leaves the agent service switched off. The pilot profiles below run only with these settings in its `.env`:

| Setting | Value | Why |
|---|---|---|
| `TOOLS_MODE` | `crm` | With `off`, the agents never collect searches from the CRM, and *Run now* stays queued. This also lets agents use provider tools, so pause those in the CRM first. |
| `PROSPECTING_ENABLED` | `true` | Allows searches |
| `PROSPECTING_MAX_RUNS_PER_DAY` | `0` first, then `1` | `0` lets you pause older searches before any of them starts |
| `MAIL_ENABLED` | `false` | You send approved messages yourself |

1. Pause every live provider account in Settings → Integrations.
2. Apply the settings with the limit at `0`, restart the coordinator and send `/resume` in Lark.
3. Send `/objectives` and write down what is active. Ask Nadia to pause each one, then send `/objectives` again to check.
4. Set the limit to `1` and restart the coordinator.

### Before you start

1. **List what is already running.** Open Settings → Integrations → Prospecting and write down each profile, its schedule and
   whether it is active. Then ask Nadia which standing objectives she keeps on the agent side.
2. **Choose one scheduler for each search.** If Nadia already runs a search, don't also schedule it here. Pause the one
   you don't need.
3. **Inspect in the dashboard only.** `GET /api/v1/prospecting/assignments` is not a read-only check: it queues every
   scheduled window that is due. The Prospecting tab does not.
4. **Check the paid tools.** In Settings → Integrations, provider accounts and tools for paid services should be paused.
   Leave mail delivery off.

A new profile made without a template starts **active**, with 100 discoveries and 20 qualifications on weekdays. Those are
the defaults of the database, not proof of what your existing profiles use, so read each profile.

### Create the pilot profiles

In the Prospecting tab, choose **Indonesian integrators** and then **Overseas remote assignments**. Each template opens as
a form and is saved **paused**. Existing profiles are not changed.

| | Indonesian integrators | Overseas remote assignments |
|---|---|---|
| Looks for | Integrators with public evidence of a specific work package, outside the central bank | Remote work that allows delivery from Indonesia |
| Markets | Indonesia | Singapore and Malaysia first, then Australia and the US |
| Day | Monday | Wednesday |
| Results | At most three | At most three |

The limit of three is an instruction in the notes to Raka. The discovery goal is a target, and **the system does not stop at it**.
If a run brings back more than three, pause the profile and correct the brief.

For the first run, leave the profile paused and choose **Run now** once. The agents collect it within about five minutes.
Resume the profile, which starts its weekly schedule, only after you have reviewed that run.

### Each week

Plan **seven sales hours for domestic work and three for overseas work**. Record them with *Log sales hours* on the lead or
deal, so Reports can show what each source costs.

For each candidate, record:

- the evidence, and the legitimate route to the buyer
- how long the research took
- the decision (pursue, research, monitor or skip) and the reason

Submit marketplace bids and tenders through the platform or channel they prescribe. The CRM does not send LinkedIn or
marketplace messages: you send them, then confirm in the Inbox.

### Judge the result

Aim for at least three credible approaches among the first six candidates.

| What you see | What to do |
|---|---|
| Fewer than three are credible | Change the sources before running more searches |
| Credible buyers, no replies | Check that messages arrive and what they say before adding volume |
| Replies but no fit | Change the buyer type or the service you offer |
| At least three credible approaches, with replies | Review the pilot, then decide whether to widen it |

## 2. Daily use

1. Open **Overview**. *Today's decisions* shows up to three things: buyer replies and submission deadlines first, then overdue
   follow-ups, then approvals. Anything else that is urgent is listed below them with a link.
2. Work through the **Inbox**. Each kind of work has a tab, with a number when something is waiting. It opens on the first tab with work in it.
   *My actions* shows only what is yours.
3. Open the **Pipeline** and choose *Missing a next step*. Every active deal needs an owner, a next action and a review date.

### Website enquiries

An enquiry from the website appears in the Inbox under *Unanswered buyer messages* and as a lead owned by Adrian. The lead shows what
the visitor chose and wrote, their budget in their own words, and the page they came from.

- The budget is not a fee. Leave the deal unpriced until we quote.
- A visitor who picks *partnership* is not yet a partner. Set the buyer type after you know who pays us.
- The country is empty on purpose. The language of the form doesn't tell you where the buyer is.
- If Adrian is not active, or the person has opted out before, the enquiry comes to you instead and nobody is asked to reply.

Turning a lead into a deal is your decision. The agents can recommend it, but only a signed-in person can do it.

### Remove a lead

For a real lead you don't want, choose **Decision → Skip**. The lead and its history stay, and the agents don't add the same listing again.

For a test or a mistake, admins can delete it: open the lead and click **Delete lead** at the bottom. The CRM shows what goes with it and asks
you to confirm. This cannot be undone. The company, the contact and any opt-out stay.

A lead has to stay when it became a deal, has costs or hours recorded, was sent cold emails that ended without an answer, or has an email on its
way. Stop active cold outreach first.

### Emails the agents send

When you approve an email that an agent wrote, the agent service sends it from that agent's address, normally within two minutes. Until then
it is listed under *Approved, not sent* as *The agents are sending this*, without buttons. You don't have to do anything.

If it is still there 15 minutes after your approval, look for a message in Lark: their email may be off or paused, or they refused it. Only then
the button **I sent it** appears. Click it only after you have sent the email yourself, because the agents won't send it afterwards.
Messages on other channels, and text you wrote yourself, always wait for you to send them.

### Emails to check

This Inbox section appears only when an approved email from the agents ended without a clear answer from the mail server. The CRM has not
recorded it as sent, and it will not be sent again by itself.

1. Ordinary email: look in the *Sent* folder of the mailbox. Cold email: look for the recipient in the Bulko dashboard. The CRM also shows here what Bulko reported.
2. Choose **It went out** or **It did not go out**.

Choose *It did not go out* only when you are sure. The draft can then be sent again.

### Review emails: the daily page

**Inbox → Review … drafts** opens one page with everything that waits for your yes or no, one email after the other: buyer replies first, then
first contacts, then follow-ups. If the digest is on, a private Lark message with this link arrives at the time you chose. It says how many
wait, never who.

1. Read the email. It is shown exactly as it will be sent, with sender, recipient and the reason for writing.
2. Choose **Approve this email**, or for a first contact **Confirm as cold email and approve**. That is one decision, not two.
3. Otherwise choose **Edit**, **Send back**, **Skip**, **Postpone** or **Stop**. The next email appears by itself.

There is no button for several at once. A changed text comes back for approval, with the changes marked. Items *on hold* say what is missing, and
don't count as waiting. **They answered elsewhere** records a WhatsApp, call or LinkedIn answer and stops the outreach at once. You don't have to
approve anything again in Lark.

**Pause all sending** is on this page and in Settings → Cold email. In Lark, `/pause email` does the same. Approvals are kept, answers and
opt-outs are still processed, and only an admin resumes it here. After a pause emails leave one by one, not all at once.

### Which address an email leaves from

| Email | Leaves from | Needs |
|---|---|---|
| Answer to a buyer, running business, enquiry, referral | The agent's normal address (Hostinger) | Your approval |
| First contact and its follow-ups | The outreach address, sent by Bulko. Answers arrive in the shared mailbox at Hostinger. | Your approval, and an outreach route that is ready |
| To somebody the CRM doesn't know, not marked as cold | It doesn't | **Mark as cold email**, or **They know us** with a sentence about how |

The CRM never changes from one route to the other by itself, also not when a provider is down. The older *Emails* pages (templates and scheduled
mail) refuse everybody who has not been in contact with us, and since upgrade 005 also an address that the CRM doesn't know. Colleagues with a login are allowed.

### Who writes, and who has the conversation

| Agent | Writes to buyers | From |
|---|---|---|
| Raka | First contacts and their follow-ups | The outreach address |
| Adrian | Interested buyers, requirements, prices, proposals | His ordinary address |
| Nadia | Partnerships, executives, escalations, high-value and long-term clients. No prices, discounts, dates or scope | Her ordinary address |
| Maya, Clara, Victoria, Daniel | Nobody. They help inside the team | |

- **One owner at a time.** The owner is on the lead or the deal. Another agent's draft in that conversation is refused.
- **Handovers are on record** with who, why and when, under *Handovers* on the lead and on the deal. Drafts and approvals of the previous owner end. The new owner's first email says from whom
  it takes over.
- You can change the owner yourself on the lead or the deal at any time. That is recorded as a handover as well.
- **Nadia starts no contact.** If you ask her to write to somebody new, choose **They know us** on the draft and say how, or let Raka do it as a cold email.
- The check for prices and promises in Nadia's texts looks for typical wording and can miss one. Read the text before you approve it.

### Signatures

Every agent has its own signature, in Settings → Cold email → *Sender identities*. It starts with the agent's name, says that it is an AI and names ScaleJade.

- As soon as an agent has one, **every** email of that agent has to end with it, also ordinary mail. Without it no approval is possible, and it is checked again right before sending.
- Changing it withdraws the open approvals of that agent. Do it when nothing is waiting.
- Enter signatures only after the agent service was updated too.

### Get outreach ready

**Settings → Cold email → Outreach readiness** lists what is missing, who fixes it and how. It has three stages.

| Stage | What it allows | Main requirements |
|---|---|---|
| Set up | Nothing is sent | Provider, return mailbox, sender address, approver |
| Controlled test | Email to your own test inboxes only | Sender identity, SPF, DKIM, DMARC, return mailbox is being read |
| Live | Email to real prospects | Written provider permission, headers of a received message, real answer, bounce, "no" and Lark tests, a reviewed country with a calendar |

- **Record evidence** asks what you saw, where and until when it is valid. A simulated result never counts. Published DNS doesn't prove that a
  received message passed.
- Nothing switches itself on. When everything is there, the approver presses the button and writes down the launch decision.
- Changing the provider, server, domain or mailbox switches the route off, voids its evidence and withdraws unused approvals.
- **Sender identities** lists every agent with address, name, role, signature and what it may write. *Prepare missing* fills in the ones that aren't there, all switched off. Only Raka's can be
  switched on, because only Raka may write cold emails. *Address verified*, *ready* and *can send approved emails now* are three different things, shown apart. A changed identity withdraws the approvals of that sender, and a new address needs its own evidence. The founder's and the general address go into
  *Reserved addresses* under *Provider and addresses*.
- With Bulko the page shows **Sending**, **Receiving answers** and **Delivery reports** separately, each with one next step.
- **Countries** start as *not reviewed*, and nobody there is written to. Record what you or your adviser concluded, with sources and an expiry date.
  Keep *only with permission* unless the review says otherwise.

### Delivery reports from Bulko

Bulko tells the CRM by itself what happened to an email. You only act when Settings → Cold email → *Delivery reports* says so.

| It says | Do this |
|---|---|
| Nothing arrived yet | Create the webhook in Bulko and press *Send test event* there |
| Reports were refused | The secret in the CRM and in Bulko differ. Copy it again. |
| A report matched nothing | Look at it. *Set aside* it with a reason, or *Try again* if the email was recorded late. |
| A report could not be applied | *Try again*. Outreach waits until it is solved. |

**If Bulko switched the webhook off** (after 50 failures in a row): repair the CRM first, then in Bulko → Webhooks press *Send test event* and switch it on again. Compare the
bounces, complaints and unsubscribes in Bulko's dashboard since the last report with the CRM, and enter missing ones with **Enter by hand**. Unsubscribes come first.
Pause outreach until that is done.

A person who unsubscribed, complained or whose address doesn't exist stays on the list for good. Nobody can remove them by a click.

### Prepare first emails automatically

**Settings → Cold email → Weekly plan** is off. When you switch it on, Raka drafts one first email for each qualified lead that is allowed to get one,
at most three a day by default, and stops while nine are waiting. It starts no search and sends nothing. A lead counts when it is marked
*pursue*, has a business address with a source, a dated fact from the last 120 days, and nobody at that company was approached in 90 days.

The plan next to it (five Indonesian integrators, three Singapore or Malaysia partners, five Indonesian distributors, two Indonesian payment companies)
is only a plan. It says when no search covers a line, so that an empty list isn't taken for *nobody fits*.

### The outreach week

**Reports → Outreach, last 7 days** counts companies researched, qualified and contacted, emails accepted, bounces, opt-outs, interested people, meetings,
priced scopes and paid work, per country and kind of buyer. *Unknown* is not zero. Whether an email reached the inbox or the spam folder is always
unknown here.

### Cold email

A *cold email* is a first email to someone who has never been in contact with us. When nobody answers, the CRM plans at most two follow-ups and
then archives the thread. It never sends anything by itself. This is off until an admin switches it on in **Settings → Cold email**.

You decide three things: that an email really is cold, the exact text of each email, and whether to write again after a long silence.

| Working day | What happens | What you do |
|---|---|---|
| 0 | The mail server accepts the first email. The count starts here, not at your approval. | Confirm *cold*, approve the text |
| 4 | Raka drafts one follow-up in the same thread | Approve, edit or skip |
| 10 | Raka reviews whether a second one is useful. If so, he drafts it. | Approve, edit or skip |
| 15 | Still silent: archived as *no response* | Nothing |
| 90 | *Write again…* appears | Only if there is a new, verified reason |

Days are working days where the recipient works. A late step moves the later ones, so emails never bunch up. Skipping day 4 also ends day 10.

**Where to work.** *Cold email to review* in the Inbox shows what needs you today. *All cold email* has every thread by status. Each one shows the
next step in the recipient's time, the last email, why the person is eligible, the reason for a pause and the history. *Why this email* is for you
only. These controls never change the deal stage.

- **Edit text** makes a new revision and asks for its approval. The earlier approval stops counting.
- An approved email goes out between 09:00 and 16:00 in the recipient's working hours, so it may wait until the next working day.
- **Pause** keeps the draft. If a draft was approved before a pause and doesn't go out afterwards, save the text again and approve that revision.
- **Archive** doesn't block the person and doesn't lose the deal. **Stop** ends the thread for good.

**When someone answers.** Any answer on any channel pauses the thread before anyone reads it. Record the answer on the lead or deal with its meaning:
a positive one goes to Adrian, a rejection closes it, a later date sets one reminder. A plain "no", "stop" or "unsubscribe" suppresses the person at
once, and nobody writes back.

**What the system can't always see.** Use **Record mail…** on the thread when you notice one of these yourself:

| Situation | Why it can be missed |
|---|---|
| Out of office | Only clear dates in English and Indonesian are read. Without one the thread waits for you. |
| Bounce or complaint | Some mail servers send free text, and complaint reports reach us only if the provider forwards them |
| An answer from another address | It doesn't match the thread if the message carries no reference to our email |
| A call, WhatsApp or LinkedIn answer | Log it as an activity. Until then the CRM doesn't know. |

**Working calendars.** For each country, enter the public holidays from the official list and the period for which the list is complete. Outside it, nothing is
planned or sent. Friday prayers and shorter Ramadan hours are not in the calendar: postpone the step instead. The United States is on hold until we
have a postal address to print, and Germany because it generally needs consent.

### Before you switch cold email on

The technical checks below are also items in *Outreach readiness*. Record the evidence there: without it the route stays off.

- [ ] **SPF** lists the server that sends our mail, **DKIM** signs it, and **DMARC** has a policy and a report address somebody reads. A test email to an
      outside mailbox shows `spf=pass`, `dkim=pass` and `dmarc=pass`.
- [ ] **Answers are read.** Send a test email from an alias and answer it from outside. It must appear in the CRM within a few minutes.
- [ ] **Automatic replies and bounces are noticed.** Test one out-of-office reply and one address that doesn't exist.
- [ ] **Suppression works.** Answer a test email with "no". The contact must show *do not contact*, and an approved draft to them must be refused.
- [ ] **Calendars** are complete for the countries you start with.
- [ ] **The approver** in Settings is the right person, and has a Lark ID.
- [ ] **Singapore:** open the Spam Control Act 2007 on sso.agc.gov.sg and check sections 6 and 7 against the text in the agents' `knowledge/outreach.md`:
      when a message has a Singapore link, and the three volume limits (24 hours, 30 days, one year). That text was written without access to the page.
- [ ] **Volume** in *All cold email* is far below those limits, follow-ups included. Emails sent outside the CRM and not logged are missing from it.
- [ ] Legal advice for each country you write to. The CRM can't give it.

### The cold email pilot

The pilot answers one question: does a second follow-up help? Start it for one kind of buyer in **Settings → Cold email**. From then on, each company whose
second follow-up was reviewed as useful is put in a group at random: **A** gets no second follow-up, **B** may get one. A company stays in its group. Earlier
companies are not added. The result is under **Reports**.

Every company counts in the group it was assigned to, whatever was sent. Each has a window from its first email until 20 working days later.

| Number | Meaning |
|---|---|
| Positive answers, finished windows | Companies with at least one answer marked *positive* in the window, out of companies whose window has ended |
| Qualified meetings, finished windows | The same for a logged meeting while the lead was qualified, or its deal was past *New* |
| Window still open | Companies whose 20 days aren't over. They are not in the two rates above. |
| With any answer | Any logged incoming message in the window. Automatic replies don't count. |
| Answered after archiving | The person answered after the thread was archived |
| Emails accepted | Emails the mail server took. It doesn't say they were read. |
| Without a second follow-up | Includes group B companies where it was skipped, stopped or not yet sent |
| Opportunities, Won in the window | Deals of these companies created, or won, before the window ended |
| Won later | Won after the window. Kept apart, because the two groups had different time to get there. |
| Opted out, Complained, Bounced | Companies with at least one, in the window |
| With missing data | An answer nobody classified, a send nobody settled, or a won deal without an amount |
| Window on an incomplete calendar | The end was estimated because a working calendar was missing |
| Never assigned | Reached day 10 during the pilot but had no useful second follow-up, or the company couldn't be identified |

Opened emails are not measured, because mail programs open messages by themselves. With fewer than 100 finished windows in a group, read the result as a
direction only. A difference of one or two companies means nothing.

### The three saved views

| View | What is in it |
|---|---|
| Domestic Enterprise | Institutions in Indonesia that buy directly |
| Technology Partnerships | Agencies and integrators, in any country |
| International Projects | Buyers in a known country outside Indonesia |

An agency in Singapore is in both of the last two, so don't add the views together. *All opportunities* counts each deal once and
also holds small domestic businesses and deals that are not classified. The filters are in the page address, so you can
bookmark or share any view.

### Fees

| Status | Use it when |
|---|---|
| Unpriced | You don't know the fee. It is counted, but not added to any total. |
| Internal estimate | You have a guess |
| Quoted fee | The buyer has a price from us |
| Agreed fee | The buyer accepted it |

Enter **our** fee, not the buyer's budget or a partner's contract with their client.

### Active, and buyer confirmed

Every open deal in the forecast is *active*. A deal is *buyer confirmed* only when you mark the message or meeting in
which the buyer describes a current scope or a decision to buy. Moving a deal to Discovery does not confirm it.

If a buyer postpones, set the forecast to **Monitor** with a review date. Nothing is closed just because it is quiet.
Closing a deal as lost needs a reason and an explanation.

## 3. Money (admins only)

Record these on the deal page. Finance adds them up.

1. **Before quoting:** add an estimate. Leave unknown fields empty and enter 0 where there is no cost. You see the
   contribution, the contribution per founder hour, and what is missing.
2. **After winning:** record the order, with its reference and the payments you expect. Winning alone records no money.
3. **When you invoice:** record the invoice. The CRM does not send it.
4. **When money arrives:** record the payment with the bank or payout reference. The same reference cannot be recorded twice.
   If a platform kept a fee, enter it under *Withheld*, and don't add it again as a cost.
5. **When work is complete:** confirm the earned amount with evidence. Only this counts towards the annual target.
6. **When all costs are in:** confirm the costs. Until then, contribution is shown as unknown.

Mistakes are corrected with a new entry, never by editing: a credit, a refund, a reversal or a correction. Both entries stay in
the history.

**Several currencies.** Finance shows each currency, plus a total in the reporting currency. An amount without an exchange
rate is left out of that total, and the total is marked incomplete. Use *Add rate* to record the rate, its date and its source.

**Several deals with one combined estimate.** Add it under *Planning estimates* in Finance. It appears once and in no total.
Don't put the combined amount on each deal, and don't guess the split.

This is a management view. It is not the accounts and does not calculate tax. Amounts exclude VAT.

## 4. Partners and hours

**Partners.** Open the company and choose *Track as partner*. The statuses *First paid engagement* and *Repeat partner* need
confirmed receipts on one project and on two. Two payments for one project count once. A lost opportunity does not change the relationship.

**Hours (admins only).** In Capacity, add the founders and enter their weekly hours, including sales, administration and other commitments.
Until hours are entered, availability is shown as not entered. Add proposed work before you quote: a week turns amber
if the work would not fit. Confirm it only after the deal is won. The CRM never commits to a contractor for you.
