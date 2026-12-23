import state, { type InitState } from './state'
import { type COMPONENT_IDS } from '@/config/constant'
import { notifyLiquidGlassContentChanged } from '@/utils/nativeModules/utils'

export default {
  setFontSize(size: number) {
    state.fontSize = size
    global.state_event.fontSizeUpdated(size)
  },
  setStatusbarHeight(size: number) {
    if (state.statusbarHeight == size) return
    state.statusbarHeight = size
    global.state_event.statusbarHeightUpdated(size)
  },
  setSafeAreaBottom(size: number) {
    // 「已知安全区」标记必须在同值短路之前打：首帧同步拿到的就是兜底值 0 的机型
    // （带 Home 键的 iPad / iPhone SE）会因 size 相同被短路，标记永远不亮 →
    // 底部悬浮层永远不下发。标记只置一次，之后的尺寸变化仍走下面的同值短路。
    if (!state.safeAreaReady) {
      state.safeAreaReady = true
      global.state_event.safeAreaReadyUpdated(true)
    }
    if (state.safeAreaBottom == size) return
    state.safeAreaBottom = size
    global.state_event.safeAreaBottomUpdated(size)
  },
  // 导航转场窗口（push / pop 两侧共用，第 61 轮第 3 条）：玻璃专用门
  // （useGlassCovered / useGlassHomeCovered 里的 useGlassNavHold）消费它。
  // 同值短路保留：门是布尔边沿，重复置位不需要重渲染任何玻璃。
  // 详见 navigation/transitionWindow.ts。
  setNavTransitioning(transitioning: boolean) {
    if (state.navTransitioning == transitioning) return
    state.navTransitioning = transitioning
    global.state_event.navTransitioningUpdated(transitioning)
  },
  // 【第 74 轮第 3 条】本次转场的方向（true = 返回）：`useGlassNavHold` 据此在返回侧
  // 放行玻璃。与上面那条一样是布尔边沿 + 同值短路；关窗时两条一起清（见 transitionWindow.ts）。
  setNavReturning(returning: boolean) {
    if (state.navReturning == returning) return
    state.navReturning = returning
    global.state_event.navReturningUpdated(returning)
  },
  // 【第 125 轮】返回转场整段放行窗口：与 navReturning 分开记，重冻定时器落回 false
  // 也不影响它（指向 420ms 关窗出口）。玻璃门在窗口内忽略账本覆盖门，整段保持活体采景。
  setNavReturningWindow(windowActive: boolean) {
    if (state.navReturningWindow == windowActive) return
    state.navReturningWindow = windowActive
    global.state_event.navReturningWindowUpdated(windowActive)
  },
  setComponentId(name: COMPONENT_IDS, id: string) {
    state.componentIds.push({ name, id })
    global.state_event.componentIdsUpdated([...state.componentIds])
  },
  removeComponentId(id: string) {
    const initialLength = state.componentIds.length
    state.componentIds = state.componentIds.filter(item => item.id !== id)
    if (state.componentIds.length < initialLength) {
      global.state_event.componentIdsUpdated([...state.componentIds])
    }
  },
  setNavActiveId(id: InitState['navActiveId']) {
    const changed = state.navActiveId !== id
    state.navActiveId = id
    if (id != 'nav_setting' && id != 'nav_play_history') state.lastNavActiveId = id
    global.state_event.navActiveIdUpdated(id)
    // 【第 273 轮】切 tab / 切页后玻璃背后的内容变了：放开冻结帧保持并立刻重采
    if (changed) notifyLiquidGlassContentChanged()
  },
  /**
   * 在不改变 navActiveId 的前提下，重新广播一次「当前导航 id」。
   *
   * 用途：`setNavActiveId` 有同值短路（id 相同直接 return，不发事件），这本身是
   * 防无谓重渲染的正确设计；但 PagerView 的**原生落点**可能与 navActiveId 失配
   * ——最典型的是 App 从后台恢复：iOS 回收/重建 PagerView 的原生子视图后，原生
   * 落点回到 0（推荐页），而 navActiveId 仍停在后台前的 'nav_top'。此时用户看到
   * 的是推荐页，再点排行榜按钮 → setNavActiveId('nav_top') 被同值短路 → 事件不发
   * → PagerView 不会被校正 → 「点了没反应」（而排行榜那行是原生驱动的横向
   * ScrollView，仍可滑动）。
   *
   * 本方法专供「请求把 PagerView 同步到当前 navActiveId」的场景，绕过同值短路。
   */
  reassertNavActiveId() {
    global.state_event.navActiveIdUpdated(state.navActiveId)
  },
  setLastNavActiveId(id: InitState['navActiveId']) {
    state.lastNavActiveId = id
  },
  setBgPic(pic: string | null) {
    state.bgPic = pic
    global.state_event.bgPicUpdated(pic)
    // 【第 268 轮】动态背景切换：立刻放开液态玻璃的「返回后冻结帧」保持并重采，不等用户滑动
    notifyLiquidGlassContentChanged()
  },
  setSourceNames(names: InitState['sourceNames']) {
    state.sourceNames = names
    global.state_event.sourceNamesUpdated(names)
  },
}
