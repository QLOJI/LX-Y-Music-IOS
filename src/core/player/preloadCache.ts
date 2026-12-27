import { downloadFile, existsFile, mkdir, readDir, stat, stopDownload, temporaryDirectoryPath, unlink } from '@/utils/fs'
import { toMD5 } from '@/utils/tools'
import settingState from '@/store/setting/state'
import { preloadLog } from '@/utils/preloadLog'

// 【第 305 轮】下一首音频的整首预加载缓存。
// 启用「音频预加载」时：最后 10 秒拿到下一首链接后把整首音频下载到 Caches/Tmp 下的
// preload_music 目录，下一首起播时 online.ts 取链直接命中本地文件（不再卡「缓存中」）。
// 下载在原生下载线程里跑，不阻塞 JS、不碰当前播放；失败只清理自己，原取链/降级链照旧。
const PRELOAD_CACHE_SUBDIR = 'preload_music'
const MAX_PRELOAD_ENTRIES = 2
const isRemoteUrl = (url: string) => /^https?:\/\//i.test(url)
const getCacheDir = () => `${temporaryDirectoryPath}/${PRELOAD_CACHE_SUBDIR}`

interface PreloadedEntry {
  primaryId: string
  path: string
  url: string
  quality: LX.Quality | null
}

const entries = new Map<string, PreloadedEntry>()
// 源歌 id → 主条目 id（meta.toggleMusicInfo 的换源目标曲也能命中同一份缓存）
const aliasToPrimary = new Map<string, string>()
let inflight: { musicId: string, path: string, jobId: number | undefined, seq: number } | null = null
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
  if (typeof cur.jobId == 'number') stopDownload(cur.jobId)
  void unlink(cur.path).catch(() => {})
}

/** 起播取链时用：命中（且文件仍在）返回本地路径与该次预加载的达成档 */
export const getPreloadedMusicUrl = async(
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
  const task = downloadFile(url, filePath)
  inflight = { musicId: musicInfo.id, path: filePath, jobId: task.jobId, seq }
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
}
