'use client'

import * as React from 'react'
import * as SelectPrimitive from '@radix-ui/react-select'
import { Check, ChevronDown, ChevronUp } from 'lucide-react'
import { cn } from '@/lib/utils'

export interface SelectOption {
  value: string
  label: React.ReactNode
  /** Optional muted text shown after the label in the menu. */
  hint?: React.ReactNode
  disabled?: boolean
}

interface SelectProps {
  value: string
  onValueChange: (value: string) => void
  options: SelectOption[]
  placeholder?: string
  /** 'md' matches <Input> (h-10); 'sm' is for filter bars and inline forms (h-9). */
  size?: 'sm' | 'md'
  className?: string
  contentClassName?: string
  disabled?: boolean
  'aria-label'?: string
}

// Radix reserves "" for "no selection", but our forms use "" for "All" / "None" options.
const EMPTY = '__empty__'
const toRadix = (v: string) => (v === '' ? EMPTY : v)
const fromRadix = (v: string) => (v === EMPTY ? '' : v)

/**
 * Themed dropdown (dark and light) built on Radix Select: keyboard navigation,
 * type-ahead, scrolls long lists, works inside dialogs.
 */
export function Select({
  value, onValueChange, options, placeholder, size = 'md', className, contentClassName, disabled, ...aria
}: SelectProps) {
  // Without an option for "", an empty value shows the placeholder.
  return (
    <SelectPrimitive.Root value={value === '' && !options.some(o => o.value === '') ? '' : toRadix(value)} onValueChange={v => onValueChange(fromRadix(v))} disabled={disabled}>
      <SelectPrimitive.Trigger
        aria-label={aria['aria-label']}
        className={cn(
          'group inline-flex w-full items-center justify-between gap-2 rounded-lg border border-zinc-700 bg-zinc-900 text-zinc-100',
          'hover:border-zinc-600 focus:outline-none focus:ring-2 focus:ring-indigo-500 transition-colors',
          'data-[placeholder]:text-zinc-500 disabled:cursor-not-allowed disabled:opacity-50',
          size === 'sm' ? 'h-9 px-2.5 text-xs' : 'h-10 px-3 text-sm',
          className,
        )}
      >
        <span className="truncate text-left">
          <SelectPrimitive.Value placeholder={placeholder} />
        </span>
        <SelectPrimitive.Icon asChild>
          <ChevronDown className="h-4 w-4 shrink-0 text-zinc-500 transition-transform group-data-[state=open]:rotate-180" />
        </SelectPrimitive.Icon>
      </SelectPrimitive.Trigger>

      <SelectPrimitive.Portal>
        <SelectPrimitive.Content
          position="popper"
          sideOffset={4}
          className={cn(
            'z-[100] max-h-[min(20rem,var(--radix-select-content-available-height))] min-w-[var(--radix-select-trigger-width)]',
            'overflow-hidden rounded-lg border border-zinc-700 bg-zinc-900 text-zinc-100 shadow-xl shadow-black/30',
            contentClassName,
          )}
        >
          <SelectPrimitive.ScrollUpButton className="flex h-6 items-center justify-center text-zinc-500">
            <ChevronUp className="h-4 w-4" />
          </SelectPrimitive.ScrollUpButton>
          <SelectPrimitive.Viewport className="p-1">
            {options.map(o => (
              <SelectPrimitive.Item
                key={o.value}
                value={toRadix(o.value)}
                disabled={o.disabled}
                className={cn(
                  'relative flex cursor-pointer select-none items-center gap-2 rounded-md py-1.5 pl-7 pr-3 outline-none',
                  size === 'sm' ? 'text-xs' : 'text-sm',
                  'text-zinc-300 data-[highlighted]:bg-zinc-800 data-[highlighted]:text-zinc-100',
                  'data-[state=checked]:text-zinc-100 data-[disabled]:pointer-events-none data-[disabled]:opacity-40',
                )}
              >
                <span className="absolute left-2 flex h-3.5 w-3.5 items-center justify-center">
                  <SelectPrimitive.ItemIndicator>
                    <Check className="h-3.5 w-3.5 text-indigo-400" />
                  </SelectPrimitive.ItemIndicator>
                </span>
                <SelectPrimitive.ItemText>{o.label}</SelectPrimitive.ItemText>
                {o.hint && <span className="ml-auto pl-3 text-zinc-500">{o.hint}</span>}
              </SelectPrimitive.Item>
            ))}
          </SelectPrimitive.Viewport>
          <SelectPrimitive.ScrollDownButton className="flex h-6 items-center justify-center text-zinc-500">
            <ChevronDown className="h-4 w-4" />
          </SelectPrimitive.ScrollDownButton>
        </SelectPrimitive.Content>
      </SelectPrimitive.Portal>
    </SelectPrimitive.Root>
  )
}

/** Shorthand for options whose label equals the value. */
export const opts = (values: readonly string[]): SelectOption[] => values.map(v => ({ value: v, label: v }))
