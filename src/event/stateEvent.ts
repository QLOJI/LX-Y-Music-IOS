import Event from './Event'
import type { InitState as CommonState } from '@/store/common/state'
import type { InitState as ListState } from '@/store/list/state'
import type { InitState as PlayerState } from '@/store/player/state'
import type { InitState as VersionState } from '@/store/version/state'
import type { InitState as AnnouncementState } from '@/store/announcement/state'
import { type I18n } from '@/lang'

// {
//   // sync: {
//   //   send_action_list: 'send_action_list',
//   //   handle_action_list: 'handle_action_list',
//   //   send_sync_list: 'send_sync_list',
//   //   handle_sync_list: 'handle_sync_list',
//   // },
// }

export class StateEvent extends Event {
  configUpdated(keys: Array<keyof LX.AppSetting>, setting: Partial<LX.AppSetting>) {
    this.emit('configUpdated', keys, setting)
  }

  wyLikedListChanged() {
    this.emit('wyLikedListChanged')
  }

  wyUidChanged() {
    this.emit('wyUidChanged')
  }

  txLikedListChanged() {
    this.emit('txLikedListChanged')
  }

  kgLikedListChanged() {
    this.emit('kgLikedListChanged')
  }

  wyFollowedListChanged() {
    this.emit('wyFollowedListChanged')
  }

  wySubscribedAlbumsChanged() {
    this.emit('wySubscribedAlbumsChanged')
  }

  wySubscribedPlaylistsChanged() {
    this.emit('wySubscribedPlaylistsChanged')
  }

  txSubscribedPlaylistsChanged() {
    this.emit('txSubscribedPlaylistsChanged')
  }

  // 【第 294 轮】QQ 收藏歌单（收藏的他人歌单，区别于 txSubscribedPlaylists 的自建歌单）
  txCollectedPlaylistsChanged() {
    this.emit('txCollectedPlaylistsChanged')
  }

  kgSubscribedPlaylistsChanged() {
    this.emit('kgSubscribedPlaylistsChanged')
  }

  languageChanged(locale: I18n['locale']) {
    this.emit('languageChanged', locale)
  }

  fontSizeUpdated(size: number) {
    this.emit('fontSizeUpdated', size)
  }

  statusbarHeightUpdated(size: number) {
    this.emit('statusbarHeightUpdated', size)
  }

  safeAreaBottomUpdated(size: number) {
    this.emit('safeAreaBottomUpdated', size)
  }

  // 首次从原生侧拿到底部安全区（含兜底）时发一次，用于让底部悬浮层开始下发
  safeAreaReadyUpdated(ready: boolean) {
    this.emit('safeAreaReadyUpdated', ready)
  }

  // 导航转场窗口开始 / 结束（push 与 pop 两侧共用，见 navigation/transitionWindow.ts）
  navTransitioningUpdated(transitioning: boolean) {
    this.emit('navTransitioningUpdated', transitioning)
  }

  // 【第 74 轮第 3 条】本次转场是不是「返回」：玻璃在返回侧不按住（见 state.navReturning）
  navReturningUpdated(returning: boolean) {
    this.emit('navReturningUpdated', returning)
  }

  // 【第 125 轮】返回转场整段放行窗口（见 state.navReturningWindow）：玻璃在 420ms
  // 关窗前保持活体采景，账本覆盖门在窗口内不参与。
  navReturningWindowUpdated(windowActive: boolean) {
    this.emit('navReturningWindowUpdated', windowActive)
  }

  // 【第 127 轮】Tab 栏收起/展开真正落地（tabBarCollapse 单例发出）：玻璃据此把
  // 实时档覆盖到 220ms 的收展动画上（手点收起按钮时没有滚动窗口）。
  tabBarCollapseUpdated(collapsed: boolean) {
    this.emit('tabBarCollapseUpdated', collapsed)
  }

  apiSourceUpdated(source: LX.AppSetting['common.apiSource']) {
    this.emit('apiSourceUpdated', source)
  }

  themeUpdated(theme: LX.ActiveTheme) {
    this.emit('themeUpdated', theme)
  }

  bgPicUpdated(bgPic: string | null) {
    this.emit('bgPicUpdated', bgPic)
  }

  playerMusicInfoChanged(musicInfo: PlayerState['musicInfo']) {
    this.emit('playerMusicInfoChanged', musicInfo)
  }

  playMusicInfoChanged(playMusicInfo: PlayerState['playMusicInfo']) {
    this.emit('playMusicInfoChanged', playMusicInfo)
  }

  playInfoChanged(playInfo: PlayerState['playInfo']) {
    this.emit('playInfoChanged', playInfo)
  }

  playStateTextChanged(text: PlayerState['statusText']) {
    this.emit('playStateTextChanged', text)
  }

  playStateChanged(state: PlayerState['isPlay']) {
    this.emit('playStateChanged', state)
  }

  playProgressChanged(progress: PlayerState['progress']) {
    this.emit('playProgressChanged', progress)
  }

  // 【第 203 轮】实际播放音质变化（含自动降级后的达成档）：播放详情页音质小标据此刷新。
  playQualityChanged() {
    this.emit('playQualityChanged')
  }

  playPlayedListChanged(playedList: PlayerState['playedList']) {
    this.emit('playPlayedListChanged', playedList)
  }

  playTempPlayListChanged(tempPlayList: PlayerState['tempPlayList']) {
    this.emit('playTempPlayListChanged', tempPlayList)
  }

  /**
   * 我的列表更新
   */
  mylistUpdated(
    lists: Array<LX.List.MyDefaultListInfo | LX.List.MyLoveListInfo | LX.List.UserListInfo>,
  ) {
    this.emit('mylistUpdated', lists)
  }

  /**
   * 我的列表切换
   */
  mylistToggled(id: string) {
    this.emit('mylistToggled', id)
  }

  fetchingListStatusUpdated(fetchingListStatus: ListState['fetchingListStatus']) {
    this.emit('fetchingListStatusUpdated', fetchingListStatus)
  }

  syncStatusUpdated(status: LX.Sync.Status) {
    this.emit('syncStatusUpdated', status)
  }

  /**
   * 【第 42 轮第 1 条】「同步方式」问句切换到**主树兜底面**（Home 视图树里的 SyncModeAskHost）。
   *
   * 与 syncStatusUpdated 不同，这条事件专门驱动渲染：兜底面在 Home 树里常驻挂载、默认返回 null，
   * 收到 true 才画出来。同步状态行那套文案是给「下面那块状态栏」看的，不能拿它当呈现开关
   * （它每次同步心跳都在变）。
   */
  syncModeAskFallbackUpdated(visible: boolean) {
    this.emit('syncModeAskFallbackUpdated', visible)
  }

  versionInfoUpdated(info: VersionState['versionInfo']) {
    this.emit('versionInfoUpdated', info)
  }

  versionInfoIgnoreVersionUpdated(version: VersionState['ignoreVersion']) {
    this.emit('versionInfoIgnoreVersionUpdated', version)
  }

  versionDownloadProgressUpdated(progress: VersionState['progress']) {
    this.emit('versionDownloadProgressUpdated', progress)
  }

  componentIdsUpdated(ids: CommonState['componentIds']) {
    this.emit('componentIdsUpdated', ids)
  }

  navActiveIdUpdated(id: CommonState['navActiveId']) {
    this.emit('navActiveIdUpdated', id)
  }

  sourceNamesUpdated(names: CommonState['sourceNames']) {
    this.emit('sourceNamesUpdated', names)
  }

  announcementUpdated(info: AnnouncementState) {
    this.emit('announcementUpdated', info)
  }
}

type EventMethods = Omit<EventType, keyof Event>

declare class EventType extends StateEvent {
  on<K extends keyof EventMethods>(event: K, listener: EventMethods[K]): any
  off<K extends keyof EventMethods>(event: K, listener: EventMethods[K]): any
}

export type StateEventTypes = Omit<EventType, keyof Omit<Event, 'on' | 'off'>>
export const createStateEventHub = (): StateEventTypes => {
  return new StateEvent()
}
