import BackgroundTimer from 'react-native-background-timer'
import { AppState, Platform } from 'react-native'
import settingState from '@/store/setting/state'
import {
  getNativeFlacDuration,
  isNativeFlacActive,
} from './nativeFlac'
import { getPositionStamped, elapsedSnapshotFields, isEngineOnMusic } from './utils'
import playerState from '@/store/player/state'
import { getTimelineDuration } from '@/core/player/timeline'
import { isPlaybackConfirmed } from '@/core/player/playbackGate'
import {
  formatNowPlayingTitleLine,
  getCurrentTrack,
  getTrackDuration,
  initTrackInfo as handleInitTrackInfo,
  restoreTrack,
  trackPlayerState as state,
  updateCurrentTrackMetadata,
} from './trackPlayerCore'
import { loadPlaybackResource } from './engine/resourceLoader'

export { getCurrentTrack, restoreTrack }
export { state }

const resolveMetadataDuration = (duration: number) => {
  if (duration > 0) return duration
  if (playerState.progress.maxPlayTime > 0) return playerState.progress.maxPlayTime
  return getTimelineDuration(playerState.playMusicInfo.musicInfo, duration)
}

// 逐行歌词 force 更新的时长缓存：同一首歌内时长不变，首次解析后直接复用，
// 省去每行歌词一次的时长桥接往返（getTrackDuration / getNativeFlacDuration）。
// 类型与 musicInfo.id 一致（`string | null`）——部分音源的 id 本身就是 null；
// 比较处用松散 `!=`，null 与 undefined 视为同一「未缓存」语义，故无需额外区分。
let cachedDurationMusicId: string | null | undefined

export const updateMetaData = async(musicInfo: LX.Player.MusicInfo, isPlay: boolean, lyric?: string, force = false) => {
  const prevIsPlaying = state.isPlaying
  state.isPlaying = isPlay
  if (force) {
    if (!(state.prevDuration > 0) || cachedDurationMusicId != musicInfo.id) {
      const duration = resolveMetadataDuration(isNativeFlacActive() ? await getNativeFlacDuration() : await getTrackDuration())
      state.prevDuration = duration
      cachedDurationMusicId = musicInfo.id
    }
    delayUpdateMusicInfo(musicInfo, lyric, isPlay)
    return
  }
  if (!force && isPlay == prevIsPlaying) {
    const duration = resolveMetadataDuration(isNativeFlacActive() ? await getNativeFlacDuration() : await getTrackDuration())
    if (state.prevDuration != duration) {
      state.prevDuration = duration
      cachedDurationMusicId = musicInfo.id
      const trackInfo = await getCurrentTrack()
      if (trackInfo && musicInfo) {
        delayUpdateMusicInfo(musicInfo, lyric, isPlay)
      }
    }
  } else {
    const [duration, trackInfo] = await Promise.all([isNativeFlacActive() ? getNativeFlacDuration() : getTrackDuration(), getCurrentTrack()])
    state.prevDuration = resolveMetadataDuration(duration)
    cachedDurationMusicId = musicInfo.id
    if (trackInfo && musicInfo) {
      delayUpdateMusicInfo(musicInfo, lyric, isPlay)
    }
  }
}

export const initTrackInfo = async(musicInfo: LX.Player.PlayMusic, mInfo: LX.Player.MusicInfo) => {
  await handleInitTrackInfo(musicInfo, mInfo, delayUpdateMusicInfo)
}

const handlePlayMusic = async(musicInfo: LX.Player.PlayMusic, url: string, time: number, quality?: LX.Quality | null, forceTrackPlayer = false) => {
  await loadPlaybackResource({ musicInfo, url, time, quality, forceTrackPlayer })
}
let playPromise = Promise.resolve()
let actionId = Math.random()
export const playMusic = (musicInfo: LX.Player.PlayMusic, url: string, time: number, quality?: LX.Quality | null, forceTrackPlayer = false) => {
  const id = actionId = Math.random()
  void playPromise.finally(() => {
    if (id != actionId) return
    playPromise = handlePlayMusic(musicInfo, url, time, quality, forceTrackPlayer).catch((err: Error & { lxHandled?: boolean }) => {
      console.log(err)
      if (!err?.lxHandled) {
        global.app_event.error()
        global.app_event.playerError()
      }
    })
  })
}

// let musicId = null
// let duration = 0
const updateMetaInfo = async(mInfo: LX.Player.MusicInfo, lyric?: string, isPlaying = state.isPlaying) => {
  // 【第 119 轮·追加】过期发布门控：debounce 会把上一首的 (musicInfo, lyric) 原样留到
  // 下一拍执行；新歌已经开始却把旧歌的标题/歌词写进卡片，会同时清掉新歌的歌词时间轴
  // 并把首行擦掉。发布对象必须就是当前曲。
  const currentMusicId = playerState.musicInfo.id
  if (currentMusicId != null && mInfo.id != null && mInfo.id !== currentMusicId) return
  const isShowNotificationImage = settingState.setting['player.isShowNotificationImage']
  // const mInfo = formatMusicInfo(musicInfo)
  // console.log('+++++updateMusicPic+++++', track.artwork, track.duration)

  state.isPlaying = isPlaying
  let artwork = isShowNotificationImage ? mInfo.pic ?? undefined : undefined
  let name: string
  let singer: string
  let album: string | undefined
  const lyricText = typeof lyric == 'string' ? lyric : ''
  const hasLyric = lyricText.length > 0
  const lyricInTitle = settingState.setting['player.isBluetoothLyricInTitle'] ?? false
  if (Platform.OS == 'ios') {
    if (lyricInTitle) {
      name = hasLyric ? lyricText : (mInfo.name ?? 'Unknow')
      singer = mInfo.singer ?? ''
    } else {
      name = formatNowPlayingTitleLine(mInfo.name ?? 'Unknow', mInfo.singer ?? '')
      singer = lyricText
    }
    album = ''
  } else if (!state.isPlaying || !hasLyric) {
    name = mInfo.name ?? 'Unknow'
    singer = mInfo.singer ?? 'Unknow'
    album = mInfo.album ?? undefined
  } else if (lyricInTitle) {
    name = lyricText
    singer = mInfo.singer ?? ''
    album = mInfo.album ?? undefined
  } else {
    name = formatNowPlayingTitleLine(mInfo.name ?? 'Unknow', mInfo.singer ?? '')
    singer = lyricText
    album = mInfo.album ?? undefined
  }
  // 带快照时间信息的位置（nativeFlac 原生时钟戳 / AVPlayer 年龄估计）：
  // elapsedTimeSnapshotAt / elapsedTimeAgeMs 随发布透传，原生歌词时钟在每次
  // 元数据发布重锚时把锚点回放到快照时刻——换行发布的桥接往返不再被钉进锚点
  // （修灵动岛/控制中心歌词恒定滞后）。控制中心歌词由原生时钟（锚点 + 速率外推）
  // 驱动，读的是 nowPlayingInfo 缓存的 PlaybackRate：pauseNowPlaying 会把该缓存
  // 写成 0，而逐行元数据不带 playbackRate 时缓存永远停在 0，原生时钟判定「非播放」
  // 直接 return，歌词冻结（暂停/播放一次才恢复）。每次发布都带上当前真实速率
  // （暂停时给 0），缓存与系统进度外推都不会再被写脏；原生侧同时据此把可能残留
  // 的时钟冻结标志解除。
  // 【第 48 轮】首发即完整（用户原话：「歌曲刚开始播放时，锁屏界面的歌曲进度、歌词、
  // 歌曲时间显示都不显示，要等到第一句歌词加载时，直接就跳到了 0:14 位置，请修复这个
  // 问题，确保锁屏界面的歌曲进度、歌词、歌曲时间实时显示没有延迟」）：
  //   ① duration 不再直接发 `state.prevDuration || 0`。prevDuration 靠桥接往返解析，
  //      **首次发布**时还是 0 / -1（clearTracks 置 -1）；发出去的 0 被系统当作
  //      「总时长未知」——锁屏左右两侧都渲染 -:--、进度条整条不可拖（67.jpg 那张），
  //      一直要等到第一句歌词那次发布（那时 prevDuration 已解析好）才整块跳出来，
  //      正是用户描述的「到 0:14 才整块出现」。改为走 resolveMetadataDuration：
  //      引擎时长 → 进度模块 maxPlayTime → 元数据 interval —— 最后一级是**纯元数据**，
  //      起播第 0 帧就已知（nativeFlac 流式路径的引擎时长恒为 0，必须靠它兜底）。
  //   ② elapsedTime 不再「快照取不到就整个不带这个字段」（第 47 轮的写法，原意只防
  //      「把 0 当真实位置、把歌词锚点钉回第 0 行」）：缺字段时系统同样渲染 -:--。
  //      取不到带戳快照时退回 **JS 侧进度位置**，且不带戳 —— 原生按「就是现在」处理，
  //      既不外推也不把锚点回放到过去：字段永远在，位置也不说谎。
  // 【第 188 轮】引擎未确认在播（取链/缓冲期）时不要引擎快照：锁屏/灵动岛的
  // elapsed 与原生锚点会跟着 seek 目标/外推值先跳到 0:05，随后再被真值拉回。
  // 未确认时直接用 UI 进度（与播放详情页同源，起播段是 0/恢复位置），并让
  // playbackRate 发 0，让原生时钟保持冻结；确认后再发真值与快照。
  // 【第 278 轮】渐出期间 isPlay 已翻 false 但发动机仍在播：此时不能拿引擎实时位置发布
  // 锁屏元数据（比界面冻结值多出 fadeOut 时长 → 进度跳格），改用界面冻结的显示位置
  const playbackConfirmed = isPlaybackConfirmed() && playerState.isPlay
  const stampedSnapshot = playbackConfirmed ? await getPositionStamped().catch(() => null) : null
  // 【第 119 轮·追加】引擎身份门控：切歌后新歌 URL 还没装载时，位置桥仍读上一首的引擎；
  // 把它的末尾位置当成本曲 elapsedTime 发布，会把原生歌词锚点直接推到整首末尾 ——
  // 卡片先显示第一行、随后整段歌词跳到末行/消失。不是本曲的引擎就用 JS 侧位置。
  const engineMusic = playerState.playMusicInfo.musicInfo
  const stamped = !playbackConfirmed || (engineMusic != null && !isEngineOnMusic(engineMusic)) ? null : stampedSnapshot
  const elapsedSeconds = Number.isFinite(playerState.progress.nowPlayTime) && playerState.progress.nowPlayTime > 0
    ? playerState.progress.nowPlayTime
    : 0
  const elapsedFields = stamped
    ? { elapsedTime: stamped.position, ...elapsedSnapshotFields(stamped) }
    : { elapsedTime: elapsedSeconds }
  const metadata = {
    title: name,
    artist: singer,
    album,
    artwork,
    // 【第 119 轮·追加】换歌判定改认歌曲 id：标题只是展示字符串（歌手为空时
    // 「name - Unknow」与「name」两种格式会互相触发 isNewSong），用它判断换歌会把
    // 同一首的歌词时间轴清掉，首行随即消失。
    musicId: mInfo.id ?? undefined,
    duration: resolveMetadataDuration(state.prevDuration),
    ...elapsedFields,
    ...(Platform.OS == 'ios'
      ? {
          playbackRate: isPlaying && playbackConfirmed ? settingState.setting['player.playbackRate'] : 0,
          lyricInTitle,
        }
      : {}),
  }
  await updateCurrentTrackMetadata(metadata)
}


// 解决快速切歌导致的通知栏歌曲信息与当前播放歌曲对不上的问题
const debounceUpdateMetaInfoTools = {
  updateMetaPromise: Promise.resolve(),
  musicInfo: null as LX.Player.MusicInfo | null,
  debounce(fn: (musicInfo: LX.Player.MusicInfo, lyric?: string, isPlaying?: boolean) => void | Promise<void>) {
    // let delayTimer = null
    let isDelayRun = false
    let timer: number | null = null
    let timerPlain = false
    let _musicInfo: LX.Player.MusicInfo | null = null
    let _lyric: string | undefined
    let _isPlaying: boolean | undefined
    // 【第 271 轮】前台用普通 JS 定时器（不申请后台任务断言），后台仍需控制中心歌词更新走 BackgroundTimer
    const setScheduledTimeout = (cb: () => void, ms: number) => {
      timerPlain = AppState.currentState === 'active'
      return timerPlain ? (setTimeout(cb, ms) as unknown as number) : BackgroundTimer.setTimeout(cb, ms)
    }
    const clearScheduledTimeout = (id: number) => {
      if (timerPlain) clearTimeout(id)
      else BackgroundTimer.clearTimeout(id)
    }
    return (musicInfo: LX.Player.MusicInfo, lyric?: string, isPlaying?: boolean) => {
      // console.log('debounceUpdateMetaInfoTools', musicInfo)
      if (timer) {
        clearScheduledTimeout(timer)
        timer = null
      }
      // if (delayTimer) {
      //   BackgroundTimer.clearTimeout(delayTimer)
      //   delayTimer = null
      // }
      if (isDelayRun) {
        _musicInfo = musicInfo
        _lyric = lyric
        _isPlaying = isPlaying
        // 冷却窗口内的更新（含每行歌词 → 控制中心）下一拍立即合并推送：
        // 此前这里也是 500ms,且每行歌词都会重置定时器,歌词密集时控制中心
        // 要等出 500ms 空隙才更新,表现为歌词滞后音乐 1~2s
        timer = setScheduledTimeout(() => {
          timer = null
          let musicInfo = _musicInfo
          let lyric = _lyric
          let isPlaying = _isPlaying
          _musicInfo = null
          _lyric = undefined
          _isPlaying = undefined
          if (!musicInfo) return
          // isDelayRun = false
          void fn(musicInfo, lyric, isPlaying)
        }, 0)
      } else {
        isDelayRun = true
        void fn(musicInfo, lyric, isPlaying)
        setScheduledTimeout(() => {
          // delayTimer = null
          isDelayRun = false
        }, 500)
      }
    }
  },
  init() {
    return this.debounce(async(musicInfo: LX.Player.MusicInfo, lyric?: string, isPlaying?: boolean) => {
      this.musicInfo = musicInfo
      return this.updateMetaPromise.then(() => {
        // console.log('run')
        if (this.musicInfo?.id === musicInfo.id) {
          this.updateMetaPromise = updateMetaInfo(musicInfo, lyric, isPlaying)
        }
      })
    })
  },
}

export const delayUpdateMusicInfo = debounceUpdateMetaInfoTools.init()

// })
