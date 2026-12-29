import { Toaster as Sonner, type ToasterProps } from 'sonner'

export function Toaster({ theme = 'dark', ...props }: ToasterProps) {
  return (
    <Sonner
      theme={theme}
      position="bottom-center"
      toastOptions={{
        classNames: {
          toast:
            'group rounded-xl border border-[var(--border-strong)] bg-[var(--surface)] text-[var(--ink)] shadow-xl text-xs font-medium',
          description: 'text-[var(--ink-2)] text-[11px]',
          actionButton: 'bg-[var(--brand)] text-[var(--brand-fg)] rounded-md text-xs font-semibold',
          cancelButton: 'bg-[var(--bg-elevated)] text-[var(--ink-2)] rounded-md text-xs',
        },
      }}
      {...props}
    />
  )
}
