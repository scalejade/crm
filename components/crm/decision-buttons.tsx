'use client'

import { useState } from 'react'
import { toast } from 'sonner'
import { CheckCircle2, Loader2, XCircle } from 'lucide-react'
import { callV1 } from '@/lib/v1-client'
import { Button } from '@/components/ui/button'
import { Textarea } from '@/components/ui/textarea'

/** Approve, ask for changes or reject one exact revision. */
export function DecisionButtons({ approval, onDone, approveLabel, approved = 'Approved — ready for you to send' }: {
  approval: { id: string; revision: number }; onDone: () => void; approveLabel: string; approved?: string
}) {
  const [comment, setComment] = useState('')
  const [busy, setBusy] = useState<string | null>(null)
  const decide = async (decision: 'approved' | 'changes_requested' | 'rejected') => {
    if (decision !== 'approved' && !comment.trim()) { toast.error('Add a comment so the owner knows what to change'); return }
    setBusy(decision)
    try {
      await callV1(`/approvals/${approval.id}/decision`, { decision, revision: approval.revision, comment: comment.trim() || undefined })
      toast.success(decision === 'approved' ? approved : 'Decision recorded')
      onDone()
    } catch (e) {
      toast.error((e as Error).message)
    } finally {
      setBusy(null)
    }
  }
  return (
    <>
      <Textarea value={comment} onChange={e => setComment(e.target.value)} placeholder="Comment (required to request changes or reject)" rows={2} />
      <div className="flex gap-2">
        <Button size="sm" onClick={() => decide('approved')} disabled={!!busy}>
          {busy === 'approved' ? <Loader2 className="w-3.5 h-3.5 animate-spin" /> : <CheckCircle2 className="w-3.5 h-3.5" />} {approveLabel}
        </Button>
        <Button size="sm" variant="outline" onClick={() => decide('changes_requested')} disabled={!!busy}>Request changes</Button>
        <Button size="sm" variant="ghost" onClick={() => decide('rejected')} disabled={!!busy}>
          <XCircle className="w-3.5 h-3.5" /> Reject
        </Button>
      </div>
    </>
  )
}
