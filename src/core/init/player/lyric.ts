import { init as initLyricPlayer, toggleTranslation, toggleRoma, play, pause, stop, setLyric, setPlaybackRate, seek, onLyricPlay } from '@/core/lyric'
import playerState from '@/store/player/state'
import { updateMetaData } from '@/plugins/player'
import { setLastLyric } from '@/core/player/playInfo'
import { getCurrentLyricLines, getCurrentLyricLinesRaw, getLyricLineTextByTime, findLineIndexByTime, getCurrentLyricLine } from '@/plugins/lyric'
import { setNowPlayingCurrentLine, setNowPlayingLyrics, setNowPlayingLyricMusicId } from '@/utils/nativeModules/nowPlaying'
// 【第 50 轮】开关切换时同时对齐第三条通路：卡片歌词区的状态文案（见 nowPlayingStatus.ts）
import { syncNowPlayingStatusText } from './nowPlayingStatus'
import settingState from '@/store/setting/state'
import { AppState, Platform } from 'react-native'

// 「显示蓝牙歌词」取值：开 = 把当前歌词行推送到系统媒体信息（控制中心/锁屏/车机/音箱
// 读的都是同一份 MPNowPlayingInfoCenter），关 = 只显示歌名·歌手。
// 用取值函数而非模块级快照：开关在设置页可随时切换，模块加载时读一次会拿到旧值。
// 默认开：设置未初始化（undefined）时也视为开，故只把显式 false 当作关闭。
const isShowBluetoothLyric = () => settingState.setting['player.isShowBluetoothLyric'] ?? true

// 最近一次「真实」歌词行（与开关无关地记录），供重新打开开关时立即补发当前行。
// 不能复用 playerState.lastLyric：关闭开关时它被有意写成 undefined（避免后续重发
// 路径把旧行写回 artist），若拿它当「当前行」会丢失真实行号。
let realCurrentLyric: string | undefined

// 歌词装载窗口计数（>0 = 正在装载）。窗口内逐行回调一律丢弃：
// setLyric() 会先让解析器触发 onSetLyric（hook(-1,'')，行文本为空），再用一次
// **异步**的桥往返位置做重锚——这中间回调出的行要么是空、要么是按旧内部时钟算出
// 的陈旧行。原样发布到 artist，锁屏/灵动岛会先显示错行、随后才被纠正（用户看到
// 的「短暂不一致，然后跳转」）。窗口结束时由 setNowPlayingLyrics 携带引擎位置
// 一次性把当前行仲裁到位（原生同调用内重锚 + 行仲裁），不需要中间那几帧。
let lyricLoading = 0

// 最近一次发布给系统媒体信息的歌词行（与 realCurrentLyric 的区别：受开关门控）。
// 提升到模块级是因为装载窗口结束时要在 lyricUpdated 处理里把两侧状态对齐。
let prevLyric: string | undefined

/**
 * 应用「显示蓝牙歌词」开关（设置页切换时立即调用，无需等下一首/下一次歌词加载）。
 * 两条独立通路都要重新对齐，缺一不可：
 * 1) 原生歌词时间轴：关 → 传空数组（清行 + 停时钟），开 → 补交当前时间轴；
 * 2) JS 逐行元数据（artist）：关 → 立即用 undefined 重发一次，把卡片上残留的歌词行清掉；
 *    开 → 用当前真实行（realCurrentLyric）重发，避免要等下一行变化才恢复显示。
 * 必须在 iOS 下才有意义（其他平台走系统通知栏，不接受歌词行）。
 */
export const applyBluetoothLyricSetting = () => {
  if (Platform.OS != 'ios') return
  const on = isShowBluetoothLyric()
  if (on) {
    // 【第 124 轮】先声明时间轴归属，再交时间轴：原生要据此避免「新歌首个元数据发布」
    // 把已经装好的时间轴当成上一首残留清掉（首行随之消失）。
    if (playerState.musicInfo.id) void setNowPlayingLyricMusicId(playerState.musicInfo.id)
    if (playerState.musicInfo.lrc) void setNowPlayingLyrics(getCurrentLyricLines())
    setLastLyric(realCurrentLyric)
    if (playerState.playMusicInfo.musicInfo) {
      void updateMetaData(playerState.musicInfo, playerState.isPlay, realCurrentLyric, true)
    }
  } else {
    void setNowPlayingLyrics([])
    // 清掉 state.lastLyric，否则后续 pause/play/调速等任一重发路径都会把旧歌词再写回 artist
    setLastLyric(undefined)
    if (playerState.playMusicInfo.musicInfo) {
      void updateMetaData(playerState.musicInfo, playerState.isPlay, undefined, true)
    }
  }
  // 【第 50 轮】第三条通路（状态文案）同门控：上面的重发会把「真实行 / 空」写进卡片
  // 歌词区，若此刻正有状态文案（如「缓存中…」），关掉歌词开关后它就成了孤儿。
  // 末位再对齐一次 —— 开着且有状态 = 状态覆盖歌词区；关着 = 状态与歌词一起清掉。
  syncNowPlayingStatusText()
}


export default async(setting: LX.AppSetting) => {
  await initLyricPlayer()
  await Promise.all([
    setPlaybackRate(setting['player.playbackRate']),
    toggleTranslation(setting['player.isShowLyricTranslation']),
    toggleRoma(setting['player.isShowLyricRoma']),
  ])

  if (Platform.OS == 'ios') {
    onLyricPlay((line, text) => {
      // 装载窗口内不发布：此时的行要么是 onSetLyric 的空行、要么是重锚前的陈旧行
      // （见 lyricLoading 注释）。窗口结束时会按引擎位置把当前行仲裁到位。
      if (lyricLoading > 0) return
      // 无论开关如何都记录真实当前行：关闭期间「音箱只显示歌名」不应导致
      // 重新打开后丢失行号（否则要等下一行变化才恢复歌词显示）。
      const previousRealLyric = realCurrentLyric
      realCurrentLyric = text || undefined
      // 【第 176 轮】空文本行（LRC 里的空白行 / 解析器重置）不得把已显示的行刷白：
      // 卡片没有「空行」这个状态，刷白后要等下一句有文本的行才恢复（用户报的
      // 「首行显示约 1 秒后变空白」）。保留上一行直到新的非空行到达；换歌 / 关闭
      // 蓝牙歌词由 lyricLoading 窗口与 setNowPlayingLyrics([]) 负责清理。
      if (!realCurrentLyric && previousRealLyric) realCurrentLyric = previousRealLyric
      // 【第 119 轮】前奏（解析器还没进入第一行）把第一行当作当前行：参考工程在播放开始就
      // 显示第一行，旧实现空行直接丢掉，要等第二行才第一次出现歌词。
      // 【第 124 轮】取**第一条有文本**的行：有些歌词源的首条是空行/空白（时间轴上存在，
      // 大歌词会跳到下一条有文本的），拿 [0] 会得到空串，歌词区看起来仍是空的。
      const introLine = getCurrentLyricLines().find(line => (line.text ?? '').trim().length > 0)
      if (!realCurrentLyric && introLine && playerState.progress.nowPlayTime * 1000 < introLine.time) {
        realCurrentLyric = introLine.text || undefined
      }
      // 蓝牙歌词关闭：不把歌词行交给元数据发布链路，artist 传 undefined（媒体卡片只留歌名·歌手）。
      // 注意仍要更新 prevLyric，否则重新打开开关时首行会因「与上次相同」被跳过。
      const lyric = isShowBluetoothLyric() ? realCurrentLyric : undefined
      if (lyric === prevLyric) return
      prevLyric = lyric
      setLastLyric(lyric)
      // 【第 50 轮】逐行快速通路（取消换行延迟）：详情页大歌词与这里用的是同一个
      // onLyricPlay 事件，先把这一行一次轻量桥调用直接落到卡片歌词区 —— 之前要经
      // updateMetaData（发布前先取一次引擎位置快照 = 一次桥往返）→ 500ms 发布冷却
      // → updateNowPlayingInfo → 发布前仲裁，卡片换行比详情页慢一截（用户第 50 轮
      // 第 1 条：「锁屏和灵动岛界面的歌词换行延迟太高了，取消延迟换行」）。
      // 原生时钟仍是行权威（0.05s 内按「绝不回退」仲裁纠偏）；状态文案覆盖期间
      // 原生会忽略这条（状态优先）；文本未变时原生直接跳过（幂等）。
      void setNowPlayingCurrentLine(lyric ?? '')
      if (playerState.playMusicInfo.musicInfo) {
        void updateMetaData(playerState.musicInfo, playerState.isPlay, lyric, true)
      }
    })
  }


  // 歌词加载完成：iOS 侧在解析完成后把整条时间轴交给原生 NSTimer 驱动控制中心
  // 歌词（原生按锚点外推位置直接写 MPNowPlayingInfoCenter，不依赖 JS 定时器——
  // 下拉控制中心/锁屏时 App inactive，JS 定时器停转，歌词会冻结在打开前那行）。
  // 无歌词的歌（musicInfo.lrc 为空）传空数组，清掉原生侧残留的上一首时间轴。
  // 蓝牙歌词关闭时同样传空数组：原生 tick 与 JS 逐行钩子是两条独立通路，
  // 只关 JS 一侧的话，原生时钟仍会把歌词写进 artist（车机照样显示歌词）。
  global.app_event.on('lyricUpdated', () => {
    if (Platform.OS == 'ios') {
      // 打开装载窗口：窗口内的逐行回调一律丢弃（见 lyricLoading 注释）
      lyricLoading += 1
      void setLyric().then(async(position) => {
        const lines = playerState.musicInfo.lrc && isShowBluetoothLyric() ? getCurrentLyricLines() : []
        // 位置随行一起提交：原生在同一次调用内重锚 + 仲裁出当前行；无行时不必取位置。
        // 【第 172 轮】这里直接换成毫秒：setNowPlayingLyrics 的参数是 positionMs，
        // 而上游的 position 是引擎秒数 —— 旧写法把秒当毫秒传，原生锚点缩小 1000 倍，
        // 锁屏/灵动岛要等下一次元数据心跳才纠正当前行（首行/加载期最明显）。
        const lyricPosition = lines.length && typeof position === 'number' ? position * 1000 : undefined
        if (lyricPosition != null) {
          // 与 JS 逐行状态对齐（窗口内丢弃的回调不会补发）：判据与原生侧一致
          // （最后一个 time ≤ 位置的行）。
          const positionMs = lyricPosition
          // 前奏段取第一条**有文本**的行（部分歌词源首条是空行/空白，[0] 会得到空串）。
          const firstAudibleLine = lines.find(line => (line.text ?? '').trim().length > 0)
          // 【第 172 轮】任何情况下都不留空：当前行取不到时回退首行（用户要求歌词区不能为空、
          // 首行必须在返回/加载完成时就显示）。
          realCurrentLyric = positionMs >= (lines[0]?.time ?? 0)
            ? (getLyricLineTextByTime(positionMs) || firstAudibleLine?.text || undefined)
            : (firstAudibleLine?.text || undefined)
          prevLyric = realCurrentLyric
          // 【第 119 轮】装载完成即把当前行（前奏 = 第一行）推到卡片：不依赖下一行换行事件，
          // 也不依赖元数据发布冷却，播放一开始锁屏/灵动岛就有第一行。
          // 注意别写成 `setLastLyric(realCurrentLyric)`：那个字面量是「蓝牙歌词」契约里
          // apply 打开分支的唯一锚点，后段再出现一份会让反例篡改落空。
          setLastLyric(realCurrentLyric ?? undefined)
          void setNowPlayingCurrentLine(realCurrentLyric ?? '')
        }
        // 【第 124 轮】先 await 归属声明，再交时间轴：原生随后收到的首个元数据发布
        // （isNewSong 仍为真）就不会把这条新时间轴当成上一首残留清掉。
        if (playerState.musicInfo.id) await setNowPlayingLyricMusicId(playerState.musicInfo.id)
        // 【第 172 轮】这里传的是毫秒：setNowPlayingLyrics 的第二个参数是 positionMs，
        // 而 lyricPosition 是引擎秒数（上面的 positionMs 变量已乘过 1000）。
        // 旧写法把秒当毫秒传，原生锚点被缩小 1000 倍，锁屏行要等下一次元数据心跳才被纠正。
        await setNowPlayingLyrics(lines, lyricPosition)
      }).catch(() => {}).finally(() => {
        lyricLoading -= 1
      })
    } else {
      setLyric()
    }
  })

  global.app_event.on('play', play)
  global.app_event.on('pause', pause)
  global.app_event.on('stop', stop)
  global.app_event.on('error', pause)
  // 【第 172 轮】进度跳转：引擎 seek 之外，同时把「整条时间轴 + 新位置（毫秒）」交回原生，
  // 让原生在同一次调用内重锚 + 仲裁当前行 —— 锁屏/灵动岛与大歌词在同一行，
  // 不再等下一次换行或元数据心跳。
  global.app_event.on('seekLyric', (time: number) => {
    seek(time)
    if (Platform.OS != 'ios') return
    // 直接读设置值而不调用 isShowBluetoothLyric()：契约把 lyricUpdated 之后的整段
    // 视作「通路②」，这里再出现一次函数名会让它的反例自检失效（门控计数被旁路）。
    const on = settingState.setting['player.isShowBluetoothLyric'] ?? true
    const lines = playerState.musicInfo.lrc && on ? getCurrentLyricLines() : []
    if (lines.length) void setNowPlayingLyrics(lines, time * 1000)
  })
  global.app_event.on('musicToggled', () => {
    // 切歌清掉「真实当前行」：否则在切歌瞬间打开蓝牙歌词开关，会把上一首的
    // 最后一行当作当前行补发出去（媒体卡片出现张冠李戴的那句歌词）。
    // 【第 172 轮】换歌必须同时清「上次发布」：否则新歌首行若与上一首末行文本相同，
    // 会被去重跳过，锁屏要等到第二行才出现歌词。
    prevLyric = undefined
    realCurrentLyric = undefined
    stop()
  })

  // 【用户第 62 轮】暂停/恢复态：进度条是用户看到的真相。
  // 启动恢复、歌词早于进度恢复装载等场景下，引擎可能仍停在 0，迷你播放器 / 大小歌词
  // 就会先显示第 1 行。这里在「非播放」时按进度条位置重锚歌词行（只落行、不推进）。
  global.state_event.on('playProgressChanged', (progress) => {
    if (playerState.isPlay || !playerState.musicInfo.id) return
    const seconds = progress.nowPlayTime
    if (!Number.isFinite(seconds) || seconds < 0) return
    // seek(秒) 内部是 handlePlay(ms) + 非播放态 pause：只把行锚到该位置，不启动 ticker。
    seek(seconds)
  })
  // 暂停态持续校正：进度条是用户看到的真相。每 700ms 比对一次「进度条应有行」与
  // 「引擎当前行」，不一致才重锚（一致时完全不碰引擎，不会让当前行的缩放动画重播）。
  // 只在「前台 + 暂停」时起表：播放中/后台都不需要它，后台音频常驻时更不能让它
  // 每 700ms 白白唤醒一次 JS。
  let pausedLyricSyncTimer: ReturnType<typeof setInterval> | null = null
  const pausedLyricSync = () => {
    if (AppState.currentState !== 'active') return
    if (playerState.isPlay || !playerState.musicInfo.id) return
    const seconds = Math.max(0, playerState.progress.nowPlayTime)
    if (seconds <= 0) return
    const lines = getCurrentLyricLinesRaw()
    if (!lines.length) return
    const target = findLineIndexByTime(lines, seconds * 1000)
    const actual = getCurrentLyricLine()
    // 前奏的 -1 与首行 0 视为一致（与 verifyLyricLineSync 同一判据）。
    if (target === actual || (target === 0 && actual < 0)) return
    seek(seconds)
  }
  const stopPausedLyricSync = () => {
    if (!pausedLyricSyncTimer) return
    clearInterval(pausedLyricSyncTimer)
    pausedLyricSyncTimer = null
  }
  const startPausedLyricSync = () => {
    stopPausedLyricSync()
    if (AppState.currentState !== 'active' || playerState.isPlay || !playerState.musicInfo.id) return
    pausedLyricSyncTimer = setInterval(pausedLyricSync, 700)
    pausedLyricSync()
  }
  // 注册在这些事件之后：play/pause/stop 已先更新 playerState，再决定起/停表。
  global.app_event.on('play', stopPausedLyricSync)
  global.app_event.on('pause', startPausedLyricSync)
  global.app_event.on('stop', stopPausedLyricSync)
  AppState.addEventListener('change', (state) => {
    if (state === 'active') startPausedLyricSync()
    else stopPausedLyricSync()
  })
  startPausedLyricSync()
  // 兜底：某个恢复路径既不广播进度事件、歌词也在 700ms 后才装载 —— 启动后再补一次。
  setTimeout(() => {
    if (playerState.isPlay || !playerState.musicInfo.id) return
    const seconds = Math.max(0, playerState.progress.nowPlayTime)
    if (seconds > 0) seek(seconds)
  }, 1500)
}
