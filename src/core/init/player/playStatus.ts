// import { LIST_ID_LOVE } from '@/config/constant'

import { syncNowPlayingMetadata, syncNowPlayingState } from '@/core/player/nowPlaying'
import playerState from '@/store/player/state'

export default () => {
  // const setVisibleDesktopLyric = useCommit('setVisibleDesktopLyric')
  // const setLockDesktopLyric = useCommit('setLockDesktopLyric')

  const buttons = {
    empty: true,
    collect: false,
    play: false,
    prev: true,
    next: true,
    lrc: false,
    lockLrc: false,
  }
  let syncedDurationMusicId: string | null = null
  const setButtons = () => {
    // setPlayerAction(buttons)
    if (!playerState.playMusicInfo.musicInfo) return
    syncNowPlayingMetadata()
  }
  const syncPlaybackRate = () => {
    if (!playerState.playMusicInfo.musicInfo) return
    if (playerState.isPlay) {
      void syncNowPlayingState('play')
    } else if (!playerState.isPlay && buttons.play) {
      void syncNowPlayingState('pause')
    }
  }

  const handlePlay = () => {
    void (async() => {
      await syncNowPlayingState('play')
      // if (buttons.empty) buttons.empty = false
      if (buttons.play) return
      buttons.play = true
      setButtons()
    })()
  }
  const handlePause = () => {
    void (async() => {
      // 【第 282 轮】让同一拍里的其它 pause / pauseSettled 监听器先跑：playProgress 会先把
      // 「冻结 / 结算后的进度」写回 store（后台/锁屏时 250ms 显示表停表，store 可能还是旧值）。
      // 不先让位，这里取到的 elapsedTime 会让锁屏 / 灵动岛进度条回退一大截。
      await Promise.resolve()
      await syncNowPlayingState('pause')
      // if (buttons.empty) buttons.empty = false
      if (!buttons.play) return
      buttons.play = false
      setButtons()
    })()
  }
  const handleStop = () => {
    void syncNowPlayingState('stop')
    buttons.play = false
    setButtons()
  }
  const handleSetPlayInfo = () => {
    if (!playerState.playMusicInfo.musicInfo) return
    syncedDurationMusicId = null
    syncNowPlayingMetadata(true)
  }
  const handlePlayProgressChanged: typeof global.state_event.playProgressChanged = (progress) => {
    const musicId = playerState.playMusicInfo.musicInfo?.id
    if (!musicId || progress.maxPlayTime <= 0) return
    if (syncedDurationMusicId == musicId) return
    syncedDurationMusicId = musicId
    syncNowPlayingMetadata(true)
  }
  const handleConfigUpdated: typeof global.state_event.configUpdated = (keys) => {
    if (!keys.includes('player.playbackRate')) return
    syncPlaybackRate()
  }
  global.app_event.on('play', handlePlay)
  global.app_event.on('pause', handlePause)
  // 【第 282 轮】渐出结束、引擎真停下的位置：用结算后的进度重发一次暂停基线（不倒退）
  global.app_event.on('pauseSettled', handlePause)
  global.app_event.on('error', handlePause)
  global.app_event.on('stop', handleStop)
  global.app_event.on('musicToggled', handleSetPlayInfo)
  global.state_event.on('configUpdated', handleConfigUpdated)
  global.state_event.on('playProgressChanged', handlePlayProgressChanged)
  // window.app_event.on(eventTaskbarNames.setTaskbarThumbnailClip, handleSetTaskbarThumbnailClip)
  // window.app_event.on('myListMusicUpdate', throttleListChange)

  return async() => {
    setButtons()
  }
}
