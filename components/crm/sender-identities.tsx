'use client'

import { callV1 } from '@/lib/v1-client'
import type { Row } from '@/lib/crm-db'
import { PURPOSES, proposedSender } from '@/lib/outreach'
import { Panel, type FormSpec } from '@/components/crm/ui'
import { Button } from '@/components/ui/button'

const save = (sender: Row) => callV1('/outreach/settings', { sender }, 'PATCH')

/**
 * One sender identity per agent: address, name, signature, on or off. An identity gives no permission, so most
 * of them can only be prepared here. Permission, verification, readiness and the live route are shown apart. The database refuses what this screen does not offer.
 */
export function SenderIdentities({ route, senders, onForm, onCheck }: { route: Row; senders: Row[]; onForm: (f: FormSpec) => void; onCheck: (key: string, address: string) => void }) {
  const missing = senders.filter(s => !s.address)
  const edit = (s: Row): FormSpec => {
    const p = s.address ? s : proposedSender(s as { owner: string; name: string }, route as { sender_domain: string | null })
    return {
      title: `Sender identity: ${s.name}`, submit: 'Save', note: `Answers go to ${route.mailbox ?? 'the mailbox of the route'}. A changed address, name or signature withdraws the approvals of this sender.${s.address ? '' : ' It starts switched off.'}`,
      fields: [
        { key: 'address', label: 'Sender address', initial: p.address, required: true, hint: route.sender_domain ? `In ${route.sender_domain}` : undefined },
        { key: 'display_name', label: 'Name the recipient sees', initial: p.display_name ?? '', required: true, hint: 'The agent’s own name, never a person’s' },
        ...(route.inbox_mode === 'shared' ? [] : [{ key: 'reply_to', label: 'Reply address', initial: s.reply_to ?? route.mailbox ?? '', required: true }]),
        { key: 'signature', label: 'Signature', type: 'textarea' as const, initial: p.signature ?? '', required: true, hint: 'Starts with the name and says that it is an AI. Every email of this agent, also ordinary mail, has to end with exactly this text.' },
      ],
      run: v => save({ ...v, owner: s.owner }),
    }
  }
  const addAll: FormSpec = {
    title: 'Prepare the missing identities', submit: 'Prepare', fields: [],
    note: `${missing.map(s => proposedSender(s as { owner: string; name: string }, route as { sender_domain: string | null })).map(p => `${p.display_name} <${p.address}>`).join(', ')}. All of them start switched off. You can edit each one afterwards.`,
    run: async () => { for (const s of missing) await save(proposedSender(s as { owner: string; name: string }, route as { sender_domain: string | null })) },
  }
  const toggle = (s: Row): FormSpec => ({
    title: s.enabled ? `Switch off ${s.address}` : `Switch on ${s.address}`, submit: s.enabled ? 'Switch off' : 'Switch on', fields: [],
    note: s.enabled ? 'Nothing leaves from this address any more, and its open approvals are withdrawn. Answers are still read.' : 'Every email still needs its own approval, and the route has its own switch.',
    run: () => save({ owner: s.owner, enabled: !s.enabled }),
  })
  const status = (s: Row): [string, string] => {
    if (!s.address) return ['No identity yet', 'text-zinc-400']
    if (s.refused) return ['Prepared, switched off', 'text-zinc-400']
    if (!s.enabled) return ['Switched off', 'text-amber-300']
    const open = [s.differs, s.checks?.sender_identity, s.checks?.direct_reply].filter(Boolean).length
    return open ? [`Switched on, ${open} open`, 'text-amber-300'] : ['Switched on, ready', 'text-emerald-300']
  }
  return (
    <Panel title="Sender identities" hint="Every agent writes under its own name and says that it is an AI. The limits are for all senders together."
      action={missing.length > 0 && <Button size="sm" variant="outline" disabled={!route.sender_domain || !route.mailbox} onClick={() => onForm({ ...addAll, done: 'Prepared' })}>Prepare missing ({missing.length})</Button>}>
      {missing.length > 0 && !route.sender_domain && <p className="px-4 pt-3 text-xs text-amber-300">Enter the sending domain under “Provider and addresses” first.</p>}
      <ul className="divide-y divide-zinc-800">{senders.map(s => {
        const [text, tone] = status(s)
        const checks: [string, string][] = [['sender_identity', 'The provider lets it send'], ['direct_reply', 'Mail written to it directly']]
        return (
          <li key={s.owner} className="px-4 py-2.5 flex flex-wrap items-start gap-x-3 gap-y-1 text-xs">
            <div className="flex-1 min-w-56 space-y-0.5">
              <p className="text-zinc-200 break-words">{s.display_name ?? s.name}{s.address && <span className="text-zinc-400"> &lt;{s.address}&gt;</span>} <span className={tone}>· {text}</span></p>
              <p className="text-zinc-500">{s.role ? `${s.role}. ` : ''}{s.purposes && `Writes to: ${s.purposes.length ? s.purposes.map((x: string) => PURPOSES[x] ?? x).join('; ') : 'nobody'}.`}</p>
              {s.refused && <p className="text-zinc-500">Cannot be switched on: {s.refused}.</p>}
              {s.address && <p className="text-zinc-500">Answers go to {s.reply_to}. Signature: {(s.signature ?? 'none').split('\n').filter(Boolean).join(' / ')}{s.sent > 0 && `. ${s.sent} sent`}</p>}
              {s.address && s.version && (
                <p className="text-zinc-500">Address {s.verified ? 'verified' : 'not verified yet'}{s.verified_at && ` (last checked ${new Date(s.verified_at).toLocaleDateString('en-GB', { day: 'numeric', month: 'short', year: 'numeric' })})`} · {s.ready ? 'ready' : 'not ready'} · {s.live ? 'can send approved emails now' : 'sends nothing now'} · version {s.version}</p>
              )}
              {s.differs && (s.enabled || s.differs.includes('another')) && <p className={s.enabled ? 'text-amber-300' : 'text-zinc-500'}>Not the same in both systems: {s.differs}.</p>}
              {s.enabled && s.checks && checks.map(([key, label]) => (
                <p key={key} className={s.checks[key] ? 'text-amber-300' : 'text-emerald-300'}>{label}: {s.checks[key] ?? 'in order'} <button type="button" className="text-indigo-400 underline" onClick={() => onCheck(key, s.address)}>Record evidence</button></p>
              ))}
            </div>
            <Button size="sm" variant="ghost" onClick={() => onForm(edit(s))}>{s.address ? 'Edit' : 'Prepare'}</Button>
            {s.address && (s.enabled || !s.refused) && <Button size="sm" variant="ghost" onClick={() => onForm(toggle(s))}>{s.enabled ? 'Switch off' : 'Switch on'}</Button>}
          </li>
        )
      })}</ul>
    </Panel>
  )
}
