import { updateListMusics } from '@/core/list'
import { playNext } from '@/core/player/player'
import { setMaxplayTime, setNowPlayTime, setUserProgress } from '@/core/player/progress'
import { setPlaybackConfirmed } from '@/core/player/playbackGate'
import { getTimelineDuration } from '@/core/player/timeline'
import { setCurrentTime, getDuration, getPosition, getPositionStamped, getPlaybackEngineState, isEngineOnMusic } from '@/plugins/player/utils'
import { formatPlayTime2 } from '@/utils/common'
import { savePlayInfo } from '@/utils/data'
import { throttle } from '@/utils/tools'
import BackgroundTimer from 'react-native-background-timer'
import playerState from '@/store/player/state'
import settingState from '@/store/setting/state'
import { onScreenStateChange, onPlayerPosition, onPlayerSeeked } from '@/utils/nativeModules/utils'
import { reanchorNowPlayingLyric } from '@/utils/nativeModules/nowPlaying'
import { syncNowPlayingState } from '@/core/player/nowPlaying'
import { AppState } from 'react-native'
// UI 平滑时钟：仅服务于逐字歌词高亮与歌词连续滚动的每帧插值，
// 不参与歌词行同步（行高亮已交由歌词引擎内部 ticker 驱动）。
import { audioClock } from '@/core/player/audioClock'
// 行级高亮对齐上游 usePlayerEvent 事件对：歌词引擎内部 ticker 推进（lrc.play 绝对时间
// 重锚），引擎 playing/buffering 事件驱动重锚/冻结，本模块不再做任何行级同步
// （此前的 rAF 每帧前向推进与轮询行同步随旧轮询架构一并删除）。
import { play as resyncLyricToEngine, handlePlay as anchorLyricToEngineTime, verifyLyricLineSync } from '@/core/lyric'
import { onUnifiedPlayerEvent } from '@/plugins/player/engine'
import { isManualPause } from '@/core/player/manualPause'

import {
  updateScrobbleInfo,
  updateScrobblePlayTime,
  updateScrobbleTotalTime,
} from '@/core/player/scrobble'

// 对齐上游 usePlaybackPersistence 的保存语义：始终持久化播放位置，
// time 按开关取值——「记住播放进度」开启存真实进度，关闭存 0（下次从头播）。
// 旧实现开关关闭时完全不保存，残留上次开启时的旧进度，重开后恢复到过期位置。
// 【第 90 轮】最近一次 seek 意图的**模块级**时刻：用户拖进度条（播放详情页 / 锁屏 / 灵动岛）
// 都会打点，`playerEnded → playNext` 在这个窗口内**不切歌** —— 把滑块拖到末尾不该被当成
// 「这首歌唱完了」。窗口取 1.5s：正常播完不会离一次 seek 这么近（拖动松手到引擎走到末尾至少
// 也要几百毫秒，而且真播完整首的位置是引擎自己报的 ended，不经过这里打点）。
const SEEK_END_SUPPRESS_MS = 1500
let seekIntentAtMs = 0
export const markSeekIntent = () => { seekIntentAtMs = Date.now() }
export const isSeekRecently = () => seekIntentAtMs > 0 && Date.now() - seekIntentAtMs < SEEK_END_SUPPRESS_MS

/** 【第 86 轮第 1 条】立即落盘（不节流）。供「暂停 / 停止 / App 退到后台」这三个**边沿**调用 ——
 *  用户的场景（暂停后退出、播放中关掉软件）正好卡在 2s 节流窗口内，只靠节流会丢最后那一段。 */
const savePlayInfoNow = (liveTimeSeconds?: number) => {
  // 【第 96 轮第 3 条】落盘只认**稳态位置**：距上一次 seek 不满 1.5s 时一律不写 —— 用户拖到
  // 末尾后马上退出，写下去的就是「最后一秒」，下次进来进度条就停在最后一秒（用户报的现场）。
  // 稳态下（正常播放）位置才是可信的；短窗口内不写，最坏丢 1.5s 的进度。
  if (liveTimeSeconds == null && isSeekRecently()) return
  // 【第 88 轮第 2 条】支持传入**引擎实时位置**：退后台那一刻 store 里的进度可能刚被切歌
  // 重置成 0（用户报的「强杀后进度是 0 或不是退出前的」），而引擎手上的位置才是真相。
  // 【第 311 轮】落盘统一按**秒**：SavedPlayInfo.time 全链路（启动恢复 / 原生进度比对 /
  // 进度条）都按秒读；旧代码这里 liveTimeSeconds * 1000 把毫秒写了进去 → 恢复时被当成秒 =
  // 位置冲过结尾（进度条满格 / 立刻「播放完毕」跳下一首 / 进度条与声音错位）。
  const time = liveTimeSeconds != null
    ? liveTimeSeconds
    : playerState.progress.nowPlayTime
  void savePlayInfo({
    time: settingState.setting['player.isSavePlayTime'] ? time : 0,
    maxTime: playerState.progress.maxPlayTime,
    listId: playerState.playMusicInfo.listId!,
    index: playerState.playInfo.playIndex,
  })
}

// 播放中的周期性落盘（2s 节流）：唯一调用点是前台 1s 校准 tick（后台由退后台边沿立即落盘），
// 用普通 JS 定时器，避免 BackgroundTimer 每次触发申请后台任务断言
const delaySavePlayInfo = throttle(savePlayInfoNow, 2000)

/**
 * 【第 179 轮】位置快照的「过时」门槛。
 *
 * getPositionStamped 的 position 是**查询发出那一刻**的引擎位置。起播 / 切歌时 JS 线程
 * 被歌词解析、首屏渲染占满，Promise 可能几百 ms 后才 resolve —— 直接把这份旧位置发布
 * 出去，就会把已经走到 0:05 的进度条写回 0:02，下一拍 4Hz 又跳回 0:05（用户报的
 * 「0-5 → 5-2 → 2-5」）。超过门槛的慢校准整拍放弃：1s 后下一拍重新取，期间快路径
 * （原生 4Hz，事件本身有序）继续驱动 UI。正常桥接往返远低于该值，不受影响。 */
const POSITION_SNAPSHOT_STALE_MS = 700

export default () => {
  // const updateMusicInfo = useCommit('list', 'updateMusicInfo')

  // 普通 JS 定时器句柄（ReturnType 兼顾 RN/Node 的 number 与 Timeout 两种类型）
  let updateTimeout: ReturnType<typeof setInterval> | null = null

  let isScreenOn = true

  // 进度条拖动期间暂停 1s 慢校准轮询：每次 tick 都有 getPositionStamped/getPlaybackEngineState
  // 两次原生桥往返 + setNowPlayTime → playProgressChanged 连锁的 PlayInfo 子树 React
  // 重渲染（4 次/秒）+ playHistory/playStatus/preloadNextMusic 监听器执行。拖动的
  // 手势事件同样走 JS 线程，这些负载会把 move 事件挤到排队（表现为拖动不跟手），
  // 拖动期间整体跳过，JS 帧全部让给手势。播放继续走 audioClock 锚点外推，位置无感知
  // 停顿；拖动结束的 setProgress 会统一重锚，无状态残留。
  let isProgressDragging = false

  // 【第 266 轮】进度显示时钟：详情页时间/进度条只按这一条单锚点外推发布（250ms 一拍），
  // 不再让 4Hz 原生离散事件与 1s 引擎快照直接抢写 store（相位差会让时间文字 +1/-2 地跳）。
  // 锚点只前移不后退；用户 seek / 切歌 / 恢复等离散改值才直接重设（tick 也会检测 store 跳变）。
  let displayAnchorSec = 0
  let displayAnchorAtMs = 0
  let displayRate = 1
  let displayPlaying = false
  let displayHold = false
  let displayTimer: ReturnType<typeof setInterval> | null = null
  let lastPublishedSec = -1
  let lastPublishAtMs = 0
  const DISPLAY_TICK_MS = 250
  // 【第 282 轮】切歌（handleSetPlayInfo）复用 handlePause 时不把冻结值写回 store：那一刻
  // store 已由 setProgress(0, 0) 清零或按同曲重载保留，写旧歌冻结值会顶坏新歌进度。
  let skipPauseFreezePublish = false

  const getDisplayTime = () => {
    if (displayHold || !displayPlaying) return displayAnchorSec
    const elapsed = Math.max(0, (performance.now() - displayAnchorAtMs) / 1000)
    return displayAnchorSec + elapsed * displayRate
  }
  const anchorDisplay = (sec: number, playing: boolean, hold = false) => {
    displayAnchorSec = Number.isFinite(sec) && sec > 0 ? sec : 0
    displayAnchorAtMs = performance.now()
    displayPlaying = playing
    displayHold = hold
  }
  const publishDisplay = (sec: number) => {
    // 与 store 的时长钳制同口径记账，避免歌曲末尾被误判成「外部改了进度」
    const maxTime = playerState.progress.maxPlayTime
    const effective = maxTime > 0 && sec > maxTime ? maxTime : sec
    lastPublishedSec = effective
    lastPublishAtMs = Date.now()
    setNowPlayTime(effective)
  }
  /**
   * 把一路位置输入校准进显示时钟，返回应发布的显示值。
   * 【第 272 轮】显示时钟 = 锚点 + 单调墙钟外推：±1s 内的差异（引擎读数滞后、桥接延迟）
   * 一律不重锚（旧 0.12s 前跳 / -0.35s 冻结就是「时间不按秒走、跳格」的根因）；
   * 只有真实偏差 >1s 才重锚。maxForward：单次最多向前吞掉的秒数。
   */
  const DISPLAY_SNAP_SEC = 1.0
  const reconcileDisplay = (position: number, rate?: number, maxForward = 0.75): number => {
    if (!Number.isFinite(position) || position <= 0) return getDisplayTime()
    const r = rate && rate > 0 ? rate : settingState.setting['player.playbackRate']
    const projected = getDisplayTime()
    if (displayHold) {
      // 缓冲冻结期：等引擎真值追上冻结值再继续（不回头、与缓冲前对齐）
      if (position < projected - 0.05) return projected
      anchorDisplay(position, true)
      displayRate = r
      return getDisplayTime()
    }
    const diff = position - projected
    if (diff > DISPLAY_SNAP_SEC) {
      anchorDisplay(Math.min(position, projected + maxForward), true)
      displayRate = r
      return getDisplayTime()
    }
    displayRate = r
    return projected
  }
  const clearDisplayTimer = () => {
    if (displayTimer == null) return
    clearInterval(displayTimer)
    displayTimer = null
  }
  const startDisplayTimer = () => {
    if (!isScreenOn) return
    clearDisplayTimer()
    displayTimer = setInterval(() => {
      if (AppState.currentState !== 'active' || !playerState.isPlay) return
      const storeSec = playerState.progress.nowPlayTime
      if (lastPublishedSec >= 0 && Math.abs(storeSec - lastPublishedSec) > 0.45) {
        // 外部离散改值（用户 seek / 恢复进度 / 切歌归零）：以 store 为锚点重设
        anchorDisplay(storeSec, true)
        lastPublishedSec = storeSec
        return
      }
      const nowSec = getDisplayTime()
      if (nowSec <= lastPublishedSec + 0.001) return
      publishDisplay(nowSec)
    }, DISPLAY_TICK_MS)
  }

  // 快慢双路径：
  // - 快路径：原生歌词时钟 4Hz 外推位置事件（仅前台播放时发布），免桥接查询直接
  //   驱动进度 UI 与歌词行同步；
  // - 慢路径（2s）：引擎真实位置查询，负责校准（含回传原生重锚）、引擎状态/缓冲
  //   检测、seek 生效窗口、scrobble 与进度持久化。
  // 快路径仅在慢路径确认引擎在播后启用；缓冲 hold / seek 窗口 / 拖动期间冻结。
  let engineConfirmedPlaying = false
  let isBufferingHold = false
  // 【第 187 轮】4Hz 快路径的起播延迟：它发布的是**原生歌词时钟外推值**，而原生时钟在
  // 起播/缓冲期可能已经跑在前面（正速率元数据会解除时钟冻结）。等引擎确认在播后再由
  // 慢校准把原生时钟重锚到真实位置，这个延迟窗口只让 1Hz 的引擎真值驱动 UI ——
  // 用户看到的是 0、1、2… 每秒前进，而不是先跳到 0:05 再冻住等音频追上。
  // 缓冲结束（wasBufferingHold 下降沿）也重新布防一次，覆盖中途缓冲。
  const FAST_PATH_STARTUP_DELAY_MS = 1000
  let fastPathEnabledAt = 0
  // 【第 115 轮】缓冲自动暂停的恢复侦测：controller 对真实断流先发 pause 再发 playerWaiting，
  // UI 收成暂停；引擎续播的 playing 事件一旦丢失（AVPlayer 对无状态变化的恢复不发事件），
  // UI 就永远停在暂停、按键语义反转。等待期保留慢校准，按引擎真相把 UI 拉回播放态。
  const AUTO_PAUSE_RECOVER_MS = 30000
  let autoPausedForBuffering = false
  let autoPauseRecoverUntil = 0

  const isRestoringCurrentMusic = () => {
    const restorePlayInfo = global.lx.restorePlayInfo
    if (!restorePlayInfo) return false
    return restorePlayInfo.listId == playerState.playMusicInfo.listId &&
      restorePlayInfo.index == playerState.playInfo.playIndex
  }

  const getCurrentTime = () => {
    // 后台（音频后台播放时 JS 线程仍存活）跳过全部轮询工作：
    // 位置桥往返、React 渲染、进度条补间重启、存储写入在后台都没有意义，
    // 只会持续占用 JS 线程，返回前台后叠加成明显的触摸延迟。
    // 前台恢复后下一次 tick 会用引擎真实位置重锚时钟，状态无残留。
    if (AppState.currentState !== 'active') return
    let id = playerState.musicInfo.id
    // 带快照时间信息的位置快照：nativeFlac 原生时钟戳 / AVPlayer 年龄估计。
    // 重锚时把歌词时钟锚点回放到快照时刻（reanchorNowPlayingLyric 第三参），
    // 消除「快照位置被钉在现在」造成的灵动岛/控制中心歌词恒定滞后（~100-300ms）
    const calibStartedAt = Date.now()
    void getPositionStamped().then(async stamped => {
      const position = stamped.position
      if (!position || id != playerState.musicInfo.id) return
      // 【第 179 轮】过时快照不发布（见 POSITION_SNAPSHOT_STALE_MS 的说明）。
      if (Date.now() - calibStartedAt > POSITION_SNAPSHOT_STALE_MS) return
      // 【第 119 轮】引擎身份门控：切歌后新歌的 URL 还没装载时，位置桥读到的仍是上一首的
      // 引擎 —— 把它的末尾位置发布进新歌进度条，就是「跳到下一首的最后一秒」；那个假位置
      // 又会让 ended 被误判成「用户拖到了末尾」再跳一首。不是本曲的引擎一律不采信。
      const engineMusic = playerState.playMusicInfo.musicInfo
      if (engineMusic != null && !isEngineOnMusic(engineMusic)) return

      // seek 生效窗口内：引擎可能仍回报 seek 前的旧位置（seek 异步生效）。
      // 此时绝不能把旧位置发布进 UI 状态（setNowPlayTime → playProgressChanged
      // → 进度条/时间标签/歌词监听器）——否则进度条先跳回旧位置、窗口结束后再
      // 跳回落点，表现为快进/快退后进度条抽帧。只拦截 UI 发布；歌词时钟不干涉，
      // 继续跟随正在出声的旧音频（对齐上游：seek 不碰歌词，等引擎出声才重锚）。
      if (seekTargetPosition != null && Date.now() < seekHoldUntil) {
        if (Math.abs(position - seekTargetPosition) >= 1.5) return
        seekTargetPosition = null
        seekHoldUntil = 0
      }

      // 【第 187 轮】位置发布移到「引擎状态确认非缓冲」之后（见下）。这里的 position
      // 在起播/缓冲期可能是 seek 目标或原生外推超前值，先写进 UI 就是 0:05 → 0:02 的根源。

      // 先检查引擎状态：buffering 期间音频没有真正渲染，getPosition() 返回的是
      // seek 目标而非实际播放位置。此时冻结 audioClock（scrollToActiveContinuous
      // 与逐字插值不会外推超前）；行级歌词由 app_event.pause（controller 对
      // buffering 状态发出，≈上游 waiting→pause）冻结。恢复出声后由引擎 playing
      // 事件（syncFromEngine）用带戳绝对位置统一重锚。
      const engineState = await getPlaybackEngineState()
      const isBuffering = engineState === 'buffering' || engineState === 'loading'
      const wasBufferingHold = isBufferingHold
      isBufferingHold = isBuffering
      engineConfirmedPlaying = !isBuffering && engineState === 'playing' && !!playerState.isPlay
      setPlaybackConfirmed(engineConfirmedPlaying)
      if (engineConfirmedPlaying && fastPathEnabledAt === 0) {
        fastPathEnabledAt = Date.now() + FAST_PATH_STARTUP_DELAY_MS
      }

      if (!playerState.isPlay) {
        // 【第 115 轮】缓冲自动暂停的自动恢复：引擎已恢复出声但 playing 事件丢失时，
        // 由这一拍把 UI 拉回播放态（等价于引擎事件本该做的事），不再永久分叉。
        if (autoPausedForBuffering) {
          if (engineState === 'playing' && !isManualPause() && !global.lx.isPlayedStop) {
            autoPausedForBuffering = false
            global.app_event.play()
          } else if (Date.now() > autoPauseRecoverUntil) {
            autoPausedForBuffering = false
            clearUpdateTimeout()
          }
        }
        return
      }

      // 【缓冲结束下降沿】上一拍还在缓冲、本拍引擎已确认在播：这是「落点/卡点恢复
      // 出声」的确定性观测点（纯轮询得出，不依赖任何引擎事件，也不依赖 syncFromEngine
      // 的重试链是否已在缓冲期耗尽）。强制补一次引擎位置重锚（含行级 ticker 重启、
      // 时钟/原生基线重设），与 playing 事件重锚互为冗余——两条同时丢时行级 ticker
      // 才会冻在旧行，这里把「三条门控同时落空」的窗口封死。缓冲中的 tick 走不到
      // 这里（下面 isBuffering 分支直接 return），本边沿每个缓冲期只触发一次；本拍的
      // 慢校准锚定/探针照常执行（同拍重复重锚无害，最多多一次桥接往返）。
      if (wasBufferingHold && engineConfirmedPlaying) {
        // 缓冲结束：原生时钟可能又在缓冲期外推超前，重新等一次重锚完成再放开 4Hz。
        fastPathEnabledAt = Date.now() + FAST_PATH_STARTUP_DELAY_MS
        syncFromEngine(playerState.musicInfo.id)
      }

      if (isBuffering) {
        // 解码器还在 buffering（音频没有真正出声）：冻结时钟，不外推。
        // 时钟已有锚点（播放中/暂停中）→ 自冻结在当前位置：nativeFlac 缓冲期
        // getPosition 回报的是 seek 目标而非实际位置，直接 hold(position) 会把歌词
        // 提前拽到目标行（上游 waiting→pause 的语义正是「歌词停在当前行」）；
        // 时钟尚无锚点（恢复进度起播/新歌起播）→ 锚到引擎位置，逐字插值才有基准。
        // 不能用 seek 窗口判定：窗口与缓冲结束可能同拍，清窗后仍需保持自冻结。
        // 恢复出声由引擎 playing 事件（syncFromEngine）统一重锚，此处不再做行同步。
        audioClock.hold((audioClock.hasAnchor ? audioClock.getTime() : position) * 1000)
        anchorDisplay(getDisplayTime(), true, true)
        return
      }

      // 【第 187 轮】只有「引擎确认在播且不在缓冲」的这一拍才把位置写进 UI。
      // 【第 266 轮】先经显示时钟校准（只前移不后退），不再直接把引擎快照写进 store。
      const displaySec = reconcileDisplay(position, undefined, Infinity)
      publishDisplay(displaySec)
      audioClock.setAnchor(position * 1000, settingState.setting['player.playbackRate'], playerState.isPlay)
      // 【第 272 轮】不在这里每秒重锚原生歌词/锁屏时钟：原生时钟与显示时钟同为线性墙钟外推，
      // 每秒用桥接前的值重锚会把它往回拨一个桥延迟（锁屏进度每拍回跳）；离散事件
      //（play/seek/缓冲恢复）由 syncFromEngine 重锚，元数据发布自带带戳快照重锚。

      // 行级自愈探针（慢校准层，≤1s 收敛）：上游行级重锚的最终保证是 HTMLMediaElement
      // 「seek 完成后必发 playing」的引擎级契约，我们的引擎没有——AVPlayer 对无状态
      // 变化的 seek 不发事件、任一引擎的 playing 事件都可能被 syncFromEngine 的状态
      // 查询守卫丢弃（快照恰逢微卡顿 re-buffering）。事件驱动重锚全部落空时行级
      // ticker 会永久冻在旧行而音频照常出声（真机实锤的「快进/快退后一直不同步」）。
      // 此处引擎已确认 playing 且不在 seek 窗口/缓冲/拖动，position 即引擎真相：
      // 「应有行 ≠ 当前行」只可能是事件丢失，立即以引擎时间重锚（正常播放时恒一致，
      // 零开销二分比对；seek 窗口内不会走到这里）。
      verifyLyricLineSync(position * 1000)

      updateScrobblePlayTime(position)

      // 缓冲恢复出声（长距离 seek 超过 300ms 快路径窗口、网络卡顿后）：缓冲期间
      // 控制中心进度基线外推已偏且无人重设——nativeFlac 路径无原生 seek 事件、
      // 快路径贴「playing 才重锚」语义在 buffering 时跳过了发布。恢复瞬间补一次
      // 带戳基线发布兜底（nativeFlac 走 getPositionStamped 原生戳精确回放；
      // AVPlayer 路径原生事件已重设基线，此处重复发布被推进吸收，无害）。
      if (wasBufferingHold) void syncNowPlayingState('play')

      // 对齐上游：保存不前置开关条件（开关只决定存真实进度还是 0），
      // 否则关闭开关后残留上次开启时的旧进度，重开开关会恢复到过期位置
      if (!playerState.playMusicInfo.isTempPlay) {
        delaySavePlayInfo()
      }
    })
  }
  const getMaxTime = async() => {
    const duration = await getDuration()
    const timelineDuration = getTimelineDuration(playerState.playMusicInfo.musicInfo, duration)
    setMaxplayTime(timelineDuration)
    updateScrobbleTotalTime(timelineDuration)

    if (playerState.playMusicInfo.musicInfo && 'source' in playerState.playMusicInfo.musicInfo && !playerState.playMusicInfo.musicInfo.interval) {
      // console.log(formatPlayTime2(playProgress.maxPlayTime))

      if (playerState.playMusicInfo.listId) {
        void updateListMusics([{
          id: playerState.playMusicInfo.listId,
          musicInfo: {
            ...playerState.playMusicInfo.musicInfo,
            interval: formatPlayTime2(playerState.progress.maxPlayTime),
          },
        }])
      }
    }
  }

  const clearUpdateTimeout = () => {
    clearDisplayTimer()
    if (updateTimeout == null) return
    clearInterval(updateTimeout)
    updateTimeout = null
  }
  const startUpdateTimeout = () => {
    if (!isScreenOn) return
    clearUpdateTimeout()
    startDisplayTimer()
    // 慢速校准 tick（1s）：引擎真实位置重锚（快路径由原生 4Hz 位置事件驱动）+
    // 引擎状态/缓冲检测 + seek 生效窗口确认 + scrobble/播放记录/进度持久化。
    // 周期即控制中心歌词外推的最大漂移窗口，过大会表现为"同步一句停一会"
    //
    // 【耗电】必须用普通 setInterval（JS 定时器），**不能用 BackgroundTimer**：
    // react-native-background-timer 的原生 setTimeout 每次触发都会调
    // `beginBackgroundTaskWithName:` 申请一个后台任务断言（每秒一次），并把 App
    // 标记为「可运行」不让系统挂起——这是可观的后台耗电源，且它对本 tick 毫无意义：
    // tick body 第一步就是 `AppState !== 'active' → return`（后台不做任何工作），
    // 后台真正需要的歌词/进度刷新已由原生 GCD 时钟（LXNowPlayingLyricStep）承担，
    // 不依赖 JS 定时器。普通 setInterval 在后台被系统冻结（无唤醒、无断言），
    // 回前台后 handleScreenStateChanged/syncFromEngine 会重锚，状态无残留。
    // 若将来让本 tick 承担后台工作，必须换回并在原生侧评估断言成本。
    updateTimeout = setInterval(() => {
      // 【第 107 轮】落点闩锁兜底自愈：用户拖过之后，若落点在 3s 内都没落地
      //（引擎没确认 / 被覆盖掉的旧意图残留），强制清闩锁并让下一次 tick 按引擎真相重锚。
      // 现场：多次点击跳转后「声音在放、进度条与暂停都控制不了、播完也不跳下一首」。
      if (seekTargetPosition != null && Date.now() - lastSeekIntentAt > 3000) {
        seekTargetPosition = null
        seekHoldUntil = 0
        isBufferingHold = false
      }
      if (isProgressDragging) return
      getCurrentTime()
    }, 1000)
    getCurrentTime()
  }

  // 对齐上游 usePlayerEvent 事件对的时钟侧（onPlaying → lrc.play(currentTime)）：
  // 引擎 playing 事件到达时，用引擎【带戳绝对位置】一次性完成
  //   时钟锚定（audioClock.setAnchor）→ 行级歌词重锚（handlePlay，重启 ticker）
  //   → 进度 UI 发布 → 原生歌词/位置时钟带戳回放 → 控制中心进度基线发布
  //   → seek 窗口解除（引擎已在新位置，旧位置拦截失去意义）
  // 行级冻结由 app_event.pause（controller 对 buffering/paused 都发出 ≈ 上游
  // waiting→pause）完成。seek 落点确认 / 缓冲恢复 / 暂停恢复由此统一为
  // 「引擎事件即真相」，同步延迟从「≤1s 轮询 + 300ms 快路径」压到原生事件
  // 传播延迟（~10-50ms）——这正是旧架构下快进/快退后歌词跟音频不同步的根源。
  // 行级重锚必须在这里做而不只靠 app_event.play：HTMLMediaElement 保证 seek 完成
  // 后必发 playing（上游歌词靠它跟上本地 seek），而我们的引擎对「不引起状态变化
  // 的 seek」（AVPlayer 本地文件）不发任何事件——syncFromEngine 就是这个保证的
  // 等价物（scheduleFastResync 在 seek 后 ~300ms 调用兜底）。
  // playing 信号重试链（「事件永不丢失」消费侧等价物，见 syncFromEngine 内注释）
  let syncRetryTimer: number | null = null
  const clearSyncRetry = () => {
    if (syncRetryTimer == null) return
    BackgroundTimer.clearTimeout(syncRetryTimer)
    syncRetryTimer = null
  }
  const syncFromEngine = (musicId: string, genAtCall = seekGen, attempt = 0) => {
    const calibStartedAt = Date.now()
    void getPositionStamped().then(async(stamped) => {
      if (!playerState.isPlay || playerState.musicInfo.id != musicId) return
      // 代际守卫：调用后用户又发起了新 seek——这份快照描述的是旧落点，
      // 丢弃，新 seek 的窗口/快路径会接管。
      if (genAtCall != seekGen) return
      // 事件过期守卫：state 事件与位置快照之间引擎可能又进入 buffering（seek 后
      // 重新解码），此刻快照位置不是真实出声位置，丢弃——但不再静默丢弃：
      // 200ms 后重试同一信号（fresh 代际/切歌/暂停守卫天然中止，重试有界），
      // 耗尽后仍有 4Hz 快路径与 1s 慢校准自愈探针兜底。上游的对应保证是
      // HTMLMediaElement 的事件永不丢失；这是把丢失语义改写成「延迟而非丢失」。
      const engineState = await getPlaybackEngineState()
      if (!playerState.isPlay || playerState.musicInfo.id != musicId) return
      if (genAtCall != seekGen) return
      if (engineState !== 'playing') {
        // 重试预算按场景取值：seek 意图仍在新鲜期（15s）内时放宽到 ≈10s（200ms ×
        // 50 次）——nativeFlac 流式 seek 缓冲 5~8s 是常态，原固定 6 次（1.2s）会在
        // 出声前耗尽、把「出声即重锚」静默丢给后面的兜底网；10s 与看门狗宽限常量
        // 同源（为同一现象设定）。非 seek 的普通状态抖动维持原 6 次预算；每次重试
        // 前仍会复查 fresh 代际/切歌/暂停守卫，重试有界。
        const retryBudget = Date.now() - lastSeekIntentAt < 15000 ? 50 : 6
        if (attempt < retryBudget) {
          clearSyncRetry()
          syncRetryTimer = BackgroundTimer.setTimeout(() => {
            syncRetryTimer = null
            syncFromEngine(musicId, genAtCall, attempt + 1)
          }, 200)
        }
        return
      }
      seekTargetPosition = null
      seekHoldUntil = 0
      engineConfirmedPlaying = true
      isBufferingHold = false
      setPlaybackConfirmed(true)
      // 新曲首次确认在播：快路径先让位给 1Hz 引擎真值，等原生时钟重锚完成。
      if (fastPathEnabledAt === 0) fastPathEnabledAt = Date.now() + FAST_PATH_STARTUP_DELAY_MS
      // 【第 179 轮】过时快照只用来做「引擎已确认在播」的判定，不再把旧位置写进
      // audioClock / 进度条 / 落盘（否则起播忙时会出现 0:05 → 0:02 的回退）；
      // 位置交给下面的原生重锚（它带 snapshotAt/ageMs，不惧 JS 延迟）与随后的
      // 4Hz 快路径。
      const snapshotStale = Date.now() - calibStartedAt > POSITION_SNAPSHOT_STALE_MS
      const displaySec = reconcileDisplay(stamped.position, undefined, Infinity)
      if (!snapshotStale) {
        audioClock.setAnchor(stamped.position * 1000, settingState.setting['player.playbackRate'], true)
        publishDisplay(displaySec)
        // 【第 87 轮第 1 条】「引擎确认在播」这一拍立即落盘：自动切歌后 store 会被 setProgress(0)
        // 重置，若只靠 2s 节流 + 后台边沿，用户在「下一首播了一段后强杀」时，记录可能还停在
        // 归零那一刻（下次启动就是 0）。这一拍的位置是引擎真相，写下去即「这一首 + 当前位置」。
        savePlayInfoNow()
        anchorLyricToEngineTime(stamped.position * 1000)
      }
      void reanchorNowPlayingLyric(displaySec * 1000, 0, 0)
      void syncNowPlayingState('play')
    })
  }

  // 引擎状态事件订阅（上游 usePlayerEvent 的时钟侧等价物）：
  // - playing → syncFromEngine 即时重锚（覆盖 seek 落点 / 缓冲恢复 / 暂停恢复全部场景）
  // - buffering/loading → 快路径停发 + 时钟冻结在当前位置（行级冻结由 controller 的
  //   app_event.pause → core/lyric.pause 完成，与上游 waiting→pause 同构）
  // - paused/stopped → 快路径停发、缓冲解除（用户暂停经 app_event.pause → handlePause）
  onUnifiedPlayerEvent((event) => {
    if (event.type != 'state') return
    const musicId = playerState.musicInfo.id
    if (!musicId) return
    switch (event.state) {
      case 'playing': {
        // 锚定先行（上游 usePlayerEvent 与 usePlayProgress 是两个独立订阅：playing
        // 既重锚歌词/时钟也做回拉——此前回拉分支 break 跳过锚定，全靠 300ms 快路径兜）。
        syncFromEngine(musicId)
        // 出声回拉（上游 handlePlaying 的音频侧校正）：引擎报告位置=解码器播放头
        // （两引擎皆是），报告位置与 seek 意图（restorePlayTime）的偏差即「歌词与
        // 音频差固定偏移」的直接来源——偏差超过阈值才回拉（落点精确时不做无意义的
        // 二次 seek，nativeFlac 重启解码会再缓冲一轮）；卡住位置（mediaBuffer.playTime）
        // 的恢复同径。回拉后清空记录；看门狗探测 seek 已主动清卡点，不会被回拉撤销。
        // 【切歌守卫】seek 意图/卡点绑定发起时的歌曲：nativeFlac/AVPlayer 切歌可能
        // 不发任何 stop 事件（handleStop 不执行），残留的 restorePlayTime 会让新歌
        // 出声时被回拉到旧歌的 seek 位置 =「详情页 seek 后切歌不从头上播放」。
        // 意图歌曲与当前歌曲不匹配即整体作废。
        if (restorePlayTimeTrack != musicId) {
          restorePlayTime = null
          restorePlayTimeTrack = null
        }
        if (mediaBuffer.playTime != null && mediaBuffer.track != musicId) {
          clearBufferTimeout()
        }
        const resumeTime = restorePlayTime ?? (mediaBuffer.track == musicId ? mediaBuffer.playTime : null)
        clearBufferTimeout()
        restorePlayTime = null
        // 新鲜度守卫：playing 事件丢失时 restorePlayTime 会滞留（探针已自愈行级），
        // 迟到的 playing 若还拿陈旧意图做偏差比较，会把音频拉回早已过去的旧目标——
        // 意图超过 15s 一律作废（正常 seek 的 playing 都在秒级到达）。
        if (resumeTime != null && pullBackCount < 3 && Date.now() - lastSeekIntentAt < 15000) {
          void getPosition().then((position) => {
            if (!playerState.isPlay || playerState.musicInfo.id != musicId) return
            if (Math.abs((position || 0) - resumeTime) <= 0.3) return
            pullBackCount++
            lastSeekIntentAt = Date.now()
            void setCurrentTime(resumeTime).catch(() => {})
          })
        }
        break
      }
      case 'buffering':
      case 'loading': {
        engineConfirmedPlaying = false
        isBufferingHold = true
        setPlaybackConfirmed(false)
        startBuffering()
        // 与慢校准缓冲分支同一冻结策略：有锚点 → 自冻结在当前位置（seek 缓冲期
        // getPosition 回报的是 seek 目标，不可采信）；无锚点（恢复进度起播/新歌
        // 起播首帧即缓冲）→ 取引擎位置为逐字插值基准，与行级 setLyric 的重锚同源。
        // 迟到的引擎位置需复核：playing 可能已先行重锚（hasAnchor）、用户可能已
        // 暂停/切歌——任一变化都丢弃，绝不覆盖新状态。
        if (audioClock.hasAnchor) {
          audioClock.hold(audioClock.getTime() * 1000)
        } else {
          void getPosition().then((position) => {
            if (!isBufferingHold || audioClock.hasAnchor || !playerState.isPlay) return
            if (playerState.musicInfo.id != musicId) return
            audioClock.hold((position || 0) * 1000)
          })
        }
        break
      }
      case 'paused':
      case 'stopped':
        engineConfirmedPlaying = false
        isBufferingHold = false
        setPlaybackConfirmed(false)
        // 真实暂停/停止才清看门狗（上游 handlePause 语义：waiting 引发的 pause
        // 要保留看门狗与重试预算——我们的事件订阅天然区分真实 paused 与 buffering）
        clearBufferTimeout()
        break
    }
  })

  // seek 生效窗口：从发起到引擎在落点恢复播放之间，引擎的 getPosition() 可能仍回报
  // seek 前的旧位置（seek 是异步生效的，普通音质下尤其明显）。窗口内不能用旧位置
  // 刷新 UI 状态（进度条/时间标签），否则「点击歌词行 / 拖动进度条」后进度条先跳回
  // 旧位置、窗口结束后再跳回落点。歌词时钟在窗口内不受干涉：继续跟随正在出声的
  // 旧音频，引擎在落点出声时统一重锚（对齐上游 seek 不碰歌词的语义）。
  // 窗口超时自愈（2s），引擎在落点附近恢复播放时提前结束窗口（见 getCurrentTime
  // 与 syncFromEngine）。seekGen 代际计数：在途的位置快照/状态查询返回后，若期间
  // 用户又发起了新 seek，旧快照直接丢弃，防旧落点覆盖新窗口。
  let seekTargetPosition: number | null = null
  let seekHoldUntil = 0
  let seekGen = 0

  // —— 缓冲看门狗 + 出声回拉（完整移植上游 usePlayProgress 的 restorePlayTime/mediaBuffer）——
  // 上游行为（桌面版 usePlayProgress.ts）：
  //   setProgress：restorePlayTime = seek 目标（意图位置）；
  //   playerWaiting（进入缓冲）：startBuffering——连续缓冲 3s 记录卡住位置，每轮向后
  //     跳 3~6s 探测逃离卡死区间（getBufferRecoveryPosition，绝不跳到结尾），10 次失败
  //     放弃（上游按 autoSkipOnError 设置决定是否跳下一首，本项目无此设置=仅放弃）；
  //   playerPlaying（出声）：resumeTime = restorePlayTime || mediaBuffer.playTime →
  //     setCurrentTime(resumeTime) 把【音频】强制拉回目标位置。
  // 为什么必须校正音频而不是歌词：引擎落点与 seek 意图位置可能存在偏差（高码率大文件
  // 的 range 不精确 / 解码器恢复偏移），此时引擎报告位置≠可听内容位置——歌词/进度/
  // 控制中心若忠实锚到报告位置，全部与可听内容差固定偏移且无规律（真机实测：仅高码率
  // 复现、128k/320k 正常、两套引擎都复现）。上游在每次出声时回拉音频，落点偏差被消除，
  // 后续所有锚定自然正确。restorePlayTime 在出声回拉后清空（回拉引发的后续 playing
  // 不再回拉，天然无循环）。
  let restorePlayTime: number | null = null
  // seek 意图绑定的歌曲：playing 消费时校验，切歌即作废（见 playing 分支的切歌守卫）
  let restorePlayTimeTrack: string | null = null
  // seek 意图时刻（setProgress / 出声回拉 / 看门狗探测都会刷新）：缓冲看门狗的宽限
  // 基准——慢缓冲（高码率 FLAC 单次 seek 缓冲 5~8s 很常见）期间绝不记录卡点/向前
  // 探测，否则探测越过 seek 目标并与出声回拉互相拉锯（回拉引发的新缓冲又被探测，
  // 永不收敛）——「泪海 FLAC 快进快退后始终不同步」的实锤根因
  let lastSeekIntentAt = 0
  // 【第 115 轮】seek 不再加「在飞闩锁 + 排队补发」（对齐参考工程）：每次用户 seek 都直接
  // 下发，AVPlayer / nativeFlac 本身按「最后一次生效」处理。JS 侧串行化会把一次丢失的原生
  // 回调放大成永久吞单 —— 那正是「拖动几次后进度条与暂停一起失灵」的来源。
  // 单次 seek 意图的回拉预算：回拉后的落点若仍偏差（极端引擎/网络），最多再拉 2 次
  // 就接受引擎位置并锚定，防慢缓冲长曲上回拉-探测无限拉锯；每次用户 seek 重置
  let pullBackCount = 0
  const mediaBuffer: { timeout: number | null, playTime: number | null, attempts: number, track: string | null } = {
    timeout: null, playTime: null, attempts: 0, track: null,
  }
  const clearBufferTimeout = () => {
    if (mediaBuffer.timeout != null) BackgroundTimer.clearTimeout(mediaBuffer.timeout)
    mediaBuffer.timeout = null
    mediaBuffer.playTime = null
    mediaBuffer.attempts = 0
    mediaBuffer.track = null
  }
  // 上游 bufferRecovery：探测点=当前位置向前 step（3~6s）且绝不越过结尾（避免制造 ended）
  const getBufferRecoveryPosition = (current: number, duration: number, step: number): number | null => {
    if (!Number.isFinite(current) || current < 0 || !Number.isFinite(duration) || duration <= current || !Number.isFinite(step) || step <= 0) return null
    const remaining = duration - current
    if (remaining < 0.25) return null
    return current + Math.min(step, remaining / 2)
  }
  const startBuffering = () => {
    if (mediaBuffer.timeout != null) return
    const track = playerState.musicInfo.id
    if (!track) return
    mediaBuffer.track = track
    mediaBuffer.timeout = BackgroundTimer.setTimeout(() => {
      mediaBuffer.timeout = null
      if (track != playerState.musicInfo.id || !playerState.isPlay) return
      // seek 意图宽限期（10s）：高码率 FLAC 单次 seek 缓冲可达 5~8s，宽限期内绝不
      // 记录卡点/向前探测——探测会越过用户 seek 目标、并与出声回拉互相拉锯（回拉
      // 引发的新缓冲又被探测，永不收敛）。宽限后仍持续缓冲才按真卡死处理。
      if (Date.now() - lastSeekIntentAt < 10000) {
        startBuffering()
        return
      }
      void getPosition().then((currentTime) => {
        if (track != playerState.musicInfo.id || !playerState.isPlay) return
        mediaBuffer.playTime ??= currentTime
        // 记录卡点=一次新的恢复意图：刷新宽限/回拉的新鲜度基准，出声回拉据此放行
        lastSeekIntentAt = Date.now()
        if (++mediaBuffer.attempts >= 10) {
          clearBufferTimeout()
          // 【对齐上游 usePlayProgress】持续缓冲 10 轮探测全部失败：autoSkipOnError
          // 开启时自动跳下一首（放弃当前歌曲），关闭则停留
          if (settingState.setting['player.autoSkipOnError']) void playNext(true)
          return
        }
        void getDuration().then((duration) => {
          if (track != playerState.musicInfo.id || !playerState.isPlay) return
          const skipTime = getBufferRecoveryPosition(currentTime, duration || playerState.progress.maxPlayTime, 3 + Math.random() * 3)
          // 探测 seek：刷新宽限基准（探测后的新缓冲不再立刻被下一轮探测/回拉干扰），
          // 并清掉卡点记录——探测后的 playing 若还带着卡点，会被出声回拉拉回卡死区，
          // 探测就白做了。探测后若仍卡死，看门狗按新轮次继续（attempts 保留）。
          lastSeekIntentAt = Date.now()
          mediaBuffer.playTime = null
          startBuffering()
          if (skipTime != null) void setCurrentTime(skipTime)
        }).catch(() => { startBuffering() })
      }).catch(() => {})
    }, 3000)
  }

  // seek 落点确认 / 暂停恢复后的快路径兜底：正常情况下引擎 playing 事件已即时重锚
  // （syncFromEngine 订阅），这里 ~300ms 后补一次，覆盖「seek 未引起引擎状态变化
  // 而没有 playing 事件」（AVPlayer 本地文件 seek）与事件丢失的场景。
  const scheduleFastResync = (musicId: string) => {
    BackgroundTimer.setTimeout(() => {
      if (!playerState.isPlay || playerState.musicInfo.id != musicId) return
      syncFromEngine(musicId)
      getCurrentTime()
    }, 300)
  }

  const setProgress = (time: number, maxTime?: number) => {
    if (!playerState.musicInfo.id) return
    // 【第 89 轮·回退】第 87 轮在这里把落点从末尾回收 1 秒，结果「记录的进度」也被钳到
    // 接近结尾（强杀再进来进度条停在最后一秒）—— 用户现场判为更糟。恢复原样：
    // 落点 = 用户拖到哪就是哪；「拖完自动跳歌」改由下面的 seek 抑制窗口处理。
    const musicId = playerState.musicInfo.id
    // 【第 106 轮】每次用户 seek 先把所有 seek 闩锁复位：连续快速拖动会留下「没落地」的
    // `seekTargetPosition` 与缓冲保持，之后 4Hz 快路径、拖动手势、暂停键都可能被它挡死 ——
    // 现场就是「多次点击跳转后，声音在放，但进度条和暂停都控制不了、播完也不跳下一首」。
    // 不变量：**新的用户动作永远不该被旧的闩锁拦住**。
    seekTargetPosition = null
    seekHoldUntil = 0
    isBufferingHold = false
    // 用户 seek 的意图时刻（供「ended 抑制窗口」判定，见 app_event.on('ended') 一侧的说明）
    lastSeekIntentAt = Date.now()
    markSeekIntent()
    // console.log('setProgress', time, maxTime)
    // 出声回拉记录（上游 restorePlayTime）：seek 意图位置，出声时把音频拉回这里。
    // 同时刷新看门狗宽限基准与回拉预算（每次用户 seek 都是新一轮）。
    restorePlayTime = time
    restorePlayTimeTrack = musicId
    lastSeekIntentAt = Date.now()
    pullBackCount = 0
    if (mediaBuffer.timeout != null || mediaBuffer.playTime != null) {
      // 缓冲看门狗进行中又 seek：清旧轮次，以新目标为回拉基准重启看门狗（上游同语义）
      clearBufferTimeout()
      mediaBuffer.playTime = time
      startBuffering()
    }
    // 用户主动 seek：走 store.setProgress（任何方向都允许），不经过开局单调守卫。
    setUserProgress(time)
    // 显示时钟直接锚到用户目标（任何方向都允许，这是用户意图）
    anchorDisplay(time, playerState.isPlay)
    lastPublishedSec = time
    // seek→歌词时序（对齐上游 usePlayProgress.setProgress 的前半段）：发起时只跳进度条、
    // 歌词不动——时钟继续外推当前（旧）位置，歌词跟着正在出声的音频走。上游还有后半段
    // 「显式重锚」：setCurrentTime resolve 后发 app_event.seekLyric(落点)（core/lyric.seek
    // → lrc.play(落点) 重启行级 ticker）——本工程此前漏掉了这一步，只剩引擎事件重锚；
    // nativeFlac 流式 seek 缓冲 5~8s 是常态，缓冲期事件/重试全部落空时行级 ticker 会
    // 长时间冻在旧行（「快进/快退后不同步」的窗口）。seekTargetPosition 窗口保留：
    // 窗口内引擎旧位置不得刷进进度条 UI（防拖动/seek 后进度条抽帧）。
    seekTargetPosition = time
    seekHoldUntil = Date.now() + 2000
    seekGen++
    // 本代 seek 的代际编号：resolve 返回时若已不是最新代（用户又拖了/切了歌），
    // 落点连同窗口/重锚一并作废（对齐模块内「在途快照/状态查询返回后旧代直接丢弃」
    // 的既有约定）。
    const genAtSeek = seekGen

    void setCurrentTime(time).then((targetPosition) => {
      if (!playerState.musicInfo.id) return
      // 【第 53 轮第 1 条】落点回填要确认「还是同一首歌」：本代 seek 期间用户可能已经切歌
      // （setCurrentTime 内部的稳定化轮询要等引擎到达落点，nativeFlac 流式 seek 缓冲
      // 5~8s 是常态）。旧实现只比代际，切歌的清理恰好晚一拍、或在途 resolve 先返回时，
      // 上一首的落点会写进新歌的进度条与落盘进度（新歌一起播就是旧位置）。
      // musicId 是 setProgress 入口捕获的当次歌曲 id。
      if (playerState.musicInfo.id != musicId) return
      if (genAtSeek != seekGen) return
      if (targetPosition > 0) {
        // 【第 189 轮】resolve 只更新 seek 窗口与歌词重锚，**不再回写进度 UI**：
        // UI 在发起时已落到用户目标（line 608），引擎落点若比目标低（nativeFlac
        // range 不精确），回写就是 0:03→0:02；真正的落点由后续位置事件校正。
        seekTargetPosition = targetPosition
        seekHoldUntil = Date.now() + 2000
        // 【seek 完成后的显式重锚，补回上面说的后半段】resolve 时引擎位置已到达落点，
        // 但可能仍在 buffering（nativeFlac seek 后重新解码，此时 getPosition 回报的是
        // 目标、音频尚未出声）——重锚必须条件化：仅当状态查询确认已在新落点出声
        // （playing）才发 seekLyric 重锚行级 ticker（≈上游 resolve 后无条件发
        // app_event.seekLyric；本工程因引擎缓冲特性加这一道条件，避免把歌词提前拽到
        // 未出声的目标行）；仍在缓冲则跳过，交给缓冲结束下降沿 / syncFromEngine
        // 重试链 / 自愈探针兜底，保证不会永久冻在旧行。
        void getPlaybackEngineState().then((engineState) => {
          if (engineState !== 'playing' || !playerState.isPlay) return
          if (playerState.musicInfo.id != musicId || seekGen != genAtSeek) return
          global.app_event.seekLyric(targetPosition)
        })
        // 硬保证对齐（≈上游 seeked）：setCurrentTime 内部的稳定化轮询在【引擎位置
        // 到达落点】之后才 resolve——此刻立即尝试重锚，等价于上游「seeked → playing
        // → lrc.play」里 playing 的即时性，不再等 300ms 快路径/1s 慢校准。
        // syncFromEngine 自带代际/引擎状态守卫与重试链：仍在缓冲则安全丢弃后延迟重试，
        // 与上面的条件锚互为兜底（任一被状态抖动丢弃仍有另一条）。
        syncFromEngine(musicId)
        // 落点确认快路径：~300ms 后兜底重锚（覆盖 resolve 后引擎状态短暂波动被
        // 上面的立即尝试丢弃、或无状态变化引擎的 seek 事件缺失场景）
        scheduleFastResync(musicId)
      }
    }).catch(() => {})

    if (maxTime != null) setMaxplayTime(getTimelineDuration(playerState.playMusicInfo.musicInfo, maxTime))

    // if (!isPlay) audio.play()
  }


  const handlePlay = () => {
    autoPausedForBuffering = false
    void getMaxTime()
    // prevProgressStatus = 'normal'
    // handleSetTaskBarState(playProgress.progress, prevProgressStatus)
    audioClock.setPlaying(true)
    // 显示时钟以 store 当前位置（seek 落点 / 恢复位置 / 队列位置）为锚点开始外推
    anchorDisplay(playerState.progress.nowPlayTime, true)
    lastPublishedSec = playerState.progress.nowPlayTime
    startUpdateTimeout()

    // 行级歌词重锚由 core/lyric 的 app_event.play 订阅完成（ticker 从引擎绝对时间
    // 重新出发）；时钟/原生时钟/基线的即时重锚由引擎状态事件订阅（syncFromEngine）
    // 完成。这里保留 300ms 快路径兜底：覆盖 playing 事件的快照恰逢状态抖动被丢弃、
    // 或引擎无状态变化（无事件）的 seek 场景。
    if (playerState.musicInfo.id) scheduleFastResync(playerState.musicInfo.id)
  }
  const handlePause = () => {
    // prevProgressStatus = 'paused'
    // handleSetTaskBarState(playProgress.progress, prevProgressStatus)
    // clearBufferTimeout()
    // 用户手动暂停 = 终态意图：缓冲自动暂停的恢复侦测必须作废，绝不许把它拉回播放。
    if (isManualPause()) autoPausedForBuffering = false
    audioClock.setPlaying(false)
    // 显示时钟冻结在当前位置（不外推）
    const frozenAt = getDisplayTime()
    anchorDisplay(frozenAt, false)
    // 【第 282 轮】冻结值立刻写回 store：后台 / 锁屏时 250ms 显示表停表，store 里可能还是
    // 进后台前的旧值 —— 锁屏基线 / 落盘 / 进度条若读它，进度条会回退一大截甚至回到开头。
    // 显示时钟按墙钟外推的 frozenAt 才是按下暂停那一刻的准确位置。切歌路径不写（见 handleSetPlayInfo）。
    if (!skipPauseFreezePublish) publishDisplay(frozenAt)
    clearUpdateTimeout()
    clearSyncRetry()
    // 【第 86 轮第 1 条】暂停这一拍**立即落盘**：用户的「暂停后退出软件」正好落在 2s 节流
    // 窗口内，只靠节流会丢掉最后那一段（下次恢复位置偏旧）。注意上游把 buffering 也发成
    // pause —— 那种情况落盘同样无害（位置就是当前外推位置，与界面一致）。
    savePlayInfoNow()
    // 快路径随暂停冻结（engineConfirmedPlaying/isBufferingHold/seek 窗口由引擎状态
    // 事件订阅维护——buffering 也会走到这里（controller 对 buffering 发 app_event.pause，
    // ≈上游 waiting→pause），此处不能清 seek 窗口，否则 seek 中途的缓冲会让引擎旧
    // 位置解除拦截、进度条抽帧回归）
  }
  // 【第 282 轮】渐出跑完、引擎真正停下的位置回填（渐出时长算数）：按下暂停时界面/锁屏先冻结在
  // 那一刻的位置，渐出期间引擎仍在出声并前进；渐出结束后由 utils.setPause 把引擎停下的真实位置
  // 发来，这里把显示时钟 / audioClock / store / 落盘 四处同拍推进 —— 暂停记录的就是当前进度，
  // 恢复播放从这里继续，不再回退到按下暂停那一刻。用户期间拖过进度条则以其 seek 为准。
  const handlePauseSettled = (seconds: number, musicId?: string, pauseStartedAt?: number) => {
    if (playerState.isPlay) return
    if (musicId != null && playerState.musicInfo.id != musicId) return
    if (pauseStartedAt != null && seekIntentAtMs > pauseStartedAt) return
    if (!Number.isFinite(seconds) || seconds <= 0) return
    const maxTime = playerState.progress.maxPlayTime
    const settled = maxTime > 0 && seconds > maxTime ? maxTime : seconds
    audioClock.setAnchor(settled * 1000, settingState.setting['player.playbackRate'], false)
    anchorDisplay(settled, false)
    publishDisplay(settled)
    savePlayInfoNow(settled)
  }

  const handleStop = () => {
    clearUpdateTimeout()
    autoPausedForBuffering = false
    seekTargetPosition = null
    seekHoldUntil = 0
    seekGen++
    clearSyncRetry()
    clearBufferTimeout()
    restorePlayTime = null
    restorePlayTimeTrack = null
    lastSeekIntentAt = 0
    pullBackCount = 0
    // 切歌/停播可能没有任何引擎状态事件（尤其 nativeFlac stop 不走状态机），
    // 快路径门控必须显式复位，否则残留的 engineConfirmedPlaying 会让 4Hz 位置
    // 事件/自愈探针在上首歌曲的原生时钟位置上继续工作。
    engineConfirmedPlaying = false
    audioClock.reset()
    anchorDisplay(0, false)
    lastPublishedSec = 0
    setNowPlayTime(0)
    setMaxplayTime(0)
    isBufferingHold = false
    // prevProgressStatus = 'none'
    // handleSetTaskBarState(playProgress.progress, prevProgressStatus)
  }

  const handleError = () => {
    // if (!restorePlayTime) restorePlayTime = getCurrentTime() // 记录出错的播放时间
    // console.log('handleError')
    // prevProgressStatus = 'error'
    // handleSetTaskBarState(playProgress.progress, prevProgressStatus)
    clearUpdateTimeout()
  }


  // 【第 53 轮第 1 条】切歌即整批作废「位置意图 / seek 窗口 / 快路径门控」。
  //
  // 为什么必须在切歌路径上做：切歌（上一首 / 下一首 / 列表点播 / 自然播完跳下一首 /
  // 单曲循环重播）走的是 handlePlayNext → setPlayMusicInfo → app_event.musicToggled，
  // 它**只发 musicToggled、不发 stop** —— `await setStop()`（plugins/player 的 setStop）
  // 并不触发 app_event.stop，所以 handleStop 里那套位置意图复位在切歌时根本不执行。
  // 残留后果（都是「新歌从旧进度/旧时钟开始」的因）：
  //   · restorePlayTime / restorePlayTimeTrack 还是上一首的 seek 意图 → 新歌 first
  //     playing 事件把 resumeTime 当成自己的意图，setCurrentTime(resumeTime) 把新歌拽回
  //     上一首的位置；同一首歌重播时 `restorePlayTimeTrack == musicId` 这道守卫恒真；
  //   · mediaBuffer.track / playTime 还是上一首的 → 出声回拉的兜底位置同样是旧歌的；
  //   · engineConfirmedPlaying 残留 → 4Hz 位置快路径在上首歌曲的原生时钟位置上继续工作
  //     （handleStop 的注释已自述此因，但切歌不经过 handleStop）；
  //   · seekTargetPosition / seekHoldUntil 窗口残留 → 新歌上报的位置被按旧落点拦截/改写。
  // 复用 handleStop 的同款复位集合，另加 seekGen++（在途的 setCurrentTime resolve、
  // 位置快照、状态查询全部作废，与模块内既有的代际约定一致）。
  // 调用时机：handlePause() 之后（ticker/时钟先停，再清，避免清理期间旧时钟继续外推）。
  const resetTrackPositionIntents = () => {
    seekTargetPosition = null
    seekHoldUntil = 0
    seekGen++
    clearBufferTimeout()
    restorePlayTime = null
    restorePlayTimeTrack = null
    lastSeekIntentAt = 0
    pullBackCount = 0
    engineConfirmedPlaying = false
    isBufferingHold = false
    setPlaybackConfirmed(false)
    fastPathEnabledAt = 0
    autoPausedForBuffering = false
    anchorDisplay(0, false)
    lastPublishedSec = 0
    // 注意：这里**不**动 audioClock / nowPlayTime / maxPlayTime —— 进度条归零由
    // setPlayMusicInfo 的 store 层 setProgress(0, 0) 完成，重复归零只会让 UI 多抖一次。
  }

  const handleSetPlayInfo = () => {
    // 【第 53 轮第 1 条】切歌 = 上一首的位置意图全部过期，先整批作废再做别的
    // （放在 isRestoringCurrentMusic 早退**之前**：早退只保护「恢复曲的保存进度不被 0 覆盖」，
    // 与位置意图无关；放在后面会让启动恢复那条路漏掉清理）。
    skipPauseFreezePublish = true
    handlePause()
    resetTrackPositionIntents()
    skipPauseFreezePublish = false
    updateScrobbleInfo()
    // Skip the startup restore transition so we don't overwrite saved progress with 0.
    if (isRestoringCurrentMusic()) return
    if (!playerState.playMusicInfo.isTempPlay) {
      void savePlayInfo({
        time: playerState.progress.nowPlayTime,
        maxTime: playerState.progress.maxPlayTime,
        listId: playerState.playMusicInfo.listId!,
        index: playerState.playInfo.playIndex,
      })
    }
  }

  // 【第 312 轮】外部进度写入与显示时钟对齐（非播放态）：启动恢复（handleRestorePlay
  // 把「记住的播放进度」写进 store）、停止归零、切歌归零等直接 setProgress/setNowPlayTime
  // 的路径，显示时钟锚点跟着走。否则冷启动显示时钟还锚在 0 —— 占位曲的 trackChanged
  // （Android）/ 引擎 idle·stopped 事件随后发来的 app_event.pause 会走 handlePause 的
  // 「冻结值写回 store」（第 282 轮），用 0 把刚恢复进 store 的进度盖掉：进度条只显示
  // 0:00，要点播放才被引擎位置拉回去。自己发布过的值（lastPublishedSec 一致）不重锚。
  const handleExternalProgressChanged: typeof global.state_event.playProgressChanged = (progress) => {
    if (playerState.isPlay) return
    const now = progress.nowPlayTime
    if (!Number.isFinite(now)) return
    if (lastPublishedSec >= 0 && Math.abs(now - lastPublishedSec) < 0.01) return
    if (Math.abs(now - displayAnchorSec) < 0.01) return
    anchorDisplay(now, false)
    lastPublishedSec = now
  }

  // })

  const handleConfigUpdated: typeof global.state_event.configUpdated = (keys, _settings) => {
    if (keys.includes('player.playbackRate')) startUpdateTimeout()
    // 对齐上游：开关本身持久化于设置存储；这里立即把切换后的位置语义落盘——
    // 关闭「记住播放进度」时马上存 0（下次从头播），开启时存当前真实进度
    if (keys.includes('player.isSavePlayTime') && playerState.musicInfo.id && !playerState.playMusicInfo.isTempPlay) {
      void savePlayInfo({
        time: settingState.setting['player.isSavePlayTime'] ? playerState.progress.nowPlayTime : 0,
        maxTime: playerState.progress.maxPlayTime,
        listId: playerState.playMusicInfo.listId!,
        index: playerState.playInfo.playIndex,
      })
    }
  }

  const handleScreenStateChanged: Parameters<typeof onScreenStateChange>[0] = (state) => {
    isScreenOn = state == 'ON'
    if (isScreenOn) {
      if (playerState.isPlay && playerState.musicInfo.id) {
        startUpdateTimeout()
        // 熄屏期间系统节流定时器：歌词引擎内部 ticker 的锚点已过期，行级高亮与
        // 逐字插值都需要以引擎绝对位置重新出发（≈上游 onVisibilityChange 恢复处理）。
        // syncFromEngine 重锚时钟/原生时钟/基线；resyncLyricToEngine 以引擎时间
        // 重启行级 ticker。
        syncFromEngine(playerState.musicInfo.id)
        resyncLyricToEngine()
      }
    } else {
      clearUpdateTimeout()
      // 对齐上游 beforeunload 兜底：熄屏（对应桌面端失活）瞬间把当前进度
      // 落盘一次——熄屏期间轮询停止无新进度，此后被杀进程也能恢复到熄屏前位置
      if (playerState.musicInfo.id && !playerState.playMusicInfo.isTempPlay) {
        void savePlayInfo({
          time: settingState.setting['player.isSavePlayTime'] ? playerState.progress.nowPlayTime : 0,
          maxTime: playerState.progress.maxPlayTime,
          listId: playerState.playMusicInfo.listId!,
          index: playerState.playInfo.playIndex,
        })
      }
    }
  }

  // 修复在某些设备上屏幕状态改变事件未触发导致的进度条未更新的问题
  AppState.addEventListener('change', (state) => {
    if (state == 'active') {
      if (!isScreenOn) handleScreenStateChanged('ON')
      // 【第 118 轮】后台期间慢校准 tick 已停，回前台立即重起并重锚；
      // 缓冲自动暂停的恢复探测也挂在这条 tick 上，等待中的那次同样要重起。
      if (playerState.musicInfo.id && (playerState.isPlay || autoPausedForBuffering)) {
        startUpdateTimeout()
        syncFromEngine(playerState.musicInfo.id)
      }
    }
    // 【第 86 轮第 1 条】App 退到后台这一拍**立即落盘**：这是「播放中直接关掉软件」之前
    // 唯一还跑得到 JS 的时刻（iOS 的熄屏事件在本工程是 no-op，落盘不能指望那条路）。
    // 只在前台→后台这一个边沿写，回前台不重复写。
    // 【第 88 轮第 2 条】写的是**引擎实时位置**（带戳快照），不是 store 里那个可能刚被切歌
    // 重置成 0 的值 —— 强杀前最后一段进度要靠它记住。
    if (state == 'background') {
      // 【第 118 轮】退后台停 1s 慢校准：tick 第一步就因 AppState 早退，停表省掉后台
      // 每秒一次 JS 定时器唤醒（后台音频常驻、进程不会被系统挂起）。落盘逻辑不变。
      clearUpdateTimeout()
      void getPositionStamped()
        .then(stamped => { savePlayInfoNow(stamped.position) })
        .catch(() => { savePlayInfoNow() })
    }
  })

  // 原生位置事件快路径（4Hz，仅前台播放时由歌词时钟发布）：免桥接查询驱动进度 UI，
  // ≈上游 timeupdate → setNowPlayTime（进度条唯一驱动源）。行级歌词不由它驱动
  // （上游同构：歌词行由引擎内部 ticker 推进）。启用条件：慢路径/事件已确认引擎在播、
  // 非缓冲 hold、非进度拖动、非 seek 生效窗口、App 前台。
  onPlayerPosition((position, rate) => {
    if (AppState.currentState !== 'active') return
    if (!engineConfirmedPlaying || isBufferingHold) return
    if (isProgressDragging) return
    if (!playerState.isPlay || !playerState.musicInfo.id) return
    if (seekTargetPosition != null) {
      if (Date.now() < seekHoldUntil) {
        // 硬保证对齐（≈上游 playing，4Hz 粒度）：位置事件已看到引擎到达落点——
        // 立即清窗并重锚，不等 1s 慢校准。syncFromEngine 自带全套守卫（代际/状态）。
        if (Math.abs(position - seekTargetPosition) < 1.5) {
          seekTargetPosition = null
          seekHoldUntil = 0
          syncFromEngine(playerState.musicInfo.id)
        } else return
      } else {
        seekTargetPosition = null
        seekHoldUntil = 0
      }
    }
    // 位置守卫，与慢路径 getCurrentTime 的 `if (!position || id != musicInfo.id) return` 对齐：
    // position=0（切歌/重载瞬间原生时钟尚未锚定，或外推出 0）不发布——发布出去会把已播时间
    // 瞬间打成 0:00，随后 1s 慢校准再跳回来，观感是进度条无故闪回开头；同时也会把歌词时钟
    // 锚回 0，让歌词整页跳回第一行。
    // 放在 seek 窗口记账**之后**：否则「seek 到 0:00」这条路径上的窗口清理会被一并跳过
    //（上面 else 分支是唯一会清这个窗口的地方；慢路径在同样的守卫下也够不到那里）。
    // 不做 id 快照比对：本回调是同步的，唯一的异步跳转是上面的 syncFromEngine(musicId)，
    // 它自带「id 未变 + 代际未变」两道守卫；在这里再存一份 id 只会得到一个恒真的判断。
    // 位置上限（position ≤ maxPlayTime）也不在这里钳：统一由 setNowPlayTime 收口，
    // 免得三条路径各钳一次、口径还不一致。
    if (!position) return
    // 【第 187 轮】起播/缓冲结束后的 1s 窗口内不采用原生外推值：等慢校准把原生时钟
    // 重锚到引擎真值，避免快路径先把 0:05 写进 UI、音频却还在 0:02。
    if (Date.now() < fastPathEnabledAt) return
    // 【第 266 轮】原生外推值只当显示时钟的校准输入（只前移不后退），发布的是连续显示值
    const rawPosition = position
    position = reconcileDisplay(position, rate || settingState.setting['player.playbackRate'])
    if (Date.now() - lastPublishAtMs >= 200) {
      setNowPlayTime(position)
      lastPublishedSec = position
      lastPublishAtMs = Date.now()
    }
    audioClock.setAnchor(rawPosition * 1000, rate || settingState.setting['player.playbackRate'], true)
    // 行级自愈探针（快路径层，≤250ms 收敛）：守卫条件（确认在播/非缓冲/非拖动/非
    // seek 窗口）已在上方逐条检查，position 为原生歌词时钟外推的引擎位置。覆盖
    // 「playing 事件被丢弃但快路径已复活」的窗口，比 1s 慢校准更快自愈。
    verifyLyricLineSync(rawPosition * 1000)
  })

  // ≈ 上游 `seeked` 事件（AVPlayer seek completion，源级无条件触发，AVPlayer 路径）：
  // 引擎真正到达落点时原生转发，立即重锚——这是落点确认链路里延迟最低的一层
  // （nativeFlac 路径由其 playing 状态事件「出声即发」承担同一职责；暂停中 seek 由
  // syncFromEngine 的 isPlay 守卫自然丢弃，与上游一致：seeked 不携带 playing）。
  onPlayerSeeked(() => {
    const musicId = playerState.musicInfo.id
    if (!musicId || !playerState.isPlay) return
    syncFromEngine(musicId)
  })

  // 【第 115 轮】真实断流把 UI 收成暂停后，保留慢校准做「引擎已续播就恢复 UI」的侦测。
  // seek 补货在 controller 的 buffering 分支入口就被拦下，不会走到这里。
  global.app_event.on('playerWaiting', () => {
    if (playerState.isPlay || isManualPause() || global.lx.isPlayedStop || !playerState.musicInfo.id) return
    autoPausedForBuffering = true
    autoPauseRecoverUntil = Date.now() + AUTO_PAUSE_RECOVER_MS
    startUpdateTimeout()
  })
  global.app_event.on('playerPlaying', () => {
    autoPausedForBuffering = false
  })
  global.app_event.on('play', handlePlay)
  global.app_event.on('pause', handlePause)
  global.app_event.on('pauseSettled', handlePauseSettled)
  global.app_event.on('stop', handleStop)
  global.app_event.on('error', handleError)
  global.app_event.on('setProgress', setProgress)
  global.app_event.on('progressDragState', (dragging: boolean) => {
    isProgressDragging = dragging
  })
  global.app_event.on('musicToggled', handleSetPlayInfo)
  global.state_event.on('playProgressChanged', handleExternalProgressChanged)
  global.state_event.on('configUpdated', handleConfigUpdated)

  onScreenStateChange(handleScreenStateChanged)
}
