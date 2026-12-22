import { buildActiveThemeColors } from '@/theme/themes'
import { notifyLiquidGlassContentChanged } from '@/utils/nativeModules/utils'
import state from './state'

export default {
  setTheme(theme: LX.Theme) {
    state.theme = buildActiveThemeColors(theme)
    // ThemeContext.displayName
    global.state_event.themeUpdated(state.theme)
    // 【第 268 轮】主题/深浅/主题底色切换 → 玻璃立刻放开冻结帧保持并重采
    notifyLiquidGlassContentChanged()
  },
  setShouldUseDarkColors(shouldUseDarkColors: boolean) {
    if (state.shouldUseDarkColors == shouldUseDarkColors) return
    state.shouldUseDarkColors = shouldUseDarkColors
  },
}
