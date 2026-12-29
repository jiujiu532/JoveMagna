export type ThemeMode = 'dark' | 'light'

const STORAGE_KEY = 'jove_theme'

export function getInitialTheme(): ThemeMode {
  try {
    const saved = localStorage.getItem(STORAGE_KEY)
    if (saved === 'light' || saved === 'dark') return saved
  } catch {
    // ignore storage errors
  }
  return 'dark'
}

export function applyThemeClasses(theme: ThemeMode) {
  const root = document.documentElement
  root.dataset.theme = theme
  root.classList.toggle('dark', theme === 'dark')
  root.classList.toggle('light', theme === 'light')
  try {
    localStorage.setItem(STORAGE_KEY, theme)
  } catch {
    // ignore storage errors
  }
}

/**
 * DawmUI View Transitions 圆形扩散零拖尾主题切换：
 * 1. 匀顺穿透曲线：400ms + cubic-bezier(0.4, 0, 0.2, 1) + fill: 'both'
 * 2. 半径过冲出画：endRadius = maxCornerDist * 1.04
 * 3. 过渡期间挂载 .theme-transitioning 冻结内部 CSS transition，纯 GPU 裁切满帧不拖尾
 */
export function toggleThemeWithTransition(
  nextTheme: ThemeMode,
  onCommit: (theme: ThemeMode) => void,
  triggerEl?: HTMLElement | null,
) {
  const prefersReduced =
    typeof window !== 'undefined' &&
    window.matchMedia('(prefers-reduced-motion: reduce)').matches

  const doc = document as Document & {
    startViewTransition?: (cb: () => void) => {
      ready: Promise<void>
      finished: Promise<void>
    }
  }

  if (prefersReduced || !doc.startViewTransition) {
    applyThemeClasses(nextTheme)
    onCommit(nextTheme)
    return
  }

  let x = window.innerWidth - 64
  let y = 32
  if (triggerEl) {
    const rect = triggerEl.getBoundingClientRect()
    x = rect.left + rect.width / 2
    y = rect.top + rect.height / 2
  }

  const endRadius =
    Math.hypot(Math.max(x, window.innerWidth - x), Math.max(y, window.innerHeight - y)) * 1.04

  const root = document.documentElement
  root.classList.add('theme-transitioning')

  const transition = doc.startViewTransition(() => {
    applyThemeClasses(nextTheme)
    onCommit(nextTheme)
  })

  transition.ready
    .then(() => {
      document.documentElement.animate(
        {
          clipPath: [
            `circle(0px at ${x}px ${y}px)`,
            `circle(${endRadius}px at ${x}px ${y}px)`,
          ],
        },
        {
          duration: 400,
          easing: 'cubic-bezier(0.4, 0, 0.2, 1)',
          fill: 'both',
          pseudoElement: '::view-transition-new(root)',
        },
      )
    })
    .catch(() => {})

  transition.finished
    .finally(() => {
      root.classList.remove('theme-transitioning')
    })
}
