'use client'

import { useCallback, useEffect, useMemo, useState } from 'react'
import { toast } from 'sonner'
import { format } from 'date-fns'
import {
  Loader2, Plus, PlugZap, RefreshCw, Pause, Play, KeyRound, Trash2, SlidersHorizontal, Pencil, Wrench,
  CheckCircle2, XCircle, AlertTriangle, Rocket, Wallet, Target,
} from 'lucide-react'
import { callV1 } from '@/lib/v1-client'
import { SERVICES, labelOf, serviceKeys } from '@/lib/commercial'
import { PILOT_PROFILES, type PilotProfile } from '@/lib/integrations/pilot'
import { cn } from '@/lib/utils'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Label } from '@/components/ui/label'
import { Textarea } from '@/components/ui/textarea'
import { Select } from '@/components/ui/select'
import { RowActions } from '@/components/ui/dropdown-menu'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog'

/* eslint-disable @typescript-eslint/no-explicit-any */
type Row = Record<string, any>
type Overview = {
  providers: Row[]; accounts: Row[]; tools: Row[]; runs: Row[]; profiles: Row[]; prospecting_runs: Row[]; agents: Row[]
  spend: { by_account: Record<string, Record<string, { today: number; period: number; runs: number }>>; by_tool: Record<string, Record<string, { today: number; period: number }>> }
}

const CATEGORIES = [
  { value: 'company_discovery', label: 'Company discovery' },
  { value: 'contact_enrichment', label: 'Contact enrichment' },
  { value: 'technical_research', label: 'Technical research' },
  { value: 'lead_qualification', label: 'Lead qualification' },
  { value: 'list_access', label: 'List access' },
]
const catLabel = (c: string) => CATEGORIES.find(x => x.value === c)?.label ?? c
const DAYS = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun']
const ROW = 'grid grid-cols-[minmax(0,1fr)_8rem_2.25rem] items-center gap-4 px-4 py-3'
const money = (n: number | null | undefined, unit: string) =>
  n == null ? '—' : unit === 'USD' ? `$${Number(n).toFixed(2)}` : `${Number(n).toLocaleString()} cr`
const csv = (v: string) => v.split(',').map(s => s.trim()).filter(Boolean)

function Pill({ children, tone = 'zinc' }: { children: React.ReactNode; tone?: 'zinc' | 'green' | 'red' | 'amber' | 'indigo' }) {
  const t = {
    zinc: 'text-zinc-400 border-zinc-700', green: 'text-emerald-400 border-emerald-800/60 bg-emerald-950/30',
    red: 'text-red-400 border-red-800/60 bg-red-950/30', amber: 'text-amber-300 border-amber-800/60 bg-amber-950/30',
    indigo: 'text-indigo-300 border-indigo-800/60 bg-indigo-950/30',
  }
  return <span className={cn('text-[11px] leading-none border rounded-full px-2 py-1 whitespace-nowrap', t[tone])}>{children}</span>
}

const statusTone = (s: string) => s === 'active' || s === 'succeeded' || s === 'completed' ? 'green'
  : s === 'error' || s === 'failed' || s === 'blocked' ? 'red'
  : s === 'paused' || s === 'partial' || s === 'uncertain' || s === 'untested' ? 'amber' : 'zinc'

function Section({ title, hint, action, children }: { title: string; hint?: string; action?: React.ReactNode; children: React.ReactNode }) {
  return (
    <section className="space-y-2">
      <div className="flex items-end justify-between gap-3">
        <div>
          <h3 className="text-sm font-semibold text-zinc-100">{title}</h3>
          {hint && <p className="text-xs text-zinc-500">{hint}</p>}
        </div>
        {action}
      </div>
      <div className="bg-zinc-900 border border-zinc-800 rounded-xl divide-y divide-zinc-800">{children}</div>
    </section>
  )
}

const Empty = ({ text }: { text: string }) => <p className="px-4 py-6 text-center text-xs text-zinc-600">{text}</p>

function Field({ label, hint, children, className }: { label: string; hint?: string; children: React.ReactNode; className?: string }) {
  return (
    <div className={cn('space-y-1.5', className)}>
      <Label>{label}</Label>
      {children}
      {hint && <p className="text-[11px] text-zinc-500">{hint}</p>}
    </div>
  )
}

function DialogFooter({ busy, onCancel, onSave, label }: { busy: boolean; onCancel: () => void; onSave: () => void; label: string }) {
  return (
    <div className="flex justify-end gap-2 mt-6">
      <Button variant="ghost" onClick={onCancel}>Cancel</Button>
      <Button onClick={onSave} disabled={busy}>{busy && <Loader2 className="w-4 h-4 animate-spin" />}{label}</Button>
    </div>
  )
}

function parseJson(text: string, name: string, fallback: unknown) {
  if (!text.trim()) return fallback
  try { return JSON.parse(text) } catch { throw new Error(`${name} is not valid JSON`) }
}

// ─── Accounts ─────────────────────────────────────────────────────────────────

function ConnectDialog({ open, providers, onClose, onSaved }: { open: boolean; providers: Row[]; onClose: () => void; onSaved: () => void }) {
  return (
    <Dialog open={open} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-lg">{open && <ConnectForm providers={providers} onClose={onClose} onSaved={onSaved} />}</DialogContent>
    </Dialog>
  )
}

function ConnectForm({ providers, onClose, onSaved }: { providers: Row[]; onClose: () => void; onSaved: () => void }) {
  const available = providers.filter(p => p.status === 'available')
  const [provider, setProvider] = useState(available[0]?.provider ?? '')
  const [label, setLabel] = useState('')
  const [mode, setMode] = useState('live')
  const [creds, setCreds] = useState<Record<string, string>>({})
  const [budget, setBudget] = useState({ unit: 'USD', daily: '', monthly: '', rate: '', concurrency: '2' })
  const [busy, setBusy] = useState(false)
  const p = providers.find(x => x.provider === provider)

  const save = async () => {
    setBusy(true)
    try {
      const res = await callV1<{ test: Row | null }>('/admin/integrations', {
        provider, label: label || p?.name, mode, credentials: mode === 'live' ? creds : undefined,
        budget_unit: budget.daily || budget.monthly ? budget.unit : null,
        daily_budget: budget.daily ? Number(budget.daily) : null, monthly_budget: budget.monthly ? Number(budget.monthly) : null,
        rate_limit_per_minute: budget.rate ? Number(budget.rate) : null, max_concurrency: Number(budget.concurrency) || 2,
      })
      if (res.test && !res.test.ok) toast.error(`Saved, but the connection test failed (${res.test.errorKind}): ${res.test.error}`)
      else toast.success(mode === 'simulated' ? 'Simulated account added' : 'Connected and tested')
      onSaved(); onClose()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }

  return (
    <>
      <DialogHeader><DialogTitle>Connect a provider</DialogTitle></DialogHeader>
      <div className="space-y-3">
        <Field label="Provider">
          <Select value={provider} onValueChange={setProvider} options={providers.map(x => ({
            value: x.provider, label: x.name, hint: x.status === 'planned' ? 'coming later' : undefined, disabled: x.status !== 'available',
          }))} />
          {p && <p className="text-[11px] text-zinc-500">{p.summary}</p>}
        </Field>
        <div className="grid grid-cols-2 gap-3">
          <Field label="Account label"><Input value={label} onChange={e => setLabel(e.target.value)} placeholder={`${p?.name ?? ''} main`} /></Field>
          <Field label="Mode">
            <Select value={mode} onValueChange={setMode} options={[
              { value: 'live', label: 'Live', hint: 'calls the provider' },
              { value: 'simulated', label: 'Simulated', hint: 'test fixtures, no cost' },
            ]} />
          </Field>
        </div>
        {mode === 'live' && p?.credential_fields.map((f: Row) => (
          <Field key={f.name} label={f.label} hint={f.help}>
            <Input type={f.secret ? 'password' : 'text'} autoComplete="off" value={creds[f.name] ?? ''} placeholder={f.placeholder}
              onChange={e => setCreds(c => ({ ...c, [f.name]: e.target.value }))} />
          </Field>
        ))}
        <div className="rounded-lg border border-zinc-800 p-3 space-y-3">
          <p className="text-xs text-zinc-400">Account limits (optional). Paid runs are also capped per tool.</p>
          <div className="grid grid-cols-3 gap-3">
            <Field label="Budget unit"><Select size="sm" value={budget.unit} onValueChange={v => setBudget(b => ({ ...b, unit: v }))} options={[{ value: 'USD', label: 'USD' }, { value: 'credits', label: 'Credits' }]} /></Field>
            <Field label="Daily"><Input className="h-9" value={budget.daily} onChange={e => setBudget(b => ({ ...b, daily: e.target.value }))} placeholder="—" /></Field>
            <Field label="Monthly"><Input className="h-9" value={budget.monthly} onChange={e => setBudget(b => ({ ...b, monthly: e.target.value }))} placeholder="—" /></Field>
            <Field label="Calls / minute"><Input className="h-9" value={budget.rate} onChange={e => setBudget(b => ({ ...b, rate: e.target.value }))} placeholder="—" /></Field>
            <Field label="Max concurrent"><Input className="h-9" value={budget.concurrency} onChange={e => setBudget(b => ({ ...b, concurrency: e.target.value }))} /></Field>
          </div>
        </div>
      </div>
      <DialogFooter busy={busy} onCancel={onClose} onSave={save} label={mode === 'live' ? 'Connect & test' : 'Add'} />
    </>
  )
}

function AccountEditDialog({ account, rotate, onClose, onSaved, providers }: {
  account: Row | null; rotate: boolean; onClose: () => void; onSaved: () => void; providers: Row[]
}) {
  return (
    <Dialog open={!!account} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-lg">
        {account && <AccountEditForm key={account.id + String(rotate)} account={account} rotate={rotate} onClose={onClose} onSaved={onSaved} providers={providers} />}
      </DialogContent>
    </Dialog>
  )
}

function AccountEditForm({ account, rotate, onClose, onSaved, providers }: { account: Row; rotate: boolean; onClose: () => void; onSaved: () => void; providers: Row[] }) {
  const p = providers.find(x => x.provider === account.provider)
  const [creds, setCreds] = useState<Record<string, string>>({})
  const [f, setF] = useState({
    label: account.label, unit: account.budget_unit ?? 'USD', daily: account.daily_budget ?? '', monthly: account.monthly_budget ?? '',
    rate: account.rate_limit_per_minute ?? '', concurrency: String(account.max_concurrency ?? 2),
  })
  const [busy, setBusy] = useState(false)
  const save = async () => {
    setBusy(true)
    try {
      const body = rotate ? { credentials: creds } : {
        label: f.label, budget_unit: f.daily || f.monthly ? f.unit : null,
        daily_budget: f.daily === '' ? null : Number(f.daily), monthly_budget: f.monthly === '' ? null : Number(f.monthly),
        rate_limit_per_minute: f.rate === '' ? null : Number(f.rate), max_concurrency: Number(f.concurrency) || 2,
      }
      await callV1(`/admin/integrations/${account.id}`, body, 'PATCH')
      toast.success(rotate ? 'New credentials tested and saved' : 'Saved')
      onSaved(); onClose()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }
  return (
    <>
      <DialogHeader><DialogTitle>{rotate ? 'Rotate credentials' : 'Account settings'} · {account.label}</DialogTitle></DialogHeader>
      {rotate ? (
        <div className="space-y-3">
          <p className="text-xs text-zinc-500">The new credentials are tested first. If the test fails, the current ones stay in place.</p>
          {p?.credential_fields.map((fl: Row) => (
            <Field key={fl.name} label={fl.label} hint={fl.help}>
              <Input type={fl.secret ? 'password' : 'text'} autoComplete="off" value={creds[fl.name] ?? ''} onChange={e => setCreds(c => ({ ...c, [fl.name]: e.target.value }))} />
            </Field>
          ))}
        </div>
      ) : (
        <div className="space-y-3">
          <Field label="Label"><Input value={f.label} onChange={e => setF(x => ({ ...x, label: e.target.value }))} /></Field>
          <div className="grid grid-cols-3 gap-3">
            <Field label="Budget unit"><Select size="sm" value={f.unit} onValueChange={v => setF(x => ({ ...x, unit: v }))} options={[{ value: 'USD', label: 'USD' }, { value: 'credits', label: 'Credits' }]} /></Field>
            <Field label="Daily budget"><Input className="h-9" value={f.daily} onChange={e => setF(x => ({ ...x, daily: e.target.value }))} placeholder="none" /></Field>
            <Field label="Monthly budget"><Input className="h-9" value={f.monthly} onChange={e => setF(x => ({ ...x, monthly: e.target.value }))} placeholder="none" /></Field>
            <Field label="Calls / minute"><Input className="h-9" value={f.rate} onChange={e => setF(x => ({ ...x, rate: e.target.value }))} placeholder="none" /></Field>
            <Field label="Max concurrent"><Input className="h-9" value={f.concurrency} onChange={e => setF(x => ({ ...x, concurrency: e.target.value }))} /></Field>
          </div>
        </div>
      )}
      <DialogFooter busy={busy} onCancel={onClose} onSave={save} label={rotate ? 'Test & replace' : 'Save'} />
    </>
  )
}

function AccountsTab({ data, reload }: { data: Overview; reload: () => void }) {
  const [connect, setConnect] = useState(false)
  const [edit, setEdit] = useState<{ account: Row; rotate: boolean } | null>(null)
  const [busy, setBusy] = useState<string | null>(null)

  const act = async (id: string, fn: () => Promise<unknown>, ok: string) => {
    setBusy(id)
    try { await fn(); toast.success(ok); reload() } catch (e) { toast.error((e as Error).message) } finally { setBusy(null) }
  }

  return (
    <div className="space-y-6">
      <Section title="Provider accounts" hint="Credentials are encrypted and never shown again after you save them."
        action={<Button size="sm" variant="outline" onClick={() => setConnect(true)}><Plus className="w-3.5 h-3.5" /> Connect provider</Button>}>
        {data.accounts.length === 0 && <Empty text="No providers connected yet." />}
        {data.accounts.map(a => {
          const p = data.providers.find(x => x.provider === a.provider)
          const caps = Object.entries(a.capabilities ?? {}) as [string, { available: boolean; reason?: string }][]
          const spent = data.spend.by_account[a.id] ?? {}
          return (
            <div key={a.id} className="px-4 py-3 space-y-2">
              <div className="grid grid-cols-[minmax(0,1fr)_auto_2.25rem] items-center gap-4">
                <div className="min-w-0">
                  <div className="flex flex-wrap items-center gap-2">
                    <p className="text-sm font-medium text-zinc-100">{a.label}</p>
                    <span className="text-xs text-zinc-500">{p?.name ?? a.provider}</span>
                    {a.mode === 'simulated' && <Pill tone="indigo">simulated</Pill>}
                  </div>
                  <p className="text-xs text-zinc-500 truncate">
                    {a.masked_identifier ?? (a.mode === 'simulated' ? 'no credentials' : '—')}
                    {a.plan ? ` · plan ${a.plan}` : ''}
                    {a.last_test_at ? ` · tested ${format(new Date(a.last_test_at), 'MMM d, HH:mm')}` : ''}
                    {Object.entries(spent).map(([u, s]) => ` · ${money(s.today, u)} today / ${money(s.period, u)} month`).join('')}
                    {a.daily_budget != null ? ` · daily cap ${money(a.daily_budget, a.budget_unit)}` : ''}
                  </p>
                </div>
                <div className="flex items-center gap-2">
                  {busy === a.id && <Loader2 className="w-3.5 h-3.5 animate-spin text-zinc-500" />}
                  <Pill tone={statusTone(a.status)}>{a.status}</Pill>
                </div>
                <RowActions label={`Actions for ${a.label}`} actions={[
                  ...(a.mode === 'live' ? [{ label: 'Test connection', icon: PlugZap, onSelect: () => act(a.id, () => callV1(`/admin/integrations/${a.id}/test`, {}), 'Connection tested') }] : []),
                  a.status === 'paused'
                    ? { label: 'Enable', icon: Play, onSelect: () => act(a.id, () => callV1(`/admin/integrations/${a.id}`, { status: 'active' }, 'PATCH'), 'Enabled') }
                    : { label: 'Pause', icon: Pause, onSelect: () => act(a.id, () => callV1(`/admin/integrations/${a.id}`, { status: 'paused' }, 'PATCH'), 'Paused'), disabled: a.status !== 'active' },
                  ...(a.mode === 'live' ? [{ label: 'Rotate credentials', icon: KeyRound, onSelect: () => setEdit({ account: a, rotate: true }) }] : []),
                  { label: 'Budgets & limits', icon: SlidersHorizontal, onSelect: () => setEdit({ account: a, rotate: false }) },
                  { label: 'Remove', icon: Trash2, destructive: true, onSelect: () => {
                    if (confirm(`Remove ${a.label}? Its credentials are destroyed and its tools disabled. Run history is kept.`)) {
                      act(a.id, () => callV1(`/admin/integrations/${a.id}`, undefined, 'DELETE'), 'Removed')
                    }
                  } },
                ]} />
              </div>
              {a.last_test_ok === false && (
                <p className="text-xs text-red-400 flex items-start gap-1.5"><XCircle className="w-3.5 h-3.5 mt-0.5 shrink-0" />
                  {a.last_test_error_kind === 'invalid_credentials' ? 'Invalid credentials' : a.last_test_error_kind === 'missing_entitlement' ? 'Missing entitlement' : 'Test failed'}: {a.last_test_error}
                </p>
              )}
              {caps.length > 0 && (
                <div className="flex flex-wrap gap-1.5">
                  {caps.map(([op, c]) => (
                    <span key={op} title={c.reason} className={cn('inline-flex items-center gap-1 text-[11px] rounded-md px-1.5 py-0.5 border',
                      c.available ? 'text-zinc-300 border-zinc-700' : 'text-amber-300 border-amber-800/60')}>
                      {c.available ? <CheckCircle2 className="w-3 h-3 text-emerald-400" /> : <AlertTriangle className="w-3 h-3" />}
                      {p?.operations.find((o: Row) => o.key === op)?.label ?? op}
                      {!c.available && c.reason ? ` — ${c.reason}` : ''}
                    </span>
                  ))}
                  {(a.missing_scopes ?? []).length > 0 && <span className="text-[11px] text-amber-300">Missing: {a.missing_scopes.join(', ')}</span>}
                </div>
              )}
            </div>
          )
        })}
      </Section>
      <ConnectDialog open={connect} providers={data.providers} onClose={() => setConnect(false)} onSaved={reload} />
      <AccountEditDialog account={edit?.account ?? null} rotate={!!edit?.rotate} providers={data.providers} onClose={() => setEdit(null)} onSaved={reload} />
    </div>
  )
}

// ─── Tools ────────────────────────────────────────────────────────────────────

function ToolDialog({ open, tool, data, onClose, onSaved }: { open: boolean; tool: Row | null; data: Overview; onClose: () => void; onSaved: () => void }) {
  return (
    <Dialog open={open} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-2xl">{open && <ToolForm key={tool?.id ?? 'new'} tool={tool} data={data} onClose={onClose} onSaved={onSaved} />}</DialogContent>
    </Dialog>
  )
}

const pretty = (v: unknown) => (v && (Array.isArray(v) ? v.length : Object.keys(v as object).length) ? JSON.stringify(v, null, 2) : '')

function ToolForm({ tool, data, onClose, onSaved }: { tool: Row | null; data: Overview; onClose: () => void; onSaved: () => void }) {
  const isNew = !tool
  const accounts = data.accounts.filter(a => a.status !== 'removed')
  const [accountId, setAccountId] = useState(tool?.account_id ?? accounts[0]?.id ?? '')
  const account = accounts.find(a => a.id === accountId)
  const provider = data.providers.find(p => p.provider === account?.provider)
  const [operation, setOperation] = useState(tool?.operation ?? provider?.operations[0]?.key ?? '')
  const op = provider?.operations.find((o: Row) => o.key === operation)
  const [f, setF] = useState({
    name: tool?.name ?? '', description: tool?.description ?? '', category: tool?.category ?? op?.category ?? 'company_discovery',
    resource_kind: tool?.resource_kind ?? 'actor', resource_id: tool?.resource_id ?? '',
    input_schema: pretty(tool?.input_schema), defaults: pretty(tool?.defaults), output_mapping: pretty(tool?.output_mapping),
    allowed_domains: (tool?.allowed_domains ?? []).join(', '), simulation_fixture: pretty(tool?.simulation_fixture),
    max_results: String(tool?.max_results ?? 50), timeout_seconds: String(tool?.timeout_seconds ?? 300), max_concurrency: String(tool?.max_concurrency ?? 1),
    cost_unit: tool?.cost_unit ?? op?.cost_unit ?? 'USD',
    cost_per_run: String(tool?.cost_per_run ?? op?.default_cost?.perRun ?? 0), cost_per_result: String(tool?.cost_per_result ?? op?.default_cost?.perResult ?? 0),
    max_cost_per_run: tool?.max_cost_per_run != null ? String(tool.max_cost_per_run) : '',
    daily_budget: tool?.daily_budget != null ? String(tool.daily_budget) : '', monthly_budget: tool?.monthly_budget != null ? String(tool.monthly_budget) : '',
    enabled: tool?.enabled ?? false,
  })
  const [grants, setGrants] = useState<Record<string, { on: boolean; fields: string }>>(() =>
    Object.fromEntries(data.agents.map(a => {
      const g = tool?.grants?.find((x: Row) => x.agent_key === a.key)
      return [a.key, { on: !!g, fields: (g?.allowed_fields ?? []).join(', ') }]
    })))
  const [busy, setBusy] = useState(false)
  const set = (k: keyof typeof f, v: string | boolean) => setF(x => ({ ...x, [k]: v }))
  const needsResource = !!op?.needs_resource

  const save = async () => {
    setBusy(true)
    try {
      const num = (v: string) => (v.trim() === '' ? null : Number(v))
      const body: Row = {
        name: f.name, description: f.description, category: f.category,
        input_schema: parseJson(f.input_schema, 'Input schema', {}), defaults: parseJson(f.defaults, 'Fixed inputs', {}),
        output_mapping: parseJson(f.output_mapping, 'Output mapping', {}), allowed_domains: csv(f.allowed_domains),
        simulation_fixture: parseJson(f.simulation_fixture, 'Test fixture', []),
        max_results: Number(f.max_results), timeout_seconds: Number(f.timeout_seconds), max_concurrency: Number(f.max_concurrency),
        cost_unit: f.cost_unit, cost_per_run: Number(f.cost_per_run || 0), cost_per_result: Number(f.cost_per_result || 0),
        max_cost_per_run: num(f.max_cost_per_run), daily_budget: num(f.daily_budget), monthly_budget: num(f.monthly_budget),
        enabled: f.enabled,
      }
      if (needsResource) Object.assign(body, { resource_kind: f.resource_kind, resource_id: f.resource_id })
      if (isNew) {
        const created = await callV1<{ data: Row }>('/admin/tools', { ...body, account_id: accountId, operation })
        // Apply grant edits made in the form on top of the defaults.
        await callV1(`/admin/tools/${created.data.id}`, { grants: grantList() }, 'PATCH')
      } else {
        await callV1(`/admin/tools/${tool!.id}`, { ...body, grants: grantList() }, 'PATCH')
      }
      toast.success(isNew ? 'Tool added' : 'Tool saved')
      onSaved(); onClose()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }
  const grantList = () => Object.entries(grants).filter(([, g]) => g.on).map(([agent_key, g]) => ({ agent_key, allowed_fields: csv(g.fields) }))

  // When creating, newly chosen categories get the default permission matrix pre-ticked.
  const DEFAULTS: Record<string, string[]> = {
    company_discovery: ['nadia', 'raka'], contact_enrichment: ['nadia', 'raka', 'adrian', 'clara'],
    technical_research: ['nadia', 'raka', 'maya'], lead_qualification: ['nadia', 'raka', 'maya', 'adrian'], list_access: ['nadia', 'raka'],
  }
  const applyDefaults = (cat: string) => {
    if (!isNew) return
    setGrants(g => Object.fromEntries(Object.entries(g).map(([k, v]) => [k, { ...v, on: (DEFAULTS[cat] ?? []).includes(k) }])))
  }

  return (
    <>
      <DialogHeader><DialogTitle>{isNew ? 'Add tool' : `Edit ${tool!.name}`}</DialogTitle></DialogHeader>
      <div className="space-y-4">
        {isNew && (
          <div className="grid grid-cols-2 gap-3">
            <Field label="Account">
              <Select value={accountId} onValueChange={v => { setAccountId(v); const pr = data.providers.find(p => p.provider === accounts.find(a => a.id === v)?.provider); setOperation(pr?.operations[0]?.key ?? '') }}
                options={accounts.map(a => ({ value: a.id, label: a.label, hint: a.mode === 'simulated' ? 'simulated' : a.provider }))} />
            </Field>
            <Field label="Operation">
              <Select value={operation} onValueChange={v => { setOperation(v); const o = provider?.operations.find((x: Row) => x.key === v); if (o) { set('category', o.category); set('cost_unit', o.cost_unit); set('cost_per_run', String(o.default_cost.perRun)); set('cost_per_result', String(o.default_cost.perResult)); applyDefaults(o.category) } }}
                options={(provider?.operations ?? []).map((o: Row) => ({ value: o.key, label: o.label }))} />
            </Field>
          </div>
        )}
        {op && <p className="text-xs text-zinc-500 -mt-2">{op.description}</p>}
        <div className="grid grid-cols-2 gap-3">
          <Field label="Name"><Input value={f.name} onChange={e => set('name', e.target.value)} placeholder="Business Discovery" /></Field>
          <Field label="Category"><Select value={f.category} onValueChange={v => { set('category', v); applyDefaults(v) }} options={CATEGORIES} /></Field>
          <Field label="Description (agents read this to choose a tool)" className="col-span-2">
            <Textarea rows={2} value={f.description} onChange={e => set('description', e.target.value)} placeholder="Discover companies by industry and location" />
          </Field>
        </div>

        {needsResource && (
          <div className="grid grid-cols-3 gap-3">
            <Field label="Resource"><Select value={f.resource_kind} onValueChange={v => set('resource_kind', v)} options={[{ value: 'actor', label: 'Actor' }, { value: 'task', label: 'Saved task' }]} /></Field>
            <Field label="Actor or task id" className="col-span-2"><Input className="font-mono" value={f.resource_id} onChange={e => set('resource_id', e.target.value)} placeholder="username/actor-name" /></Field>
          </div>
        )}

        <div className="grid grid-cols-2 gap-3">
          <Field label="Input schema agents may use" hint={needsResource ? 'Required for Apify. {"type":"object","properties":{…}}' : 'Leave empty to use the built-in schema.'}>
            <Textarea rows={5} className="font-mono text-xs" value={f.input_schema} onChange={e => set('input_schema', e.target.value)}
              placeholder={needsResource ? '{"type":"object","properties":{"searchStringsArray":{"type":"array","items":{"type":"string"},"maxItems":5}}}' : JSON.stringify(op?.input_schema ?? {}, null, 1)} />
          </Field>
          <Field label="Fixed inputs" hint="Always sent; agents cannot change them.">
            <Textarea rows={5} className="font-mono text-xs" value={f.defaults} onChange={e => set('defaults', e.target.value)} placeholder='{"language":"en"}' />
          </Field>
          {needsResource && (
            <Field label="Output mapping" hint="Normalized field → dataset path" className="col-span-2">
              <Textarea rows={4} className="font-mono text-xs" value={f.output_mapping} onChange={e => set('output_mapping', e.target.value)}
                placeholder='{"company.name":"title","company.domain":"website","source.record_id":"placeId","source.url":"url","evidence.excerpt":"description"}' />
            </Field>
          )}
          <Field label="Allowed source domains" hint="Comma-separated; URLs in inputs must be on these hosts.">
            <Input value={f.allowed_domains} onChange={e => set('allowed_domains', e.target.value)} placeholder="google.com, linkedin.com" />
          </Field>
          <Field label="Test fixture (simulated accounts)" hint="Provider-shaped items returned by simulated runs.">
            <Textarea rows={3} className="font-mono text-xs" value={f.simulation_fixture} onChange={e => set('simulation_fixture', e.target.value)} placeholder="[ { … } ]" />
          </Field>
        </div>

        <div className="rounded-lg border border-zinc-800 p-3 space-y-3">
          <p className="text-xs text-zinc-400">Limits and cost. The maximum charge is reserved before every run.</p>
          <div className="grid grid-cols-4 gap-3">
            <Field label="Max results"><Input className="h-9" value={f.max_results} onChange={e => set('max_results', e.target.value)} /></Field>
            <Field label="Timeout (s)"><Input className="h-9" value={f.timeout_seconds} onChange={e => set('timeout_seconds', e.target.value)} /></Field>
            <Field label="Concurrent runs"><Input className="h-9" value={f.max_concurrency} onChange={e => set('max_concurrency', e.target.value)} /></Field>
            <Field label="Cost unit"><Select size="sm" value={f.cost_unit} onValueChange={v => set('cost_unit', v)} options={[{ value: 'USD', label: 'USD' }, { value: 'credits', label: 'Credits' }]} /></Field>
            <Field label="Per run"><Input className="h-9" value={f.cost_per_run} onChange={e => set('cost_per_run', e.target.value)} /></Field>
            <Field label="Per result"><Input className="h-9" value={f.cost_per_result} onChange={e => set('cost_per_result', e.target.value)} /></Field>
            <Field label="Max per run" hint={needsResource ? 'Required' : undefined}><Input className="h-9" value={f.max_cost_per_run} onChange={e => set('max_cost_per_run', e.target.value)} placeholder="—" /></Field>
            <div />
            <Field label="Daily budget"><Input className="h-9" value={f.daily_budget} onChange={e => set('daily_budget', e.target.value)} placeholder="none" /></Field>
            <Field label="Monthly budget"><Input className="h-9" value={f.monthly_budget} onChange={e => set('monthly_budget', e.target.value)} placeholder="none" /></Field>
          </div>
        </div>

        <div className="rounded-lg border border-zinc-800 p-3 space-y-2">
          <p className="text-xs text-zinc-400">Which agents may use this tool. Optional: limit the result fields they see (e.g. company.*, contact.title).</p>
          {data.agents.length === 0 && <p className="text-xs text-zinc-600">No agents yet. Add them in Settings → Users.</p>}
          {data.agents.map(a => (
            <div key={a.key} className="grid grid-cols-[9rem_minmax(0,1fr)] items-center gap-3">
              <label className="flex items-center gap-2 text-sm text-zinc-200">
                <input type="checkbox" checked={grants[a.key]?.on ?? false} onChange={e => setGrants(g => ({ ...g, [a.key]: { ...g[a.key], on: e.target.checked } }))} />
                {a.display_name}
              </label>
              <Input className="h-8 text-xs" disabled={!grants[a.key]?.on} value={grants[a.key]?.fields ?? ''} placeholder="all fields"
                onChange={e => setGrants(g => ({ ...g, [a.key]: { ...g[a.key], fields: e.target.value } }))} />
            </div>
          ))}
        </div>

        <label className="flex items-center gap-2 text-sm text-zinc-200">
          <input type="checkbox" checked={f.enabled} onChange={e => set('enabled', e.target.checked)} /> Enabled (agents can discover and run it)
        </label>
      </div>
      <DialogFooter busy={busy} onCancel={onClose} onSave={save} label={isNew ? 'Add tool' : 'Save'} />
    </>
  )
}

function ToolsTab({ data, reload }: { data: Overview; reload: () => void }) {
  const [dialog, setDialog] = useState<{ open: boolean; tool: Row | null }>({ open: false, tool: null })
  const toggle = async (t: Row) => {
    try { await callV1(`/admin/tools/${t.id}`, { enabled: !t.enabled }, 'PATCH'); toast.success(t.enabled ? 'Disabled' : 'Enabled'); reload() }
    catch (e) { toast.error((e as Error).message) }
  }
  return (
    <div className="space-y-6">
      <Section title="Agent tools" hint="Operations agents can discover and run. Changes apply to the next run without redeploying."
        action={<Button size="sm" variant="outline" disabled={!data.accounts.length} onClick={() => setDialog({ open: true, tool: null })}><Plus className="w-3.5 h-3.5" /> Add tool</Button>}>
        {data.tools.length === 0 && <Empty text={data.accounts.length ? 'No tools yet. Add one to let agents use a provider.' : 'Connect a provider first.'} />}
        {data.tools.map(t => {
          const acc = data.accounts.find(a => a.id === t.account_id)
          const spent = data.spend.by_tool[t.id]?.[t.cost_unit]
          return (
            <div key={t.id} className={cn(ROW, !t.enabled && 'opacity-60')}>
              <div className="min-w-0">
                <div className="flex flex-wrap items-center gap-2">
                  <p className="text-sm font-medium text-zinc-100">{t.name}</p>
                  <span className="text-xs text-zinc-500">{catLabel(t.category)}</span>
                  {acc?.mode === 'simulated' && <Pill tone="indigo">simulated</Pill>}
                </div>
                <p className="text-xs text-zinc-500 truncate">
                  {acc?.label ?? 'removed account'} · {t.operation}{t.resource_id ? ` · ${t.resource_id}` : ''} · max {t.max_results} results
                  {t.max_cost_per_run != null ? ` · ≤ ${money(t.max_cost_per_run, t.cost_unit)}/run` : ''}
                  {t.daily_budget != null ? ` · ${money(spent?.today ?? 0, t.cost_unit)} of ${money(t.daily_budget, t.cost_unit)} today` : ''}
                </p>
                <div className="flex flex-wrap gap-1 mt-1">
                  {(t.grants ?? []).length === 0 && <span className="text-[11px] text-amber-300">No agent granted</span>}
                  {(t.grants ?? []).map((g: Row) => <Pill key={g.agent_key}>{g.agent_key}{g.allowed_fields ? ` (${g.allowed_fields.length} fields)` : ''}</Pill>)}
                </div>
              </div>
              <Pill tone={t.enabled && acc?.status === 'active' ? 'green' : 'amber'}>
                {!t.enabled ? 'disabled' : acc?.status !== 'active' ? `account ${acc?.status ?? 'removed'}` : 'enabled'}
              </Pill>
              <RowActions label={`Actions for ${t.name}`} actions={[
                { label: 'Edit & permissions', icon: Pencil, onSelect: () => setDialog({ open: true, tool: t }) },
                t.enabled ? { label: 'Disable', icon: Pause, onSelect: () => toggle(t), destructive: true } : { label: 'Enable', icon: Play, onSelect: () => toggle(t) },
              ]} />
            </div>
          )
        })}
      </Section>
      <ToolDialog open={dialog.open} tool={dialog.tool} data={data} onClose={() => setDialog({ open: false, tool: null })} onSaved={reload} />
    </div>
  )
}

// ─── Prospecting ──────────────────────────────────────────────────────────────

function ProfileDialog({ open, profile, template, onClose, onSaved }: { open: boolean; profile: Row | null; template: PilotProfile | null; onClose: () => void; onSaved: () => void }) {
  return (
    <Dialog open={open} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-xl">{open && <ProfileForm key={profile?.id ?? template?.name ?? 'new'} profile={profile} template={template} onClose={onClose} onSaved={onSaved} />}</DialogContent>
    </Dialog>
  )
}

function ProfileForm({ profile: saved, template, onClose, onSaved }: { profile: Row | null; template: PilotProfile | null; onClose: () => void; onSaved: () => void }) {
  // A template only fills in the form. Nothing exists until it is saved.
  const profile: Row | null = saved ?? template
  const [f, setF] = useState({
    name: profile?.name ?? '', markets: (profile?.markets ?? []).join(', '), industries: (profile?.industries ?? []).join(', '),
    size_min: profile?.company_size_min ?? '', size_max: profile?.company_size_max ?? '',
    decision_makers: (profile?.decision_makers ?? []).join(', '), services: (profile?.services ?? []).map((s: string) => labelOf(SERVICES, s)).join(', '),
    discovery_goal: String(profile?.discovery_goal ?? 100), qualification_goal: String(profile?.qualification_goal ?? 20),
    time: String(profile?.schedule_time ?? '08:00').slice(0, 5), time_zone: profile?.time_zone ?? 'Asia/Jakarta', notes: profile?.notes ?? '',
  })
  const [days, setDays] = useState<number[]>(profile?.schedule_days ?? [1, 2, 3, 4, 5])
  const [busy, setBusy] = useState(false)
  const set = (k: keyof typeof f, v: string) => setF(x => ({ ...x, [k]: v }))
  const unknownServices = serviceKeys(csv(f.services)).review
  const save = async () => {
    setBusy(true)
    try {
      const body = {
        name: f.name, markets: csv(f.markets), industries: csv(f.industries),
        company_size_min: f.size_min === '' ? null : Number(f.size_min), company_size_max: f.size_max === '' ? null : Number(f.size_max),
        decision_makers: csv(f.decision_makers), services: csv(f.services),
        discovery_goal: Number(f.discovery_goal), qualification_goal: Number(f.qualification_goal),
        schedule_days: [...days].sort(), schedule_time: f.time, time_zone: f.time_zone, notes: f.notes || null,
      }
      if (saved) await callV1(`/admin/prospecting-profiles/${saved.id}`, body, 'PATCH')
      else await callV1('/admin/prospecting-profiles', template ? { ...body, status: 'paused' } : body)
      toast.success('Saved'); onSaved(); onClose()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }
  return (
    <>
      <DialogHeader><DialogTitle>{saved ? 'Edit prospecting profile' : template ? 'New pilot profile (paused)' : 'New prospecting profile'}</DialogTitle></DialogHeader>
      {template && !saved && <p className="text-xs text-amber-300 mb-3">Saved as paused: nothing runs until you resume it. The goal of three is a target, so the limit is also written in the notes.</p>}
      <div className="space-y-3">
        <Field label="Name"><Input value={f.name} onChange={e => set('name', e.target.value)} placeholder="SEA financial services" /></Field>
        <div className="grid grid-cols-2 gap-3">
          <Field label="Markets"><Input value={f.markets} onChange={e => set('markets', e.target.value)} placeholder="Singapore, Indonesia, Australia" /></Field>
          <Field label="Industries"><Input value={f.industries} onChange={e => set('industries', e.target.value)} placeholder="Banking, fintech, insurance" /></Field>
          <Field label="Decision-makers"><Input value={f.decision_makers} onChange={e => set('decision_makers', e.target.value)} placeholder="CEO, CTO, CIO, Head of Engineering" /></Field>
          <Field label="Services"><Input value={f.services} onChange={e => set('services', e.target.value)} placeholder={Object.values(SERVICES).slice(0, 2).join(', ')} /></Field>
          <Field label="Company size from"><Input value={f.size_min} onChange={e => set('size_min', e.target.value)} placeholder="20" /></Field>
          <Field label="to (employees)"><Input value={f.size_max} onChange={e => set('size_max', e.target.value)} placeholder="2000" /></Field>
          <Field label="Discover per run"><Input value={f.discovery_goal} onChange={e => set('discovery_goal', e.target.value)} /></Field>
          <Field label="Qualify per run"><Input value={f.qualification_goal} onChange={e => set('qualification_goal', e.target.value)} /></Field>
        </div>
        {unknownServices.length > 0 && (
          <p className="text-xs text-amber-300">Not one of our services, so agents will not match on it: {unknownServices.join(', ')}. Use {Object.values(SERVICES).join(', ')}.</p>
        )}
        <Field label="Schedule">
          <div className="flex flex-wrap items-center gap-2">
            {DAYS.map((d, i) => (
              <button key={d} type="button" onClick={() => setDays(x => x.includes(i + 1) ? x.filter(y => y !== i + 1) : [...x, i + 1])}
                className={cn('h-8 w-10 rounded-md border text-xs', days.includes(i + 1) ? 'border-indigo-500 text-zinc-100 bg-zinc-800' : 'border-zinc-700 text-zinc-500')}>{d}</button>
            ))}
            <Input className="h-8 w-24" value={f.time} onChange={e => set('time', e.target.value)} placeholder="08:00" />
            <Input className="h-8 w-40" value={f.time_zone} onChange={e => set('time_zone', e.target.value)} />
          </div>
        </Field>
        <Field label="Notes for Raka"><Textarea rows={2} value={f.notes} onChange={e => set('notes', e.target.value)} placeholder="Prefer explicit vendor requests; avoid companies we already serve." /></Field>
        <p className="text-[11px] text-zinc-500">Paid tools only spend within the budgets set on each tool and account.</p>
      </div>
      <DialogFooter busy={busy} onCancel={onClose} onSave={save} label="Save" />
    </>
  )
}

function ProspectingTab({ data, reload }: { data: Overview; reload: () => void }) {
  const [dialog, setDialog] = useState<{ open: boolean; profile: Row | null; template?: PilotProfile }>({ open: false, profile: null })
  const act = async (fn: () => Promise<unknown>, ok: string) => {
    try { await fn(); toast.success(ok); reload() } catch (e) { toast.error((e as Error).message) }
  }
  return (
    <div className="space-y-6">
      <Section title="Prospecting profiles" hint="Standing objectives. Raka runs them on schedule with the tools he is granted; Nadia reports results in Lark."
        action={<Button size="sm" variant="outline" onClick={() => setDialog({ open: true, profile: null })}><Plus className="w-3.5 h-3.5" /> New profile</Button>}>
        {PILOT_PROFILES.some(t => !data.profiles.some(p => p.name === t.name)) && (
          <div className="px-4 py-3 flex flex-wrap items-center gap-2 text-xs text-zinc-400">
            <span>Start a small pilot from a template. It is created paused:</span>
            {PILOT_PROFILES.filter(t => !data.profiles.some(p => p.name === t.name)).map(t => (
              <Button key={t.name} size="sm" variant="outline" onClick={() => setDialog({ open: true, profile: null, template: t })}>{t.name.replace('Pilot · ', '')}</Button>
            ))}
          </div>
        )}
        {data.profiles.length === 0 && <Empty text="No prospecting profiles yet." />}
        {data.profiles.map(p => (
          <div key={p.id} className={cn(ROW, p.status === 'paused' && 'opacity-60')}>
            <div className="min-w-0">
              <p className="text-sm font-medium text-zinc-100">{p.name}</p>
              <p className="text-xs text-zinc-500 truncate">
                {[p.markets.join(', '), p.industries.join(', '), p.company_size_min != null || p.company_size_max != null ? `${p.company_size_min ?? 0}–${p.company_size_max ?? '∞'} staff` : null]
                  .filter(Boolean).join(' · ')}
              </p>
              <p className="text-xs text-zinc-500">
                {p.schedule_days.map((d: number) => DAYS[d - 1]).join(', ')} at {String(p.schedule_time).slice(0, 5)} {p.time_zone}
                {' · '}discover {p.discovery_goal}, qualify {p.qualification_goal}
              </p>
            </div>
            <Pill tone={statusTone(p.status)}>{p.status}</Pill>
            <RowActions label={`Actions for ${p.name}`} actions={[
              { label: 'Run now', icon: Rocket, onSelect: () => act(() => callV1(`/admin/prospecting-profiles/${p.id}/run`, {}), 'Queued for Raka') },
              { label: 'Edit', icon: Pencil, onSelect: () => setDialog({ open: true, profile: p }) },
              p.status === 'active'
                ? { label: 'Pause', icon: Pause, onSelect: () => act(() => callV1(`/admin/prospecting-profiles/${p.id}`, { status: 'paused' }, 'PATCH'), 'Paused') }
                : { label: 'Resume', icon: Play, onSelect: () => act(() => callV1(`/admin/prospecting-profiles/${p.id}`, { status: 'active' }, 'PATCH'), 'Resumed') },
            ]} />
          </div>
        ))}
      </Section>

      <Section title="Recent prospecting runs">
        {data.prospecting_runs.length === 0 && <Empty text="No runs yet." />}
        {data.prospecting_runs.map(r => {
          const p = data.profiles.find(x => x.id === r.profile_id)
          const s = r.summary ?? {}
          return (
            <div key={r.id} className="px-4 py-3 space-y-1">
              <div className="flex flex-wrap items-center gap-2">
                <p className="text-sm text-zinc-100">{p?.name ?? 'profile'}</p>
                <span className="text-xs text-zinc-500">{format(new Date(r.window_start), 'EEE MMM d, HH:mm')} · {r.trigger}{r.claimed_by ? ` · ${r.claimed_by}` : ''}</span>
                <span className="ml-auto"><Pill tone={statusTone(r.status)}>{r.status}</Pill></span>
              </div>
              {Object.keys(s).length > 0 && (
                <p className="text-xs text-zinc-400">
                  {s.unique_candidates ?? 0} candidates · {s.duplicates ?? 0} duplicates · {s.qualified ?? 0} qualified
                  {s.spend ? ` · spend ${Object.entries(s.spend).map(([u, v]) => money(v as number, u)).join(' + ')}` : ''}
                  {Array.isArray(s.sources_searched) ? ` · sources: ${s.sources_searched.join(', ')}` : ''}
                </p>
              )}
              {Array.isArray(s.coverage_warnings) && s.coverage_warnings.length > 0 && (
                <p className="text-xs text-amber-300">Coverage: {s.coverage_warnings.join('; ')}</p>
              )}
            </div>
          )
        })}
      </Section>
      <ProfileDialog open={dialog.open} profile={dialog.profile} template={dialog.template ?? null} onClose={() => setDialog({ open: false, profile: null })} onSaved={reload} />
    </div>
  )
}

// ─── Usage ────────────────────────────────────────────────────────────────────

function ResolveDialog({ run, onClose, onSaved }: { run: Row | null; onClose: () => void; onSaved: () => void }) {
  const [providerRun, setProviderRun] = useState('')
  const [actual, setActual] = useState('0')
  const [busy, setBusy] = useState(false)
  const save = async (resume: boolean) => {
    setBusy(true)
    try {
      await callV1(`/admin/tool-runs/${run!.id}/resolve`, resume ? { provider_run_id: providerRun } : { actual_amount: Number(actual) })
      toast.success('Run reconciled'); onSaved(); onClose()
    } catch (e) { toast.error((e as Error).message) } finally { setBusy(false) }
  }
  return (
    <Dialog open={!!run} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-md">
        <DialogHeader><DialogTitle>Reconcile uncertain run</DialogTitle></DialogHeader>
        <p className="text-xs text-zinc-500">The launch request timed out, so the provider may or may not have started it. Check the provider console, then:</p>
        <div className="space-y-3 mt-3">
          <Field label="It did start: provider run id"><Input className="font-mono" value={providerRun} onChange={e => setProviderRun(e.target.value)} /></Field>
          <Button size="sm" disabled={busy || !providerRun.trim()} onClick={() => save(true)}>Resume tracking</Button>
          <Field label="It did not start: actual charge"><Input value={actual} onChange={e => setActual(e.target.value)} /></Field>
          <Button size="sm" variant="outline" disabled={busy} onClick={() => save(false)}>Mark as not started</Button>
        </div>
      </DialogContent>
    </Dialog>
  )
}

function UsageTab({ data, reload }: { data: Overview; reload: () => void }) {
  const [resolve, setResolve] = useState<Row | null>(null)
  const toolName = (id: string) => data.tools.find(t => t.id === id)?.name ?? 'tool'
  return (
    <div className="space-y-6">
      <Section title="Spend this month" hint="Per account and unit (Asia/Jakarta). USD and credits are never added together. Simulated runs cost nothing.">
        {data.accounts.length === 0 && <Empty text="No accounts." />}
        {data.accounts.map(a => {
          const s = data.spend.by_account[a.id] ?? {}
          return (
            <div key={a.id} className="grid grid-cols-[minmax(0,1fr)_auto] items-center gap-4 px-4 py-3">
              <p className="text-sm text-zinc-200">{a.label} <span className="text-xs text-zinc-500">{a.provider}</span></p>
              <p className="text-xs text-zinc-400 text-right">
                {Object.keys(s).length === 0 ? 'no spend' : Object.entries(s).map(([u, v]) =>
                  `${money(v.today, u)} today · ${money(v.period, u)} month · ${v.runs} runs`).join(' | ')}
                {a.monthly_budget != null ? ` · cap ${money(a.monthly_budget, a.budget_unit)}/month` : ''}
              </p>
            </div>
          )
        })}
      </Section>
      <Section title="Recent runs">
        {data.runs.length === 0 && <Empty text="No runs yet." />}
        {data.runs.map(r => (
          <div key={r.id} className="grid grid-cols-[minmax(0,1fr)_auto_auto] items-center gap-4 px-4 py-2.5">
            <div className="min-w-0">
              <p className="text-sm text-zinc-200 truncate">{toolName(r.tool_id)} <span className="text-xs text-zinc-500">by {r.agent_key}</span>
                {r.simulated && <span className="ml-2"><Pill tone="indigo">simulated</Pill></span>}</p>
              <p className="text-xs text-zinc-500 truncate">
                {format(new Date(r.created_at), 'MMM d, HH:mm')} · {r.result_count} results
                {r.provider_run_id ? ` · run ${r.provider_run_id}` : ''}
                {r.error ? ` · ${r.error_kind}: ${r.error}` : r.status_reason ? ` · ${r.status_reason}` : ''}
              </p>
            </div>
            <span className="text-xs text-zinc-400 text-right whitespace-nowrap">
              {r.actual_amount != null ? money(r.actual_amount, r.cost_unit) : `≤ ${money(r.reserved_amount, r.cost_unit)}`}
            </span>
            {r.status === 'uncertain'
              ? <Button size="sm" variant="outline" onClick={() => setResolve(r)}>Reconcile</Button>
              : <Pill tone={statusTone(r.status)}>{r.status}</Pill>}
          </div>
        ))}
      </Section>
      <ResolveDialog run={resolve} onClose={() => setResolve(null)} onSaved={reload} />
    </div>
  )
}

// ─── Panel ────────────────────────────────────────────────────────────────────

const TABS = [
  { key: 'accounts', label: 'Accounts', icon: PlugZap },
  { key: 'tools', label: 'Tools', icon: Wrench },
  { key: 'prospecting', label: 'Prospecting', icon: Target },
  { key: 'usage', label: 'Usage', icon: Wallet },
] as const

export function IntegrationsPanel() {
  const [tab, setTab] = useState<(typeof TABS)[number]['key']>('accounts')
  const [data, setData] = useState<Overview | null>(null)
  const [error, setError] = useState<string | null>(null)

  const load = useCallback(async () => {
    try {
      const res = await callV1<{ data: Overview }>('/admin/integrations', undefined, 'GET')
      setData(res.data); setError(null)
    } catch (e) { setError((e as Error).message) }
  }, [])
  useEffect(() => { load() }, [load])

  const counts = useMemo(() => data ? {
    accounts: data.accounts.length, tools: data.tools.length, prospecting: data.profiles.length,
    usage: data.runs.filter(r => r.status === 'uncertain').length,
  } : null, [data])

  if (error) return <p className="text-sm text-red-400">{error}</p>
  if (!data) return <div className="flex justify-center py-12"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>

  return (
    <div className="space-y-5">
      <div className="flex items-center gap-1 border-b border-zinc-800">
        {TABS.map(t => (
          <button key={t.key} onClick={() => setTab(t.key)}
            className={cn('flex items-center gap-1.5 px-3 py-2 text-sm border-b-2 -mb-px transition-colors',
              tab === t.key ? 'border-indigo-500 text-zinc-100' : 'border-transparent text-zinc-500 hover:text-zinc-300')}>
            <t.icon className="w-3.5 h-3.5" /> {t.label}
            {counts && counts[t.key] > 0 && <span className={cn('text-[10px] rounded-full px-1.5', t.key === 'usage' ? 'bg-amber-900/60 text-amber-300' : 'bg-zinc-800 text-zinc-400')}>{counts[t.key]}</span>}
          </button>
        ))}
        <button onClick={load} className="ml-auto p-2 text-zinc-500 hover:text-zinc-200" title="Refresh"><RefreshCw className="w-3.5 h-3.5" /></button>
      </div>
      {tab === 'accounts' && <AccountsTab data={data} reload={load} />}
      {tab === 'tools' && <ToolsTab data={data} reload={load} />}
      {tab === 'prospecting' && <ProspectingTab data={data} reload={load} />}
      {tab === 'usage' && <UsageTab data={data} reload={load} />}
    </div>
  )
}
