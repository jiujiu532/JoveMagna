import { useState } from 'react'
import {
  Bookmark,
  BookOpen,
  Library,
  Compass,
  Download,
  History,
  Keyboard,
  Moon,
  Search,
  Settings,
  Sun,
  Zap,
} from 'lucide-react'
import {
  CommandDialog,
  CommandEmpty,
  CommandGroup,
  CommandInput,
  CommandItem,
  CommandList,
  CommandSeparator,
  CommandShortcut,
} from '@/components/ui/command'
import {
  Dialog,
  DialogContent,
  DialogDescription,
  DialogHeader,
  DialogTitle,
} from '@/components/ui/dialog'
import type { ThemeMode } from '@/lib/theme'

export type NavPage = 'discover' | 'catalog' | 'jm' | 'library' | 'history' | 'downloads' | 'settings'

interface CommandPaletteProps {
  open: boolean
  onOpenChange: (open: boolean) => void
  searchHistory: string[]
  theme: ThemeMode
  onSearch: (kw: string) => void
  onNavigate: (page: NavPage) => void
  onToggleTheme: () => void
  onOpenDrawer: () => void
  onOpenHelp: () => void
}

export function CommandPalette({
  open,
  onOpenChange,
  searchHistory,
  theme,
  onSearch,
  onNavigate,
  onToggleTheme,
  onOpenDrawer,
  onOpenHelp,
}: CommandPaletteProps) {
  const [query, setQuery] = useState('')

  const runSearch = (kw: string) => {
    const trimmed = kw.trim()
    if (!trimmed) return
    onSearch(trimmed)
    setQuery('')
    onOpenChange(false)
  }

  return (
    <CommandDialog open={open} onOpenChange={onOpenChange}>
      <CommandInput
        value={query}
        onValueChange={setQuery}
        placeholder="输入漫画名全源搜索，或输入指令..."
        onKeyDown={(e) => {
          if (e.key === 'Enter' && query.trim()) {
            e.preventDefault()
            runSearch(query)
          }
        }}
      />
      <CommandList>
        <CommandEmpty>
          {query.trim() ? (
            <button
              type="button"
              onClick={() => runSearch(query)}
              className="inline-flex items-center gap-2 rounded-lg bg-[var(--brand-soft)] px-3.5 py-2 text-xs font-semibold text-[var(--brand)] transition hover:bg-[var(--brand)] hover:text-[var(--brand-fg)]"
            >
              <Search className="h-3.5 w-3.5" />
              全源搜索 “{query.trim()}”
            </button>
          ) : (
            '无匹配指令'
          )}
        </CommandEmpty>

        {query.trim() && (
          <CommandGroup heading="全源搜索">
            <CommandItem value={`search-${query}`} onSelect={() => runSearch(query)}>
              <Search />
              <span>全源搜索 “{query.trim()}”</span>
              <CommandShortcut>↵</CommandShortcut>
            </CommandItem>
          </CommandGroup>
        )}

        {searchHistory.length > 0 && (
          <>
            <CommandGroup heading="最近搜索">
              {searchHistory.slice(0, 6).map((kw) => (
                <CommandItem key={kw} value={`hist-${kw}`} onSelect={() => runSearch(kw)}>
                  <History />
                  <span>{kw}</span>
                </CommandItem>
              ))}
            </CommandGroup>
            <CommandSeparator />
          </>
        )}

        <CommandGroup heading="视图跳转">
          <CommandItem
            value="nav-discover 发现 画廊"
            onSelect={() => {
              onNavigate('discover')
              onOpenChange(false)
            }}
          >
            <Compass />
            <span>发现画廊</span>
            <CommandShortcut>G D</CommandShortcut>
          </CommandItem>
          <CommandItem value="nav-catalog 作品目录 书库 标签" onSelect={() => {
            onNavigate('catalog')
            onOpenChange(false)
          }}>
            <Library />
            <span>个人书库与标签</span>
          </CommandItem>
          <CommandItem value="nav-jm JMComic 专区" onSelect={() => {
            onNavigate('jm')
            onOpenChange(false)
          }}>
            <BookOpen />
            <span>JM 专区</span>
          </CommandItem>
          <CommandItem
            value="nav-library 书架 收藏"
            onSelect={() => {
              onNavigate('library')
              onOpenChange(false)
            }}
          >
            <Bookmark />
            <span>我的书架</span>
            <CommandShortcut>G L</CommandShortcut>
          </CommandItem>
          <CommandItem
            value="nav-history 历史 阅读记录 足迹"
            onSelect={() => {
              onNavigate('history')
              onOpenChange(false)
            }}
          >
            <History />
            <span>阅读历史</span>
            <CommandShortcut>G H</CommandShortcut>
          </CommandItem>
          <CommandItem
            value="nav-downloads 下载 队列 监控"
            onSelect={() => {
              onNavigate('downloads')
              onOpenChange(false)
            }}
          >
            <Download />
            <span>下载监控台</span>
            <CommandShortcut>G T</CommandShortcut>
          </CommandItem>
          <CommandItem
            value="nav-settings 设置 代理 Cookie"
            onSelect={() => {
              onNavigate('settings')
              onOpenChange(false)
            }}
          >
            <Settings />
            <span>引擎与源站设置</span>
            <CommandShortcut>G S</CommandShortcut>
          </CommandItem>
        </CommandGroup>

        <CommandSeparator />

        <CommandGroup heading="快捷操作">
          <CommandItem
            value="action-theme 切换主题 深色 浅色"
            onSelect={() => {
              onToggleTheme()
              onOpenChange(false)
            }}
          >
            {theme === 'dark' ? <Sun /> : <Moon />}
            <span>{theme === 'dark' ? '切换柔纸浅色主题' : '切换电影暗房主题'}</span>
          </CommandItem>
          <CommandItem
            value="action-drawer 打开下载监视器"
            onSelect={() => {
              onOpenDrawer()
              onOpenChange(false)
            }}
          >
            <Zap />
            <span>打开高速下载抽屉</span>
          </CommandItem>
          <CommandItem
            value="action-help 快捷键 帮助"
            onSelect={() => {
              onOpenChange(false)
              onOpenHelp()
            }}
          >
            <Keyboard />
            <span>查看快捷键速查</span>
            <CommandShortcut>?</CommandShortcut>
          </CommandItem>
        </CommandGroup>
      </CommandList>
    </CommandDialog>
  )
}

export function ShortcutHelpDialog({
  open,
  onOpenChange,
}: {
  open: boolean
  onOpenChange: (open: boolean) => void
}) {
  const rows = [
    { keys: ['⌘K', 'Ctrl K'], label: '打开全局命令面板' },
    { keys: ['/'], label: '聚焦顶栏漫画搜索框' },
    { keys: ['?'], label: '打开快捷键速查' },
    { keys: ['←', '→'], label: '阅读器切换上一章 / 下一章' },
    { keys: ['+', '-'], label: '阅读器缩放条漫画幅宽度' },
    { keys: ['Esc'], label: '关闭阅读器 / 弹窗 / 抽屉' },
  ]

  return (
    <Dialog open={open} onOpenChange={onOpenChange}>
      <DialogContent className="sm:max-w-[420px]">
        <DialogHeader>
          <DialogTitle>快捷键速查</DialogTitle>
          <DialogDescription>全站支持键盘高效导航与阅读控制</DialogDescription>
        </DialogHeader>
        <div className="divide-y divide-[var(--border)] rounded-lg border border-[var(--border)] bg-[var(--bg-subtle)]">
          {rows.map((r) => (
            <div key={r.label} className="flex items-center justify-between px-3.5 py-2.5 text-xs">
              <span className="text-foreground">{r.label}</span>
              <div className="flex items-center gap-1">
                {r.keys.map((k) => (
                  <kbd
                    key={k}
                    className="rounded border border-[var(--border-strong)] bg-card px-1.5 py-0.5 font-mono text-[10px] leading-none text-muted-foreground"
                  >
                    {k}
                  </kbd>
                ))}
              </div>
            </div>
          ))}
        </div>
      </DialogContent>
    </Dialog>
  )
}
