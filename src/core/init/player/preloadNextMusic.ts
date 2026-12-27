import { getLyricInfo, getMusicUrlInfo } from '@/core/music'
import { removeMusicUrlAll } from '@/core/music/utils'
import { consumeAutoNextPending, getNextPlayMusicInfo, resetRandomNextMusicInfo } from '@/core/player/player'
import { startPreload } from '@/core/player/preload'
import { cancelPreloadAudio, cancelPreloadAudioExcept, clearPreloadedMusicCache, hasPreloadedTarget, preloadNextMusicAudio } from '@/core/player/preloadCache'
import { preloadLog } from '@/utils/preloadLog'
import { checkUrl } from '@/utils/request'
import playerState from '@/store/player/state'
import { getPositionStamped, isCached } from '@/plugins/player/utils'
import { AppState, Platform } from 'react-native'
import BackgroundTimer from 'react-native-background-timer'
import { prefetchNativeFlacPlayback } from '@/plugins/player/nativeFlac'
import { onPreloadNext } from '@/utils/nativeModules/utils'


const preloadMusicInfo = {
  isLoading: false,
  preProgress: 0,
  // 竞态保护（对齐上游 usePreloadNextMusic 的 requestId）：每次发起预加载递增，
  // 异步各步回来后校验——期间切歌/失效时旧结果全部作废，不会把旧歌的 info 挂进来
  requestId: 0,
  info: null as LX.Player.PlayMusicInfo | null,
}
const resetPreloadInfo = () => {
  // request 递增而非归零：让所有在途异步结果因 id 不匹配而作废（含归零后的旧请求）
  preloadMusicInfo.requestId++
  preloadMusicInfo.preProgress = 0
  preloadMusicInfo.info = null
  preloadMusicInfo.isLoading = false
}
const warmPreloadUrl = async(musicInfo: LX.Player.PlayMusic, url: string, quality?: LX.Quality | null) => {
  // 本地文件（上一轮预加载已缓存）：已可直接播放，无需校验/下载
  if (!/^https?:\/\//i.test(url)) return
  // 【第 305 轮】启用「音频预加载」时：拿到下一首链接后把整首歌缓存到本地（本地缓存命中则直接返回）
  if (await preloadNextMusicAudio(musicInfo, url, quality)) return

  if (await prefetchNativeFlacPlayback(musicInfo, url, quality)) return

  const [cached, available] = await Promise.all([
    isCached(url),
    checkUrl(url).then(() => true).catch(() => false),
  ])
  if (!cached && !available) throw new Error('preload unavailable')
}
const preloadNextMusicUrl = async(curTime: number) => {
  if (preloadMusicInfo.isLoading || curTime - preloadMusicInfo.preProgress < 2) return
  const currentMusicId = playerState.musicInfo.id
  if (!currentMusicId) return

  // 【第 124 轮】最后 10 秒的取链不再受「音频预加载」开关门控：这条是用户点名的
  // 核心行为（取下一首链接、下首直接复用缓存），与参考工程一致 —— 参考工程的
  // usePreloadNextMusic 里也没有这道开关；开关只控制 core/player/preload.ts 的完整
  // 预加载（歌词预取 + 换源兜底链）。此前一旦持久化值为 false，整条取链就静默失踪。

  preloadMusicInfo.isLoading = true
  const requestId = ++preloadMusicInfo.requestId
  preloadMusicInfo.preProgress = curTime
  console.log('preload next music url')
  const info = await getNextPlayMusicInfo().catch(() => null)
  if (!info || requestId !== preloadMusicInfo.requestId || playerState.musicInfo.id !== currentMusicId) {
    if (requestId === preloadMusicInfo.requestId) preloadMusicInfo.isLoading = false
    return
  }

  preloadMusicInfo.info = info
  let warmed = false
  const urlInfo = await getMusicUrlInfo({ musicInfo: info.musicInfo }).catch(() => null)
  if (urlInfo?.url) {
    console.log('preload url', urlInfo.url)
    try {
      if (requestId !== preloadMusicInfo.requestId) return
      await warmPreloadUrl(info.musicInfo, urlInfo.url, urlInfo.quality)
      warmed = true
    } catch {
      // 【第 307 轮】切歌已作废本轮预加载（requestId 变了）：绝不能再清 URL 缓存/刷新重取——
      // 那会把刚在播的新歌的链接缓存删掉，起播时又得重新取链。
      if (requestId !== preloadMusicInfo.requestId) return
      // 【第 53 轮第 2 条】预热失败 = 这条链接不可用：先把它的缓存整体作废再重取。
      // 不作废的话，下一次播放这首歌时读缓存仍会**首选命中**这条坏链（预取写入的坏链
      // 与重取到的好链可能落在不同档位的键上，见 core/music/utils.removeMusicUrlAll 的
      // 两段式说明），于是「先拿坏链试一次、再重新请求一次」的循环永远打不破——
      // 与用户要求的「链接可用就沿用缓存、别再取链」正好相反。
      await removeMusicUrlAll(info.musicInfo).catch(() => {})
      const refreshedUrlInfo = await getMusicUrlInfo({ musicInfo: info.musicInfo, isRefresh: true }).catch(() => null)
      console.log('preload url refresh', refreshedUrlInfo?.url ?? '')
      if (requestId !== preloadMusicInfo.requestId) return
      if (refreshedUrlInfo?.url) {
        try {
          await warmPreloadUrl(info.musicInfo, refreshedUrlInfo.url, refreshedUrlInfo.quality)
          warmed = true
        } catch {}
      }
    }
  }
  if (requestId === preloadMusicInfo.requestId) {
    preloadMusicInfo.isLoading = false
    // 【第 123 轮】这一轮没拿到可用链接（取链失败 / 预热失败）不占 memo：后面的进度拍
    // （2s 防重入后）还能再试一次，不会因为一次网络抖动就整首不再预取。
    if (!warmed) preloadMusicInfo.info = null
  }
}

// 【第 113 轮】播放中就把下一首的歌词取好：自动切歌时歌词已在缓存里，0:00 就有
// 时间轴可显示（否则要等网络回来，前奏段是空的）。只在起播后触发 —— musicToggled
// 时洗牌袋还没记账，提前取会把当前歌当成下一首；最后 12 秒跳过，交给
// preloadNextMusicUrl 那条链，避免两个入口同时向袋子里取歌。
const lyricPrefetchInfo = { musicId: '', loading: false }
const preloadNextMusicLyric = async() => {
  const currentMusicId = playerState.musicInfo.id
  if (!currentMusicId) return
  if (lyricPrefetchInfo.loading || lyricPrefetchInfo.musicId === currentMusicId) return
  const { nowPlayTime, maxPlayTime } = playerState.progress
  if (maxPlayTime > 10 && maxPlayTime - nowPlayTime < 12) return

  lyricPrefetchInfo.musicId = currentMusicId
  lyricPrefetchInfo.loading = true
  try {
    const info = await getNextPlayMusicInfo().catch(() => null)
    if (!info || playerState.musicInfo.id !== currentMusicId) return
    await getLyricInfo({ musicInfo: info.musicInfo }).catch(() => {})
  } finally {
    lyricPrefetchInfo.loading = false
  }
}

/** 【第 306 轮】清除缓存按钮：清完缓存后重置预加载态，当前歌仍在最后 10 秒时下一拍会重新取链并重新缓存下一首 */
export const resetPreloadNextMusic = () => {
  resetPreloadInfo()
  cancelPreloadAudio()
  lyricPrefetchInfo.musicId = ''
  lyricPrefetchInfo.loading = false
}

export default () => {
  const setProgress = (time: number) => {
    if (!playerState.musicInfo.id) return
    preloadMusicInfo.preProgress = time
  }

  // 【第 312 轮】Android 后台的最后 10 秒预取：iOS 有原生歌词时钟的 preload-next 事件
  //（锁屏 / 后台照发），JS 的 playProgressChanged 却被 AppState 门控停发 —— Android 没有
  // 那条原生事件，后台/锁屏就永远不会触发预取（无感连续播放只有 iOS 生效）。这里补一个
  // 仅 Android、仅播放中的 1s 位置探针：非前台时直接问引擎真实位置，进最后 10 秒走同一条
  // 预取链路（与 handlePlayProgressChanged 共用 preloadNextMusicUrl 的 2s 防重入 + memo +
  // requestId 守卫）；暂停 / 停止即停表，不常驻。
  let androidBgPreloadTimer: number | null = null
  const stopAndroidBgPreloadTimer = () => {
    if (androidBgPreloadTimer == null) return
    BackgroundTimer.clearInterval(androidBgPreloadTimer)
    androidBgPreloadTimer = null
  }
  const startAndroidBgPreloadTimer = () => {
    if (Platform.OS != 'android' || androidBgPreloadTimer != null) return
    androidBgPreloadTimer = BackgroundTimer.setInterval(() => {
      if (!playerState.isPlay || !playerState.musicInfo.id) return
      // 前台由 playProgressChanged 驱动，探针只管后台 / 锁屏
      if (AppState.currentState === 'active') return
      if (preloadMusicInfo.info || preloadMusicInfo.isLoading) return
      const duration = playerState.progress.maxPlayTime
      if (!(duration > 10)) return
      void getPositionStamped().then((stamped) => {
        if (!playerState.isPlay || !playerState.musicInfo.id) return
        if (preloadMusicInfo.info || preloadMusicInfo.isLoading) return
        const position = stamped.position
        if (!(position > 0) || !(duration - position < 10)) return
        void preloadNextMusicUrl(position)
          .catch(() => {})
          .then(() => {
            startPreload()
          })
      }).catch(() => {})
    }, 1000)
  }

  const handleSetPlayInfo = () => {
    stopAndroidBgPreloadTimer()
    resetPreloadInfo()
    const autoNext = consumeAutoNextPending()
    // 【第 313 轮】自然切歌判定加一道兜底：auto 标记没置上（异常结束链路 / 事件时序）时，
    // 只要切过去的新歌正是预加载的目标（整曲缓存已落地或在途整曲下载在册）仍按自然连续处理——
    // 否则会误走「手动切歌清整首缓存」分支把刚缓存好的下一首当场删掉，表现为预加载白做、
    // 下首仍重新缓冲/重下。手动切到别的歌（不是预加载目标）照旧清空整首缓存。
    if (autoNext || hasPreloadedTarget({ id: playerState.musicInfo.id })) {
      preloadLog.info(`preload switch: keep target (${autoNext ? 'auto' : 'target-match'})`)
      cancelPreloadAudioExcept(playerState.musicInfo.id)
    } else {
      preloadLog.info('preload switch: manual, clear cache')
      void clearPreloadedMusicCache()
    }
  }

  const handleConfigUpdated: typeof global.state_event.configUpdated = (keys, _settings) => {
    if (!keys.includes('player.togglePlayMethod')) return
    // 模式变了「下一首」也随之变化：memo 必须作废（第 113 轮起歌词预取会在起播时
    // 就写入 memo，不能再依赖 preloadMusicInfo.info 是否已有值）。
    resetRandomNextMusicInfo()
    if (!preloadMusicInfo.info || preloadMusicInfo.info.isTempPlay) return
    preloadMusicInfo.info = null
    preloadMusicInfo.preProgress = playerState.progress.nowPlayTime
  }

  const handlePlayProgressChanged: typeof global.state_event.playProgressChanged = (progress) => {
    const duration = progress.maxPlayTime
    // 触发时机（用户第 11 轮第 11 条）：播到最后 10 秒（剩余 < 10s）才开始预取下一首，
    // 不再是此前的一进歌（剩余 < 20s 起）就抢带宽。总长 ≤ 10s 的极短音频不预取，
    // 避免一开播就触发。preloadMusicInfo.info 有值即不再重复发起（一首歌只取一次）。
    if (duration > 10 && duration - progress.nowPlayTime < 10 && !preloadMusicInfo.info) {
      // 用户第 15 轮第 4 条：这里是「最后 10 秒」的统一触发点。先走本模块的暖链
      // （nativeFlac 预启动 / URL 预热），完成后再调 startPreload 跑完整预加载
      // （下一首歌词预取 + 换源兜底取链）。刻意串行：第二步能命中第一步刚写入的
      // URL 缓存（core/music 的 saveMusicUrl / getMusicUrl 按档位缓存），
      // 同一时刻不会对同一首歌发两次请求。core/player/preload.ts 内部还有一道
      // 时间闸（同样只放行最后 10 秒），controller 在起播时对它的调用不会再提前取歌。
      void preloadNextMusicUrl(progress.nowPlayTime)
        .catch(() => {})
        .then(() => {
          startPreload()
        })
    }
  }

  // 【第 125 轮】原生侧的最后 10 秒触发（锁屏 / 灵动岛 / 后台也发）：
  // JS 的 playProgressChanged 只在 App active 时才有，那些场景走这一条。
  // 与前台进度拍共用同一套守卫（isLoading / memo / requestId / 2s 防重入）。
  onPreloadNext((position) => {
    if (!playerState.playMusicInfo.musicInfo || preloadMusicInfo.info) return
    void preloadNextMusicUrl(position)
      .catch(() => {})
      .then(() => {
        startPreload()
      })
  })

  global.app_event.on('setProgress', setProgress)
  global.app_event.on('musicToggled', handleSetPlayInfo)
  global.app_event.on('play', () => {
    void preloadNextMusicLyric()
    startAndroidBgPreloadTimer()
  })
  global.app_event.on('pause', stopAndroidBgPreloadTimer)
  global.app_event.on('stop', stopAndroidBgPreloadTimer)
  global.app_event.on('error', stopAndroidBgPreloadTimer)
  global.state_event.on('configUpdated', handleConfigUpdated)
  global.state_event.on('playProgressChanged', handlePlayProgressChanged)
}
