import { downloadFile, mkdir, readDir, stat, stopDownload, temporaryDirectoryPath, unlink } from '@/utils/fs'
import { toMD5 } from '@/utils/tools'
import settingState from '@/store/setting/state'
import playerState from '@/store/player/state'
import { preloadLog } from '@/utils/preloadLog'
import {
  cancelAllPreloadDownloads,
  cancelPreloadDownload,
  getPreloadServerUrl,
  isPreloadServerSupported,
  onPreloadDownloadEvent,
  startPreloadDownload,
} from '@/utils/nativeModules/preloadServer'

// 【第 305 轮】下一首音频的整首预加载缓存。
// 启用「音频预加载」时：最后 10 秒拿到下一首链接后把整首音频下载到 Caches/Tmp 下的
// preload_music 目录，下一首起播时 online.ts 取链直接命中本地文件（不再卡「缓存中」）。
// 【第 310 轮】下载改由原生模块渐进写盘（iOS RNFS 是下载完才落盘，读不到半截文件）：
// 下一首起播时若还没下完，把「已下载 + 正在增长」的本机文件经 127.0.0.1 只读 HTTP 服务
// 交给播放器 —— 已缓存的前缀直接复用、边播边下，缓冲进度条跟着下载进度走，
// 不再从远程重下开头。原生模块缺失时退回旧路径（RNFS 下载 + 未下完走远程流）。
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
  token: string
}

interface InflightDownload {
  musicId: string
  aliasId: string | null
  path: string
  url: string
  quality: LX.Quality | null
  token: string
  seq: number
  startedAt: number
  contentLength: number
  bytesWritten: number
  done: Promise<void>
  resolveDone: () => void
  native: boolean
  jobId: number | undefined
  cancelled: boolean
}

const entries = new Map<string, PreloadedEntry>()
// 源歌 id → 主条目 id（meta.toggleMusicInfo 的换源目标曲也能命中同一份缓存）
const aliasToPrimary = new Map<string, string>()
// 【第 310 轮】在途下载不再只有一个：正在播的这首（可能还在用它的本地流「边播边缓存」）
// 与下一首的预下载可以同时存在；旧目标由 cancelDownloadsExcept 按当前播放歌曲清理。
const downloads = new Set<InflightDownload>()
let seqCounter = 0

const findEntry = (musicInfo: { id?: string | null }): PreloadedEntry | null => {
  const id = musicInfo?.id
  if (!id) return null
  const direct = entries.get(id)
  if (direct) return direct
  const primary = aliasToPrimary.get(id)
  return primary ? entries.get(primary) ?? null : null
}

const findDownload = (musicInfo: { id?: string | null }): InflightDownload | null => {
  const id = musicInfo?.id
  if (!id) return null
  for (const dl of downloads) {
    if (dl.musicId === id || dl.aliasId === id) return dl
  }
  return null
}

/** 【第 313 轮】切歌判定用：这首歌是否正是预加载的目标（整曲缓存已落地或在途整曲下载在册） */
export const hasPreloadedTarget = (musicInfo: { id?: string | null }) => {
  return !!(findEntry(musicInfo) || findDownload(musicInfo))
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

// ---- 原生渐进下载事件路由（token → 等待中的 promise） ----
const nativePending = new Map<string, { resolve: (result: { statusCode: number, bytesWritten: number }) => void, reject: (err: Error) => void }>()
let nativeEventsBound = false
const ensureNativeEvents = () => {
  if (nativeEventsBound) return
  nativeEventsBound = true
  onPreloadDownloadEvent((event) => {
    const pending = nativePending.get(event.token)
    if (!pending) return
    nativePending.delete(event.token)
    if (event.type == 'done') {
      pending.resolve({ statusCode: event.statusCode, bytesWritten: event.bytesWritten })
    } else {
      pending.reject(new Error(event.message || `preload audio failed (${event.statusCode})`))
    }
  })
}

const cancelDownload = (dl: InflightDownload) => {
  if (!downloads.has(dl)) return
  downloads.delete(dl)
  dl.cancelled = true
  preloadLog.info(`Audio cache cancel: ${dl.musicId}`)
  seqCounter++
  dl.resolveDone()
  if (dl.native) {
    const pending = nativePending.get(dl.token)
    if (pending) {
      nativePending.delete(dl.token)
      pending.reject(new Error('preload audio cancelled'))
    }
    cancelPreloadDownload(dl.token)
  } else if (typeof dl.jobId == 'number') {
    stopDownload(dl.jobId)
  }
  void unlink(dl.path).catch(() => {})
}

/** 取消在途的下一首音频下载（切歌 / 停止时调用），并清掉半成品 */
export const cancelPreloadAudio = () => {
  for (const dl of Array.from(downloads)) cancelDownload(dl)
}

/** 【第 307 轮】切歌时：在途下载的目标就是切过去的新歌 → 保留它（起播取链按剩余量决定等它或取消） */
export const cancelPreloadAudioExcept = (musicId?: string | null) => {
  if (!musicId) {
    cancelPreloadAudio()
    return
  }
  for (const dl of Array.from(downloads)) {
    if (dl.musicId === musicId || dl.aliasId === musicId) continue
    cancelDownload(dl)
  }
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
    cancelPreloadDownload(entry.token)
    preloadLog.warn(`Audio cache entry unusable, removed: ${entry.primaryId}`)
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
    preloadLog.info(`Audio cache hit (local file): ${musicInfo?.id ?? ''}`)
    return hit
  }
  // 【第 307 轮】上一轮最后 10 秒开始的整曲预下载可能还没收尾（下载耗时超过剩余播放时间）
  const dl = findDownload(musicInfo)
  if (!dl || dl.cancelled) {
    preloadLog.info(`Audio cache miss: ${musicInfo?.id ?? ''}`)
    return null
  }
  if (quality != null && quality !== dl.quality) {
    preloadLog.info(`Audio cache miss (quality mismatch ${quality} != ${dl.quality}): ${musicInfo?.id ?? ''}`)
    return null
  }
  // 【第 310 轮】还没下完：把「已下载的前缀 + 正在增长的文件」通过本机只读流地址交给播放器，
  // 已缓存的部分直接复用（不重新下载开头），播放器边播、下载边续完，缓冲进度条 = 下载进度
  if (dl.native) {
    const serverUrl = await getPreloadServerUrl(dl.token, getAudioExt(dl.url, dl.quality))
    if (serverUrl) {
      console.log('preload audio cache stream', musicInfo?.id ?? '', `~${Math.round(dl.bytesWritten / 1024)}KB/${dl.contentLength > 0 ? Math.round(dl.contentLength / 1024) + 'KB' : 'auto'}`)
      preloadLog.info(`Audio cache stream (local server): ${musicInfo?.id ?? ''}`)
      return { url: serverUrl, quality: dl.quality }
    }
  }
  // 原生流不可用时的旧口径：快下完了就等它一下，用本地文件起播；
  // 【第 309 轮】没下完也不取消/不清缓存：边播放（远程流）边让在途下载沿用已下载的进度
  // 继续下完，落地后照常存条目（回放/下次直接命中）。
  const id = musicInfo?.id
  const elapsed = Date.now() - dl.startedAt
  const hasProgress = dl.contentLength > 0 && dl.bytesWritten > 0 && elapsed > 0
  const remainingMs = hasProgress
    ? Math.max(0, (dl.contentLength - dl.bytesWritten) / (dl.bytesWritten / elapsed))
    : WAIT_INFLIGHT_UNKNOWN_MS
  if (remainingMs > WAIT_INFLIGHT_MAX_MS) {
    console.log('preload audio cache continue in background', id, `~${Math.round(remainingMs)}ms left`)
    return null
  }
  preloadLog.info(`Audio cache wait at play: ~${Math.round(remainingMs)}ms left`)
  await Promise.race([
    dl.done,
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
  const dl = findDownload(musicInfo)
  if (dl) cancelDownload(dl)
  const entry = findEntry(musicInfo)
  if (!entry) return
  removeEntry(entry)
  cancelPreloadDownload(entry.token)
  await unlink(entry.path).catch(() => {})
}

/** 【第 306 轮】清除缓存按钮：作废全部整曲预加载缓存（取消在途下载 + 清空内存表 + 删掉目录里全部文件） */
export const clearPreloadedMusicCache = async() => {
  cancelPreloadAudio()
  cancelAllPreloadDownloads()
  preloadLog.info('Audio cache cleared (all)')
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

const storeEntry = (musicInfo: LX.Music.MusicInfo, data: { path: string, url: string, quality: LX.Quality | null, token: string }) => {
  const prev = entries.get(musicInfo.id)
  if (prev) {
    removeEntry(prev)
    cancelPreloadDownload(prev.token)
    if (prev.path !== data.path) void unlink(prev.path).catch(() => {})
  }
  const entry: PreloadedEntry = { primaryId: musicInfo.id, ...data }
  entries.set(entry.primaryId, entry)
  const toggleId = (musicInfo.meta as any)?.toggleMusicInfo?.id
  if (typeof toggleId == 'string' && toggleId && toggleId !== entry.primaryId) aliasToPrimary.set(toggleId, entry.primaryId)
  while (entries.size > MAX_PRELOAD_ENTRIES) {
    // 跳过正在播放的那首（可能还在经本机流读它的文件：删文件/停服务会让正在播的歌断流）
    const playingEntry = findEntry({ id: playerState.musicInfo?.id })
    let oldestKey: string | null = null
    for (const key of entries.keys()) {
      if (playingEntry && key === playingEntry.primaryId) continue
      oldestKey = key
      break
    }
    if (oldestKey == null) break
    const oldest = entries.get(oldestKey)
    entries.delete(oldestKey)
    if (oldest) {
      removeEntry(oldest)
      cancelPreloadDownload(oldest.token)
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
  if (findDownload(musicInfo)) return true

  // 【第 310 轮】开始新预下载前只清「不是当前正在播放」的旧在途：正在播的这首若还在
  // 边播边缓存（本机流），必须让它继续下完，不能被下一首的预下载搅掉
  cancelPreloadAudioExcept(playerState.musicInfo?.id)
  const seq = ++seqCounter
  const baseToken = toMD5(`${musicInfo.id}_${targetQuality ?? 'auto'}`)
  // token 带 seq：同一首歌重新下载 / 被取消重来时不会误伤旧事件
  const token = `${baseToken}_${seq}`
  const ext = getAudioExt(url, targetQuality)
  const filePath = `${getCacheDir()}/${baseToken}.${ext}`
  await mkdir(getCacheDir()).catch(() => {})
  await unlink(filePath).catch(() => {})
  preloadLog.info(`Audio cache start: "${musicInfo.name}" (${targetQuality ?? 'auto'})`)
  let resolveDone = () => {}
  const done = new Promise<void>((resolve) => { resolveDone = resolve })
  const toggleId = (musicInfo.meta as any)?.toggleMusicInfo?.id
  const aliasId = typeof toggleId == 'string' && toggleId && toggleId !== musicInfo.id ? toggleId : null
  const useNative = isPreloadServerSupported()
  const dl: InflightDownload = {
    musicId: musicInfo.id,
    aliasId,
    path: filePath,
    url,
    quality: targetQuality,
    token,
    seq,
    startedAt: Date.now(),
    contentLength: 0,
    bytesWritten: 0,
    done,
    resolveDone,
    native: useNative,
    jobId: undefined,
    cancelled: false,
  }
  downloads.add(dl)
  try {
    let result: { statusCode?: number, bytesWritten?: number } | null = null
    try {
      if (useNative) {
        ensureNativeEvents()
        result = await new Promise<{ statusCode: number, bytesWritten: number }>((resolve, reject) => {
          nativePending.set(token, { resolve, reject })
          startPreloadDownload(token, url, filePath, ext)
        }).then((r) => {
          dl.bytesWritten = r.bytesWritten
          if (dl.contentLength <= 0) dl.contentLength = r.bytesWritten
          return r
        })
      } else {
        const task = downloadFile(url, filePath, {
          progressInterval: 250,
          begin: (res: { contentLength?: number }) => {
            if (dl.cancelled) return
            if (res?.contentLength && res.contentLength > 0) dl.contentLength = res.contentLength
          },
          progress: (res: { contentLength?: number, bytesWritten?: number }) => {
            if (dl.cancelled) return
            if (res?.contentLength && res.contentLength > 0) dl.contentLength = res.contentLength
            if (typeof res?.bytesWritten == 'number') dl.bytesWritten = res.bytesWritten
          },
        })
        dl.jobId = task.jobId
        result = await task.promise as any
        if (typeof result?.bytesWritten == 'number') dl.bytesWritten = result.bytesWritten
      }
    } catch (err) {
      if (!dl.cancelled) {
        downloads.delete(dl)
        if (useNative) cancelPreloadDownload(token)
        await unlink(filePath).catch(() => {})
        preloadLog.warn(`Audio cache failed: ${(err as any)?.message ?? err}`)
      }
      throw err
    }
    if (dl.cancelled || !downloads.has(dl)) {
      // 期间被取消 / 被新的一首取代：丢弃半成品
      await unlink(filePath).catch(() => {})
      return false
    }
    downloads.delete(dl)
    const code = result?.statusCode
    const statusOk = code == null || (code >= 200 && code < 300)
    const bytesOk = result?.bytesWritten == null || result.bytesWritten > 0
    if (!statusOk || !bytesOk || !(await fileIsUsable(filePath))) {
      if (useNative) cancelPreloadDownload(token)
      await unlink(filePath).catch(() => {})
      preloadLog.warn(`Audio cache failed: status=${code ?? 'unknown'} bytes=${result?.bytesWritten ?? 'unknown'}`)
      throw new Error(`preload audio failed${code != null ? ` (${code})` : ''}`)
    }
    storeEntry(musicInfo, { path: filePath, url, quality: targetQuality, token })
    preloadLog.info(`Audio cache done: "${musicInfo.name}" (${targetQuality ?? 'auto'})`)
    return true
  } finally {
    resolveDone()
  }
}
