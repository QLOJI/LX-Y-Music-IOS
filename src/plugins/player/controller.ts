import TrackPlayer from 'react-native-track-player'
import { Platform } from 'react-native'
import BackgroundTimer from 'react-native-background-timer'
import { updateMetaData } from './playList'
import { initUnifiedPlayerEngine, onUnifiedPlayerEvent } from './engine'
import { getNativeFlacTrackId, setNativeFlacRate } from './nativeFlac'
import { isSeekRecently, markSeekIntent } from '@/core/init/player/playProgress'
import { setPlaybackConfirmed } from '@/core/player/playbackGate'
import { getPositionStamped, elapsedSnapshotFields, isEmpty, isEngineOnMusic, setStop } from './utils'
// 【第 39 轮第 4 条】播放真正开始时的音量落地（带渐入预约时走斜坡）——见 volumeFade.ts
import { applyVolumeOnPlayStart } from './volumeFade'
import { exitApp } from '@/core/common'
import { playNext, retryCurrentUrlWithAvPlayer, setMusicUrl, setNextStartQuality } from '@/core/player/player'
import { isManualPause } from '@/core/player/manualPause'
import { getNextTryQuality, getLastTryQuality, removeMusicUrl, clearAllLastTryQuality } from '@/core/music/utils'
import { setStatusText } from '@/core/player/playStatus'
import playerState from '@/store/player/state'
import settingState from '@/store/setting/state'
import { playNowPlaying, pauseNowPlaying } from '@/utils/nativeModules/nowPlaying'
import { startPreload, stopPreload } from '@/core/player/preload'
import { savePlayInfo } from '@/utils/data'

let isInitialized = false

/**
 * 【第 59 轮第 2 条】勾选「与其他应用同时播放」的判定。
 * 与 service.ts 的同名判定同口径（勾选 = player.isHandleAudioFocus 为 false）。
 * 这里单独写一份而不是从 service.ts import：service.ts 顶部就 import 本文件（既有方向），
 * 反向引用会成环 —— 同 core/player/manualPause.ts 头部记录的那条理由。
 */
const isPlayWithOthers = () => settingState.setting['player.isHandleAudioFocus'] === false

/**
 * 【第 59 轮第 2 条】混音态下的**系统打断暂停抑制**（引擎自己报的暂停不算数）。
 *
 * 用户原话：「勾选后，播放其他应用音频，他会自动暂停，这个与其他应用同时播放相违背，
 * 保证勾选后无论播放什么视频音乐，都不会暂停，除非手动点击暂停播放」。
 *
 * 现场（RNTP / AVPlayer 路径）：勾选状态下另一个应用出声 → 系统打断压住会话 →
 * AVPlayer 自己暂停 → RNTP 发 'playback-state: paused' → 落到下面的 'paused' 分支 →
 * `global.app_event.pause()` → `setIsPlay(false)`：UI 当场变暂停；更糟的是 service.ts
 * 混音分支的抢回判据**全都以 `playerState.isPlay` 为前提**
 *（`if (!global.lx.isPlayedStop && playerState.isPlay && !isManualPause()) play()`，
 * 以及 scheduleMixReclaim 的 reclaim 闸门）—— 这一翻就让「别的音频结束后自动把声音抢回来」
 * 整条链失效，音乐就一直停在那里。
 *
 * 修法：勾选期间把「引擎自报的暂停」当噪声吞掉，播放态只由用户意图决定：
 *   · 用户手动暂停（isManualPause，含锁屏 / 遥控暂停）→ 照旧落地，绝不吞；
 *   · 停止 / 播放结束（'stopped' / 'idle'）→ 不吞（那是会话真的结束了，见调用点）；
 *   · 只吞 'paused'，且只在 UI 此刻认为在播（playerState.isPlay）时吞。
 * 真正让声音回来的是 service.ts 混音分支的 play() 与 scheduleMixReclaim 阶梯 ——
 * 本函数只负责不让它们在跑到之前就被翻掉前提。
 * 取消勾选（独占口径）时恒为 false：打断暂停照旧原样落地。
 */
const shouldSuppressSystemPause = () => {
  if (Platform.OS != 'ios') return false
  if (!isPlayWithOthers()) return false
  if (isManualPause()) return false
  if (global.lx.isPlayedStop) return false
  return playerState.isPlay
}

const handleExitApp = async(reason: string) => {
  global.lx.isPlayedStop = false
  // 对齐上游 usePlaybackPersistence 的 beforeunload 兜底：退出前把当前进度落盘。
  // time 按开关取值（关闭「记住播放进度」存 0，下次从头播），与常规保存一致
  if (playerState.playMusicInfo.musicInfo && playerState.playMusicInfo.listId) {
    void savePlayInfo({
      time: settingState.setting['player.isSavePlayTime'] ? playerState.progress.nowPlayTime : 0,
      maxTime: playerState.progress.maxPlayTime,
      listId: playerState.playMusicInfo.listId,
      index: playerState.playInfo.playIndex,
    }).catch(() => {})
  }
  exitApp(reason)
}

export const initUnifiedPlayerController = () => {
  if (isInitialized) return
  initUnifiedPlayerEngine()

  let retryNum = 0
  let prevTimeoutId: string | null = null
  let loadingTimeout: number | null = null
  let delayNextTimeout: number | null = null
  // 【第 255 轮】nativeFlac 起播看门狗：多声道/高采样率 FLAC 可能既不报错也不出声，
  // 界面永远「加载中」。超过 12s 还没 playing，就用同链接改走 AVPlayer。
  let nativeStartWatchdog: number | null = null

  const clearNativeStartWatchdog = () => {
    if (!nativeStartWatchdog) return
    BackgroundTimer.clearTimeout(nativeStartWatchdog)
    nativeStartWatchdog = null
  }
  const armNativeStartWatchdog = () => {
    if (nativeStartWatchdog) return
    nativeStartWatchdog = BackgroundTimer.setTimeout(() => {
      nativeStartWatchdog = null
      if (global.lx.isPlayedStop || !playerState.musicInfo.id) return
      void retryCurrentUrlWithAvPlayer().then((ok) => {
        if (ok) setStatusText(global.i18n.t('player__loading'))
      }).catch(() => {})
    }, 12_000)
  }


  const clearLoadingTimeout = () => {
    if (!loadingTimeout) return
    BackgroundTimer.clearTimeout(loadingTimeout)
    loadingTimeout = null
  }

  const startLoadingTimeout = () => {
    // 【对齐上游】autoSkipOnError 关闭时不启动加载超时看门狗（URL 失效不自动刷新/
    // 跳歌），完全交由用户手动处理。
    if (!settingState.setting['player.autoSkipOnError']) return
    clearLoadingTimeout()
    loadingTimeout = BackgroundTimer.setTimeout(() => {
      if (prevTimeoutId == playerState.musicInfo.id) {
        prevTimeoutId = null
        void playNext(true)
      } else {
        prevTimeoutId = playerState.musicInfo.id
        if (playerState.playMusicInfo.musicInfo) setMusicUrl(playerState.playMusicInfo.musicInfo, true)
      }
    }, 25000)
  }

  const clearDelayNextTimeout = () => {
    if (!delayNextTimeout) return
    BackgroundTimer.clearTimeout(delayNextTimeout)
    delayNextTimeout = null
  }

  const addDelayNextTimeout = () => {
    clearDelayNextTimeout()
    delayNextTimeout = BackgroundTimer.setTimeout(() => {
      if (global.lx.isPlayedStop) {
        setStatusText('')
        return
      }
      void playNext(true)
    }, 5000)
  }

  const resetRecoveryState = () => {
    retryNum = 0
    prevTimeoutId = null
    clearDelayNextTimeout()
    clearLoadingTimeout()
    clearNativeStartWatchdog()
  }

  const handleControllerError = () => {
    if (!playerState.musicInfo.id) return
    clearLoadingTimeout()
    clearNativeStartWatchdog()
    if (global.lx.isPlayedStop) return
    if (!isEmpty()) void setStop()

    // 【第 254 轮】失败策略重排：① 重新取链 ×2 → ② 音质降一档 → ③ 失败终态。
    // 链接已经取到 = 用户要的音质已被音源确认；一次播放/下载抖动（nativeFlac 下载错误、
    // AVPlayer 瞬时失败）不该立刻降档。旧顺序先降档，用户看到的就是「源返回了 Master，
    // 却马上去请求 24bit」，而源侧自己的降级根本没机会生效。
    if (playerState.playMusicInfo.musicInfo) {
      const currentMusicInfo = playerState.playMusicInfo.musicInfo
      const onlineInfo = 'source' in currentMusicInfo && currentMusicInfo.source != 'local' ? currentMusicInfo : null
      const urlSourceInfo = onlineInfo ? (onlineInfo.meta.toggleMusicInfo ?? onlineInfo) : null
      const lastQuality = urlSourceInfo
        ? (getLastTryQuality(urlSourceInfo.id) ?? getLastTryQuality(currentMusicInfo.id))
        : null
      // ① 重新取链：isRefresh 恒穿透缓存重新问源；**从当前达成档**起跑，
      // 不从偏好档重爬（用户设置 master、手动切 atmos 时，否则一刷新又跳回 master）。
      if (retryNum < 2) {
        retryNum++
        setNextStartQuality(currentMusicInfo, lastQuality)
        setMusicUrl(currentMusicInfo, true)
        setStatusText(global.i18n.t('player__refresh_url'))
        return
      }
      // ② 当前档两次仍失败，才按天梯降一档（高音质可能返回无法解码的加密内容，留作兜底）
      if (urlSourceInfo) {
        const nextQuality = getNextTryQuality(settingState.setting['player.playQuality'], urlSourceInfo, lastQuality)
        // nextQuality 为 null（已到 128k 链尾）或与上次达成档相同（无从降级）时直接落到 ③
        if (nextQuality && nextQuality !== lastQuality) {
          if (lastQuality) {
            void removeMusicUrl(urlSourceInfo, lastQuality).catch(() => {})
            if (urlSourceInfo !== currentMusicInfo) void removeMusicUrl(currentMusicInfo as LX.Music.MusicInfo, lastQuality).catch(() => {})
          }
          // 降档 = 新的一档重新计数：否则新档第一次出错就直接跳下一首。
          // 用 startQuality 而非显式 quality：新档若也失败，同一轮里还能继续向下降。
          retryNum = 0
          setNextStartQuality(currentMusicInfo, nextQuality)
          setMusicUrl(currentMusicInfo, true)
          setStatusText(global.i18n.t('player__refresh_url'))
          return
        }
      }
    }

    // ③ 全部失败：标记错误状态，延迟自动跳下一首（本端无 autoSkipOnError 设置项，
    // 保持上游默认开启的自动跳过语义；后台立即跳由 playNext 直达）
    setStatusText(global.i18n.t('player__error'))
    // 【对齐上游 usePlayEvent.handleError 终态】autoSkipOnError 关闭时停留错误状态，
    // 不自动跳下一首
    if (settingState.setting['player.autoSkipOnError']) setTimeout(addDelayNextTimeout)
  }
  onUnifiedPlayerEvent(async(event) => {
    if (
      event.driver == 'trackPlayer' &&
      (
        global.lx.gettingUrlId ||
        (isEmpty(global.lx.playerTrackId) && /\/\/default\/\/restorePlay$/.test(global.lx.playerTrackId))
      )
    ) return
    switch (event.type) {
      case 'state':
        switch (event.state) {
          case 'loading':
            // 【第 133 轮】启动恢复（未点播放）不显示加载文案；点播放后照常。
            if (global.lx.hasPlayIntent) setStatusText(global.i18n.t('player__loading'))
            if (!global.lx.isPlayedStop && playerState.musicInfo.id) startLoadingTimeout()
            if (!global.lx.isPlayedStop && playerState.musicInfo.id) {
              // 【第 256 轮】新一轮装载开始：作废上一轮错误排下的「5s 自动跳歌」，
              // 否则手动切档/重取已拿到链接后，旧定时器仍会把这首歌恶意跳过。
              clearDelayNextTimeout()
              // nativeFlac 可能既不报错也不出声（多声道/高采样率）：12s 未 playing 就换 AVPlayer
              if (event.driver == 'nativeFlac') armNativeStartWatchdog()
            }
            global.app_event.playerLoadstart()
            break
          case 'buffering':
            // 【第 117 轮】「缓存中」文案如实显示，不受 seek 宽限影响：宽限只用来拦住
            // 「把播放态翻成暂停」这一个副作用（第 105 轮现场）。连文案一起吞掉，用户
            // 看到的就是「缓存中不显示 + 画面像卡死」。
            // 【第 133 轮】启动恢复阶段引擎也会发 buffering，此时用户还没点播放，
            // 不显示「缓存中」；发起过播放后照常显示。
            if (global.lx.hasPlayIntent) {
              setStatusText(global.i18n.t('player__caching'))
            }
            // 【第 105 轮】seek 引起的补货**不翻播放态**：倒退拖动（甚至拖到 0:00）必然让
            // 引擎重新补货并发一条 buffering —— 若照旧翻 UI（暂停）并把进度冻住，就会出现
            // 用户报的「显示缓存中、声音还在放、进度条随便拖都不生效、暂停键没反应」。
            // 真正的断流不受影响：那时环里没数据，本来就是无声的，也不需要这一条。
            if (isSeekRecently()) break
            // 【第 105 轮】不变量：**buffering 永远不翻播放态**（原来这里会
            // `global.app_event.pause()`）。一次 seek 的补货、一次系统提示音都可能发 buffering，
            // 翻成暂停后 UI 与引擎分叉：进度条时钟停住、按键语义反转（按「暂停」实际发「播放」）、
            // 看起来就是「缓存中 + 声音还在 + 进度条随便拖都不生效 + 暂停键没反应」。
            // 播放态只由引擎的 playing/paused 事件与用户操作决定；真卡死由 loading 看门狗兜。
            if (!global.lx.isPlayedStop && playerState.musicInfo.id) startLoadingTimeout()
            // 【第 60 轮第 2 条】混音态不许这一支翻 UI 的播放态：勾选「与其他应用同时播放」
            // 后别的应用一出声，系统把我们的输出压住 / 抽走 IO，引擎的排队帧排空就会自报
            // buffering（AppDelegate.mm 的 scheduleBufferingStateForGeneration）—— 旧写法
            // 无条件 `global.app_event.pause()` ⇒ UI 当场变暂停、进度条冻住。这是用户第 60 轮
            // 「勾选后，播放其他应用音频，目前会自动暂停」的残余路径（第 59 轮只拦下了
            // 'paused' 这一种状态，见 shouldSuppressSystemPause）。
            // 只吞这一句：状态文案「缓存中...」（第 33 轮第 5 条）与 playerWaiting 照旧 ——
            // 真·缓冲耗尽的提示不受影响，缺的只是「把播放态翻成暂停」这一个副作用。
            // 【第 111 轮】真实断流才翻暂停（与上面「seek 补货直接忽略」组合）：
            // seek 引起的补货不翻 UI（那条会卡死，第 105 轮现场）；真正的缓冲耗尽则把按钮
            // 收成暂停、等补满再继续 —— 用户原话「缓存中……播放按钮未暂停等待缓存完再播放」。
            if (!shouldSuppressSystemPause()) global.app_event.pause()
            global.app_event.playerWaiting()
            break
          case 'playing':
            clearLoadingTimeout()
            clearNativeStartWatchdog()
            // 【第 256 轮】已经出声 = 这条链接可用：作废任何在途的自动跳歌
            clearDelayNextTimeout()
            setStatusText('')
            if (event.driver == 'nativeFlac') {
              global.lx.playerTrackId = getNativeFlacTrackId()
              // 【第 188 轮】nativeFlac 的 playing 是「出声即发」：先确认已真正在播，
              // 随后的元数据发布才允许带正速率/引擎快照，锁屏时钟不会在缓冲期先跑。
              setPlaybackConfirmed(true)
              // 每次 playing 都恢复音量；高码率音质的“seek 冻结静音”由进度模块的 catchUp
              // 轮询持续维持，不再依赖全局静音标志，避免标志泄漏到其它音质导致“没声音”。
              // 【第 39 轮第 4 条】改走 applyVolumeOnPlayStart：有渐入预约（setPlay 刚按下播放）
              // 时从 0 斜坡升到用户设定音量，没有时与原来那句 setNativeFlacVolume 完全等价 ——
              // 它同时是「别的恢复路径没走 setPlay」时的兜底（音量绝不会停在渐出后的 0）。
              void applyVolumeOnPlayStart()
              void setNativeFlacRate(settingState.setting['player.playbackRate'])
              void getPositionStamped().then(async(stamped) => playNowPlaying({ elapsedTime: stamped.position, ...elapsedSnapshotFields(stamped), playbackRate: settingState.setting['player.playbackRate'] }).catch(() => {}))
            } else if (Platform.OS == 'ios') {
              // 【第 39 轮第 4 条】同上：带渐入预约时走斜坡，否则等价于原来的 setVolume（AVPlayer 路径）
              void applyVolumeOnPlayStart()
            }
            if (Platform.OS == 'ios' && playerState.musicInfo.id) {
              // Refresh duration/elapsed metadata after playback actually starts so the
              // iOS lockscreen can render an active progress bar.
              void updateMetaData(playerState.musicInfo, true, playerState.lastLyric, true)
            }
            global.app_event.playerPlaying()
            global.app_event.play()
            startPreload()
            break
          case 'paused':
            // 【第 59 轮第 2 条】混音态吞掉引擎自报的暂停（见 shouldSuppressSystemPause）；
            // 只吞这一种状态 —— 'stopped' / 'idle'（会话真的结束）不在此列，照旧落地。
            if (shouldSuppressSystemPause()) break
          case 'stopped':
          case 'idle':
            clearLoadingTimeout()
            clearNativeStartWatchdog()
            if (event.driver == 'nativeFlac' && event.state != 'paused') global.lx.playerTrackId = ''
            global.app_event.playerPause()
            // 【第 278 轮】暂停发布用界面已冻结的显示值（按下即停），不再拿引擎实时位置：
            // 渐出期间引擎多走了 fadeOut 时长，拿它会与界面/锁屏冻结值差 2~3s → 进度条跳格
            if (event.driver == 'nativeFlac') void pauseNowPlaying({ elapsedTime: playerState.progress.nowPlayTime, playbackRate: 0 }).catch(() => {})
            global.app_event.pause()
            break
        }
        if (global.lx.isPlayedStop) void handleExitApp('Timeout Exit')
        break
      case 'error':
        stopPreload()
        clearNativeStartWatchdog()
        // 【第 255 轮】nativeFlac 运行时失败先用**同一条链接**改走 AVPlayer：
        // 多声道（Atmos 5.1）、192kHz/24bit 母带、流下载中断都可能让原生解码器报错，
        // 这不是「音质不支持」，不该直接降档。每条链接只兜底一次，失败仍走原降级链。
        if (event.driver == 'nativeFlac' && await retryCurrentUrlWithAvPlayer()) {
          setStatusText(global.i18n.t('player__loading'))
          break
        }
        global.app_event.error()
        global.app_event.playerError()
        handleControllerError()
        break
      case 'trackChanged':
        global.lx.playerTrackId = event.trackId
        if (event.info?.track == null) return
        if (global.lx.isPlayedStop) return handleExitApp('Timeout Exit')
        if (Platform.OS == 'ios' && event.driver == 'trackPlayer') {
          // 【第 39 轮第 4 条】同 'playing' 分支：换曲时也要服渐入预约（从 0 升上来），
          // 没有预约时就是原来那句 setVolume。
          void applyVolumeOnPlayStart()
        }
        if (Platform.OS != 'ios' && event.driver == 'trackPlayer' && isEmpty()) {
          stopPreload()
          await TrackPlayer.pause()
          global.app_event.playerPause()
          global.app_event.pause()
          global.app_event.playerEnded()
          global.app_event.playerEmptied()
          clearDelayNextTimeout()
          clearLoadingTimeout()
        }
        break
      case 'ended': {
        // 【第 119 轮】过期 ended 门控：上一首引擎迟到/排队的 ended 不能算到刚切过来的新歌
        // 头上（现场：拖到末尾一次连跳两首）。引擎当前装载的曲目不是这一首 ⇒ 整单忽略。
        const engineMusic = playerState.playMusicInfo.musicInfo
        if (Platform.OS == 'ios' && event.driver == 'nativeFlac' && engineMusic != null && !isEngineOnMusic(engineMusic)) break
        // 【第 95 轮】seek 抑制必须在分发之前（否则 UI 先收成「播放完毕 + 暂停」）。
        // 【第 117 轮】拖到末尾 = 用户就是要下一首：落点本身就在末尾时，ended 一律放行；
        // 只有「seek 中途的、位置还不在末尾的」ended 才当旧事件忽略。
        const { nowPlayTime, maxPlayTime } = playerState.progress
        const seekedToEnd = maxPlayTime > 0 && nowPlayTime >= maxPlayTime - 1
        if (isSeekRecently() && !seekedToEnd) break
        stopPreload()
        global.lx.playerTrackId = ''
        global.app_event.playerPause()
        global.app_event.pause()
        global.app_event.playerEnded()
        global.app_event.playerEmptied()
        clearDelayNextTimeout()
        clearLoadingTimeout()
        break
      }
    }
  })

  global.app_event.on('musicToggled', () => {
    resetRecoveryState()
    // 【C-11-6】清掉上一首的「上次达成音质」记录：lastTryQualityMap 按歌曲 id 存，
    // 不清会让降级索引跨歌残留（切回某首歌时从旧档位续着降级，而不是重新从偏好档试）
    clearAllLastTryQuality()
    startPreload()
  })
  isInitialized = true
}
