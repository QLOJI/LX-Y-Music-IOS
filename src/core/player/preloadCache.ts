import { downloadFile, mkdir, readDir, stat, stopDownload, temporaryDirectoryPath, unlink } from '@/utils/fs'
import { toMD5 } from '@/utils/tools'
import settingState from '@/store/setting/state'
import { preloadLog } from '@/utils/preloadLog'

// 【第 305 轮】下一首音频的整首预加载缓存。
// 启用「音频预加载」时：最后 10 秒拿到下一首链接后把整首音频下载到 Caches/Tmp 下的
// preload_music 目录，下一首起播时 online.ts 取链直接命中本地文件（不再卡「缓存中」）。
// 下载在原生下载线程里跑，不阻塞 JS、不碰当前播放；失败只清理自己，原取链/降级链照旧。
const PRELOAD_CACHE_SUBDIR = 'preload_music'
const MAX_PRELOAD_ENTRIES = 2
// 【第 307 轮】起播瞬间上一轮在途的整曲预下载还没收尾时：估算剩余下载时间不超过它（2s）
// 就等它下完再用本地文件起播；【第 309 轮】差得远也不取消/不清缓存——边播放边继续下完。
const WAIT_INFLIGHT_MAX_MS = 2000
const WAIT_INFLIGHT_GRACE_MS = 1500
const WAIT_INFLIGHT_UNKNOWN_MS = 1000
const isRemoteUrl = (url: string) => /^https?:\/\//i.test(url)
const getCacheDir = () => `${temporaryDirectoryPath}/${PRELOAD_CACHE_SUBDIR}`

interface PreloadedEntry {
  primaryId: string
  path: string
  url: string
  quality: LX.Quality | null
}

interface InflightDownload {
  musicId: string
  aliasId: string | null
  path: string
  quality: LX.Quality | null
  jobId: number | undefined
  seq: number
  startedAt: number
  contentLength: number
  bytesWritten: number
  done: Promise<void>
  resolveDone: () => void
}

const entries = new Map<string, PreloadedEntry>()
// 源歌 id → 主条目 id（meta.toggleMusicInfo 的换源目标曲也能命中同一份缓存）
const aliasToPrimary = new Map<string, string>()
let inflight: InflightDownload | null = null
let seqCounter = 0

const findEntry = (musicInfo: { id?: string | null }): PreloadedEntry | null => {
  const id = musicInfo?.id
  if (!id) return null
  const direct = entries.get(id)
  if (direct) return direct
  const primary = aliasToPrimary.get(id)
  return primary ? entries.get(primary) ?? null : null
}

const removeEntry = (entry: PreloadedEntry) => {
  entries.delete(entry.primaryId)
  for (const [alias, primary] of aliasToPrimary) {
    if (primary === entry.primaryId) aliasToPrimary.delete(alias)
  }
}

const getAudioExt = (url: string, quality?: LX.Quality | null) => {
  const clean = url.split(/[?#]/)[0]
  const match = /\.([a-z0-9]{2,5})$/i.exec(clean)
  if (match) {
    const ext = match[1].toLowerCase()
    if (['mp3', 'flac', 'm4a', 'aac', 'ogg', 'opus', 'wav', 'ape', 'wma', 'm4b'].includes(ext)) return ext
  }
  return quality === 'flac' || quality === 'flac24bit' || quality === 'hires' || quality === 'master' || quality === 'atmos' || quality === 'atmos_plus' ? 'flac' : 'mp3'
}

const fileIsUsable = async(path: string) => {
  const info = await stat(path).catch(() => null)
  return !!info && info.size > 0
}

/** 取消在途的下一首音频下载（切歌 / 停止时调用），并清掉半成品 */
export const cancelPreloadAudio = () => {
  const cur = inflight
  if (!cur) return
  inflight = null
  seqCounter++
  cur.resolveDone()
  if (typeof cur.jobId == 'number') stopDownload(cur.jobId)
  void unlink(cur.path).catch(() => {})
}

/** 【第 307 轮】切歌时：在途下载的目标就是切过去的新歌 → 保留它（起播取链按剩余量决定等它或取消） */
export const cancelPreloadAudioExcept = (musicId?: string | null) => {
  const cur = inflight
  if (!cur || !musicId) return cancelPreloadAudio()
  if (cur.musicId === musicId || cur.aliasId === musicId) return
  cancelPreloadAudio()
}

const findUsablePreloadedUrl = async(
  musicInfo: { id?: string | null },
  quality?: LX.Quality | null,
): Promise<{ url: string, quality: LX.Quality | null } | null> => {
  const entry = findEntry(musicInfo)
  if (!entry) return null
  if (quality != null && quality !== entry.quality) return null
  if (!(await fileIsUsable(entry.path).catch(() => false))) {
    removeEntry(entry)
    return null
  }
  return { url: entry.path, quality: entry.quality }
}

/** 起播取链时用：命中（且文件仍在）返回本地路径与该次预加载的达成档 */
export const getPreloadedMusicUrl = async(
  musicInfo: { id?: string | null },
  quality?: LX.Quality | null,
): Promise<{ url: string, quality: LX.Quality | null } | null> => {
  const hit = await findUsablePreloadedUrl(musicInfo, quality)
  if (hit) {
    // 【第 308 轮】起播命中整曲预加载缓存：直接播本地文件（可据此核对「下首歌是否用了缓存」）
    console.log('preload audio cache hit', musicInfo?.id ?? '')
    return hit
  }
  // 【第 307 轮】上一轮最后 10 秒开始的整曲预下载可能还没收尾（下载耗时超过剩余播放时间）：
  // 快下完了就等它一下，用本地文件起播。
  // 【第 309 轮】没下完也不取消/不清缓存：边播放（远程流）边让在途下载沿用已下载的进度
  // 继续下完，落地后照常存条目（回放/下次直接命中）。
  const cur = inflight
  if (!cur) return null
  const id = musicInfo?.id
  if (!id || (cur.musicId !== id && cur.aliasId !== id)) return null
  if (quality != null && quality !== cur.quality) return null
  const elapsed = Date.now() - cur.startedAt
  const hasProgress = cur.contentLength > 0 && cur.bytesWritten > 0 && elapsed > 0
  const remainingMs = hasProgress
    ? Math.max(0, (cur.contentLength - cur.bytesWritten) / (cur.bytesWritten / elapsed))
    : WAIT_INFLIGHT_UNKNOWN_MS
  if (remainingMs > WAIT_INFLIGHT_MAX_MS) {
    console.log('preload audio cache continue in background', id, `~${Math.round(remainingMs)}ms left`)
    return null
  }
  preloadLog.info(`Audio cache wait at play: ~${Math.round(remainingMs)}ms left`)
  await Promise.race([
    cur.done,
    new Promise<void>((resolve) => setTimeout(resolve, remainingMs + WAIT_INFLIGHT_GRACE_MS)),
  ])
  const waited = await findUsablePreloadedUrl(musicInfo, quality)
  if (waited) {
    console.log('preload audio cache hit (waited)', musicInfo?.id ?? '')
    return waited
  }
  // 等不到（超时）：不取消在途下载，让它继续下完（边播放边缓存），本次先走远程流
  console.log('preload audio cache wait timeout, continue in background', id)
  return null
}

/** 刷新重取 / 下载任务：作废某首歌的预加载缓存（含本地文件），避免下次重播又命中坏文件 */
export const removePreloadedMusic = async(musicInfo: { id?: string | null }) => {
  const entry = findEntry(musicInfo)
  if (!entry) return
  removeEntry(entry)
  await unlink(entry.path).catch(() => {})
}

/** 【第 306 轮】清除缓存按钮：作废全部整曲预加载缓存（取消在途下载 + 清空内存表 + 删掉目录里全部文件） */
export const clearPreloadedMusicCache = async() => {
  cancelPreloadAudio()
  for (const entry of entries.values()) {
    void unlink(entry.path).catch(() => {})
  }
  entries.clear()
  aliasToPrimary.clear()
  const list = await readDir(getCacheDir()).catch(() => [])
  for (const item of list) {
    if (item.isDirectory) continue
    await unlink(item.path).catch(() => {})
  }
}

const storeEntry = (musicInfo: LX.Music.MusicInfo, data: { path: string, url: string, quality: LX.Quality | null }) => {
  const prev = entries.get(musicInfo.id)
  if (prev) {
    removeEntry(prev)
    if (prev.path !== data.path) void unlink(prev.path).catch(() => {})
  }
  const entry: PreloadedEntry = { primaryId: musicInfo.id, ...data }
  entries.set(entry.primaryId, entry)
  const toggleId = (musicInfo.meta as any)?.toggleMusicInfo?.id
  if (typeof toggleId == 'string' && toggleId && toggleId !== entry.primaryId) aliasToPrimary.set(toggleId, entry.primaryId)
  while (entries.size > MAX_PRELOAD_ENTRIES) {
    const oldestKey = entries.keys().next().value
    if (oldestKey == null) break
    const oldest = entries.get(oldestKey)
    entries.delete(oldestKey)
    if (oldest) {
      removeEntry(oldest)
      void unlink(oldest.path).catch(() => {})
    }
  }
}

/**
 * 把下一首整首音频下载到本地预加载缓存（受「启用音频预加载」开关门控）。
 * 返回 true：已缓存完成 / 已在缓存中；返回 false：开关关闭或非在线远程链接（交给旧链路）；
 * 下载失败时抛错（调用方据此走既有「作废链接 → 刷新重取」）。
 */
export const preloadNextMusicAudio = async(
  musicInfo: LX.Player.PlayMusic,
  url: string,
  quality?: LX.Quality | null,
): Promise<boolean> => {
  if (!settingState.setting['player.isEnableAudioPreload']) return false
  if (!url || !isRemoteUrl(url)) return false
  if ('progress' in musicInfo) return false
  if (musicInfo.source == 'local') return false
  const targetQuality = quality ?? null
  const existing = entries.get(musicInfo.id)
  if (existing && (targetQuality == null || existing.quality === targetQuality) && await fileIsUsable(existing.path).catch(() => false)) return true
  if (inflight && inflight.musicId === musicInfo.id) return true

  cancelPreloadAudio()
  const seq = ++seqCounter
  const filePath = `${getCacheDir()}/${toMD5(`${musicInfo.id}_${targetQuality ?? 'auto'}`)}.${getAudioExt(url, targetQuality)}`
  await mkdir(getCacheDir()).catch(() => {})
  await unlink(filePath).catch(() => {})
  preloadLog.info(`Audio cache start: "${musicInfo.name}" (${targetQuality ?? 'auto'})`)
  let resolveDone = () => {}
  const done = new Promise<void>((resolve) => { resolveDone = resolve })
  const toggleId = (musicInfo.meta as any)?.toggleMusicInfo?.id
  const aliasId = typeof toggleId == 'string' && toggleId && toggleId !== musicInfo.id ? toggleId : null
  const task = downloadFile(url, filePath, {
    progressInterval: 250,
    begin: (res: { contentLength?: number }) => {
      if (inflight?.seq === seq && res?.contentLength && res.contentLength > 0) inflight.contentLength = res.contentLength
    },
    progress: (res: { contentLength?: number, bytesWritten?: number }) => {
      if (inflight?.seq !== seq) return
      if (res?.contentLength && res.contentLength > 0) inflight.contentLength = res.contentLength
      if (typeof res?.bytesWritten == 'number') inflight.bytesWritten = res.bytesWritten
    },
  })
  inflight = {
    musicId: musicInfo.id,
    aliasId,
    path: filePath,
    quality: targetQuality,
    jobId: task.jobId,
    seq,
    startedAt: Date.now(),
    contentLength: 0,
    bytesWritten: 0,
    done,
    resolveDone,
  }
  try {
    let result: { statusCode?: number, bytesWritten?: number } | null = null
    try {
      result = await task.promise as any
    } catch (err) {
      if (inflight?.seq === seq) inflight = null
      await unlink(filePath).catch(() => {})
      preloadLog.warn(`Audio cache failed: ${(err as any)?.message ?? err}`)
      throw err
    }
    if (inflight?.seq !== seq) {
      // 期间被取消 / 被新的一首取代：丢弃半成品
      await unlink(filePath).catch(() => {})
      return false
    }
    inflight = null
    const code = result?.statusCode
    const statusOk = code == null || (code >= 200 && code < 300)
    const bytesOk = result?.bytesWritten == null || result.bytesWritten > 0
    if (!statusOk || !bytesOk || !(await fileIsUsable(filePath))) {
      await unlink(filePath).catch(() => {})
      preloadLog.warn(`Audio cache failed: status=${code ?? 'unknown'} bytes=${result?.bytesWritten ?? 'unknown'}`)
      throw new Error(`preload audio failed${code != null ? ` (${code})` : ''}`)
    }
    storeEntry(musicInfo, { path: filePath, url, quality: targetQuality })
    preloadLog.info(`Audio cache done: "${musicInfo.name}" (${targetQuality ?? 'auto'})`)
    return true
  } finally {
    resolveDone()
  }
}
