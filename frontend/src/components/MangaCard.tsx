import { useEffect, useState } from 'react'
import { motion } from 'framer-motion'
import { BookOpen } from 'lucide-react'
import { proxyImgUrl } from '@/api/client'
import { Skeleton } from '@/components/ui/skeleton'
import type { MangaCard as MangaCardType } from '@/types'

interface Props {
  manga: MangaCardType
  onClick: () => void
  ribbon?: 'HOT' | 'UP'
  badge?: string
  subtitle?: string
  eager?: boolean
}

export function MangaCard({ manga, onClick, ribbon, badge, subtitle, eager }: Props) {
  const [loaded, setLoaded] = useState(false)
  const [failed, setFailed] = useState(false)
  const [retry, setRetry] = useState(0)

  const baseSrc = manga.cover ? proxyImgUrl(manga.cover, manga.source) : ''
  const src = baseSrc ? (retry > 0 ? `${baseSrc}&_r=${retry}` : baseSrc) : ''

  useEffect(() => {
    setLoaded(false)
    setFailed(false)
    setRetry(0)
  }, [baseSrc])

  const handleError = () => {
    if (retry < 2) {
      const delay = retry === 0 ? 1100 : 2600
      window.setTimeout(() => {
        setRetry((r) => r + 1)
      }, delay)
    } else {
      setFailed(true)
    }
  }

  return (
    <motion.button
      type="button"
      onClick={onClick}
      whileHover={{ y: -4 }}
      whileTap={{ scale: 0.985 }}
      transition={{ type: 'spring', stiffness: 420, damping: 28 }}
      className="group relative flex flex-col rounded-xl text-left focus:outline-none focus-visible:ring-2 focus-visible:ring-[var(--brand)] focus-visible:ring-offset-2 focus-visible:ring-offset-[var(--bg)]"
    >
      {/* 无框高清海报主体：柔和微抬升投影 + 精准 3:4.2 比例 */}
      <div className="relative aspect-[3/4.2] w-full overflow-hidden rounded-xl bg-[var(--bg-subtle)] shadow-[0_2px_10px_rgba(15,17,21,0.12)] transition-shadow duration-300 group-hover:shadow-[0_14px_30px_rgba(15,17,21,0.28)] dark:shadow-[0_4px_14px_rgba(5,7,11,0.45)] dark:group-hover:shadow-[0_18px_36px_rgba(5,7,11,0.75)]">
        {src && !failed ? (
          <>
            {!loaded && <Skeleton className="absolute inset-0 rounded-xl" />}
            <img
              key={`${baseSrc}-${retry}`}
              src={src}
              alt={manga.title}
              loading={eager ? 'eager' : 'lazy'}
              decoding="async"
              onLoad={() => setLoaded(true)}
              onError={handleError}
              className={`h-full w-full object-cover transition-[transform,opacity] duration-500 ease-out group-hover:scale-[1.045] ${
                loaded ? 'opacity-100' : 'opacity-0'
              }`}
            />
          </>
        ) : (
          <div className="flex h-full w-full flex-col items-center justify-center gap-2 bg-gradient-to-br from-[var(--bg-subtle)] to-[var(--bg-elevated)] p-4 text-center text-[var(--ink-3)]">
            <BookOpen className="h-7 w-7 opacity-40" />
            <span className="line-clamp-2 text-xs leading-snug">{manga.title}</span>
          </div>
        )}

        {/* 细腻内描边，防止暗图或浅图边缘融入背景 */}
        <div className="pointer-events-none absolute inset-0 rounded-xl ring-1 ring-inset ring-[var(--border-strong)]/60 transition-colors duration-300 group-hover:ring-[var(--brand)]/45" />

        {/* 左上角紧凑刊号标 */}
        {(ribbon || badge) && (
          <span
            className={`absolute left-2.5 top-2.5 inline-flex h-[18px] items-center rounded-[5px] px-1.5 text-[10px] font-bold leading-none tracking-wider text-[#f8f9fb] shadow-sm ${
              ribbon === 'UP' ? 'bg-[#1c2028]/88 backdrop-blur-xs' : 'bg-[var(--brand)]'
            }`}
          >
            {ribbon || badge}
          </span>
        )}

        {/* 右下角克制源站胶囊 */}
        {manga.source && (
          <span className="absolute bottom-2 right-2 inline-flex h-[18px] items-center rounded-[5px] bg-[#0f1115]/74 px-1.5 text-[10px] font-medium leading-none text-[#eef1f6] backdrop-blur-sm">
            {manga.source}
          </span>
        )}
      </div>

      <div className="mt-2.5 px-0.5">
        <h3 className="line-clamp-2 text-[13.5px] font-semibold leading-snug tracking-[-0.01em] text-[var(--ink)] transition-colors duration-150 group-hover:text-[var(--brand)]">
          {manga.title}
        </h3>
        {(subtitle || manga.genres) && (
          <p className="mt-0.5 truncate text-[11.5px] text-[var(--ink-3)]">
            {subtitle || manga.genres}
          </p>
        )}
      </div>
    </motion.button>
  )
}

export function MangaCardSkeleton() {
  return (
    <div className="flex flex-col">
      <Skeleton className="aspect-[3/4.2] w-full rounded-xl" />
      <div className="mt-2.5 space-y-1.5 px-0.5">
        <Skeleton className="h-3.5 w-4/5 rounded" />
        <Skeleton className="h-3 w-1/2 rounded" />
      </div>
    </div>
  )
}
