'use client'

import { useState } from 'react'
import Link from 'next/link'
import { toast } from 'sonner'
import { Loader2 } from 'lucide-react'
import { cn } from '@/lib/utils'
import { formatMoney } from '@/lib/commercial'
import { Button } from '@/components/ui/button'
import { Input } from '@/components/ui/input'
import { Textarea } from '@/components/ui/textarea'
import { Select, type SelectOption } from '@/components/ui/select'
import { Dialog, DialogContent, DialogHeader, DialogTitle } from '@/components/ui/dialog'

export const Spinner = () => (
  <div className="flex justify-center py-12" role="status" aria-label="Loading"><Loader2 className="w-6 h-6 animate-spin text-indigo-400" /></div>
)

export function Panel({ id, title, hint, action, children, className }: {
  id?: string; title: string; hint?: React.ReactNode; action?: React.ReactNode; children: React.ReactNode; className?: string
}) {
  return (
    <section id={id} className={cn('bg-zinc-900 border border-zinc-800 rounded-xl scroll-mt-20', className)}>
      <header className="flex flex-wrap items-center gap-x-3 gap-y-2 px-4 py-3 border-b border-zinc-800">
        <div className="flex-1 min-w-48">
          <h2 className="text-sm font-semibold text-zinc-100">{title}</h2>
          {hint && <p className="text-xs text-zinc-500 mt-0.5">{hint}</p>}
        </div>
        {action}
      </header>
      {children}
    </section>
  )
}

export const Empty = ({ children }: { children: React.ReactNode }) => <p className="px-4 py-4 text-xs text-zinc-500">{children}</p>

/** A label above its control. Clicking the label focuses the control. */
export function Labeled({ label, hint, className, children }: { label: string; hint?: string; className?: string; children: React.ReactNode }) {
  return (
    <label className={cn('block space-y-1', className)}>
      <span className="block text-xs text-zinc-400">{label}</span>
      {children}
      {hint && <span className="block text-[11px] text-zinc-500">{hint}</span>}
    </label>
  )
}

/** Totals per currency, one per line. Currencies are never added together. */
export function Money({ by, empty = '—', className }: { by?: Record<string, number> | [string, number][] | null; empty?: string; className?: string }) {
  const entries = (Array.isArray(by) ? by : Object.entries(by ?? {})).filter(([, v]) => Number(v) !== 0)
  if (!entries.length) return <span className="text-zinc-500">{empty}</span>
  return <span className={className}>{entries.map(([cur, v]) => <span key={cur} className="block whitespace-nowrap tabular-nums">{formatMoney(v, cur)}</span>)}</span>
}

/** One number that opens the records behind it. */
export function Stat({ label, value, note, href, tone }: { label: string; value: React.ReactNode; note?: React.ReactNode; href?: string; tone?: string }) {
  const body = (
    <>
      <span className="block text-xs text-zinc-400">{label}</span>
      <span className={cn('block text-lg font-semibold mt-1 tabular-nums', tone ?? 'text-zinc-100')}>{value}</span>
      {note && <span className="block text-xs text-zinc-500 mt-1">{note}</span>}
    </>
  )
  const box = 'block bg-zinc-900 border border-zinc-800 rounded-xl p-4'
  return href
    ? <Link href={href} className={cn(box, 'hover:border-zinc-600 focus-visible:outline-none focus-visible:ring-2 focus-visible:ring-indigo-500')}>{body}</Link>
    : <div className={box}>{body}</div>
}

// ── Forms described as data ──────────────────────────────────────────────────

export interface FormField {
  key: string
  label: string
  /** number: up to two decimals. rate: any precision. */
  type?: 'text' | 'number' | 'rate' | 'date' | 'select' | 'textarea' | 'checks'
  options?: SelectOption[]
  initial?: string
  required?: boolean
  hint?: string
  wide?: boolean
  /** Lines shown of a textarea; 3 unless the text is long. */
  rows?: number
  /** Hide the field for the current values. Hidden fields are not submitted. */
  when?: (v: Record<string, string>) => boolean
}
export interface FormSpec {
  title: string
  note?: React.ReactNode
  fields: FormField[]
  submit: string
  /** request_id stays the same while the form is open, so a retried save cannot record twice. */
  run: (values: Record<string, string>, request_id: string) => Promise<unknown>
  done?: string
}

/** "1,250,000.50" → "1250000.50". Rejects 1.250.000 and 1.250, which could mean two different amounts. */
export function parseAmount(text: string, anyPrecision = false): string | null {
  const t = text.trim().replace(/\s/g, '')
  const plain = /^-?\d{1,3}(,\d{3})+(\.\d+)?$/.test(t) ? t.replace(/,/g, '') : t
  return (anyPrecision ? /^-?\d+(\.\d+)?$/ : /^-?\d+(\.\d{1,2})?$/).test(plain) ? plain : null
}

function SpecForm({ spec, onClose, onDone }: { spec: FormSpec; onClose: () => void; onDone: () => void }) {
  const [values, setValues] = useState<Record<string, string>>(() => Object.fromEntries(spec.fields.map(f => [f.key, f.initial ?? ''])))
  const [requestId] = useState(() => crypto.randomUUID())
  const [busy, setBusy] = useState(false)
  const set = (k: string, v: string) => setValues(p => ({ ...p, [k]: v }))
  const fields = spec.fields.filter(f => !f.when || f.when(values))
  const submit = async (e: React.FormEvent) => {
    e.preventDefault()
    const missing = fields.find(f => f.required && !values[f.key].trim())
    if (missing) { toast.error(`${missing.label} is required`); return }
    const out: Record<string, string> = {}
    for (const f of fields) {
      const text = values[f.key].trim()
      const number = (f.type === 'number' || f.type === 'rate') && text ? parseAmount(text, f.type === 'rate') : text
      if (number === null) { toast.error(`${f.label} must be a plain number, for example ${f.type === 'rate' ? '0.0625' : '1250000.50'}`); return }
      out[f.key] = number
    }
    setBusy(true)
    try {
      await spec.run(out, requestId)
      toast.success(spec.done ?? 'Saved')
      onDone()
      onClose()
    } catch (err) {
      toast.error((err as Error).message)
      setBusy(false)
    }
  }
  return (
    <form onSubmit={submit} className="space-y-4" noValidate>
      {spec.note && <div className="text-xs text-zinc-400">{spec.note}</div>}
      <div className="grid sm:grid-cols-2 gap-3">
        {fields.map(f => {
          const label = f.required ? `${f.label} *` : f.label
          const wide = f.wide || f.type === 'textarea' || f.type === 'checks' ? 'sm:col-span-2' : ''
          if (f.type === 'checks') {
            const chosen = values[f.key] ? values[f.key].split(',') : []
            return (
              <fieldset key={f.key} className={wide}>
                <legend className="text-xs text-zinc-400 mb-1">{label}</legend>
                <div className="max-h-48 overflow-y-auto rounded-lg border border-zinc-700 divide-y divide-zinc-800">
                  {(f.options ?? []).length === 0 && <p className="p-2 text-xs text-zinc-500">Nothing to choose from.</p>}
                  {(f.options ?? []).map(o => (
                    <label key={o.value} className="flex items-center gap-2 px-3 py-2 text-xs text-zinc-200">
                      <input type="checkbox" checked={chosen.includes(o.value)}
                        onChange={e => set(f.key, (e.target.checked ? [...chosen, o.value] : chosen.filter(x => x !== o.value)).join(','))} />
                      <span className="flex-1">{o.label}</span><span className="text-zinc-500">{o.hint}</span>
                    </label>
                  ))}
                </div>
                {f.hint && <p className="text-[11px] text-zinc-500 mt-1">{f.hint}</p>}
              </fieldset>
            )
          }
          return (
            <Labeled key={f.key} label={label} hint={f.hint} className={wide}>
              {f.type === 'select' ? (
                <Select value={values[f.key]} onValueChange={v => set(f.key, v)} options={f.options ?? []} placeholder="Choose…" aria-label={f.label} />
              ) : f.type === 'textarea' ? (
                <Textarea rows={f.rows ?? 3} value={values[f.key]} onChange={e => set(f.key, e.target.value)} />
              ) : (
                <Input type={f.type === 'date' ? 'date' : 'text'} inputMode={f.type === 'number' || f.type === 'rate' ? 'decimal' : undefined}
                  value={values[f.key]} onChange={e => set(f.key, e.target.value)} />
              )}
            </Labeled>
          )
        })}
      </div>
      <div className="flex justify-end gap-2">
        <Button type="button" variant="ghost" onClick={onClose}>Cancel</Button>
        <Button type="submit" disabled={busy}>{busy && <Loader2 className="w-4 h-4 animate-spin" />} {spec.submit}</Button>
      </div>
    </form>
  )
}

export function FormDialog({ spec, onClose, onDone }: { spec: FormSpec | null; onClose: () => void; onDone: () => void }) {
  return (
    <Dialog open={!!spec} onOpenChange={o => { if (!o) onClose() }}>
      <DialogContent className="max-w-xl">
        {spec && (
          <>
            <DialogHeader><DialogTitle className="pr-6">{spec.title}</DialogTitle></DialogHeader>
            <SpecForm spec={spec} onClose={onClose} onDone={onDone} />
          </>
        )}
      </DialogContent>
    </Dialog>
  )
}
