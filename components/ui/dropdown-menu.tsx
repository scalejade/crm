'use client'

import * as React from 'react'
import * as Menu from '@radix-ui/react-dropdown-menu'
import { MoreHorizontal } from 'lucide-react'
import { cn } from '@/lib/utils'

export interface MenuAction {
  label: React.ReactNode
  icon?: React.ElementType
  onSelect: () => void
  destructive?: boolean
  disabled?: boolean
}

/** A "⋯" button that opens a themed menu of row actions. */
export function RowActions({ actions, label = 'Actions' }: { actions: MenuAction[]; label?: string }) {
  return (
    <Menu.Root modal={false}>
      <Menu.Trigger
        aria-label={label}
        className="inline-flex h-9 w-9 items-center justify-center rounded-lg text-zinc-500 hover:bg-zinc-800 hover:text-zinc-100 focus:outline-none focus:ring-2 focus:ring-indigo-500 data-[state=open]:bg-zinc-800 data-[state=open]:text-zinc-100 transition-colors"
      >
        <MoreHorizontal className="h-4 w-4" />
      </Menu.Trigger>
      <Menu.Portal>
        <Menu.Content
          align="end"
          sideOffset={4}
          className="z-[100] min-w-44 rounded-lg border border-zinc-700 bg-zinc-900 p-1 shadow-xl shadow-black/30"
        >
          {actions.map((a, i) => {
            const Icon = a.icon
            return (
              <Menu.Item
                key={i}
                disabled={a.disabled}
                onSelect={a.onSelect}
                className={cn(
                  'flex cursor-pointer select-none items-center gap-2 rounded-md px-2.5 py-1.5 text-sm outline-none',
                  'data-[disabled]:pointer-events-none data-[disabled]:opacity-40',
                  a.destructive
                    ? 'text-red-400 data-[highlighted]:bg-red-950/40 data-[highlighted]:text-red-300'
                    : 'text-zinc-300 data-[highlighted]:bg-zinc-800 data-[highlighted]:text-zinc-100',
                )}
              >
                {Icon && <Icon className="h-4 w-4 shrink-0" />}
                {a.label}
              </Menu.Item>
            )
          })}
        </Menu.Content>
      </Menu.Portal>
    </Menu.Root>
  )
}
