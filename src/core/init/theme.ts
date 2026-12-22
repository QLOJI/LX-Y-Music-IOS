import { Navigation } from 'react-native-navigation'
import { getAppearance, getIsSupportedAutoTheme, onAppearanceChange } from '@/utils/tools'
import { setShouldUseDarkColors, applyTheme } from '@/core/theme'
import { getTheme } from '@/theme/themes/index'
import settingState from '@/store/setting/state'
import commonState from '@/store/common/state'
import StatusBar from '@/components/common/StatusBar'
import { getStatusBarStyle } from '@/navigation/utils'
import { notifyLiquidGlassContentChanged } from '@/utils/nativeModules/utils'
// import { Dimensions, PixelRatio } from 'react-native'

// 【第 268 轮】影响页面/玻璃背景观感的设置键：变更后要让玻璃放开返回后的冻结帧保持并重采
const GLASS_BG_SETTING_KEYS: Array<keyof LX.AppSetting> = [
  'theme.customBgPicPath',
  'theme.picOpacity',
  'theme.blur',
  'theme.dynamicBg',
  'theme.liquidGlass',
]

const syncStatusBar = (theme: LX.ActiveTheme) => {
  StatusBar.setBarStyle(theme.isDark ? 'light-content' : 'dark-content')

  const activeComponentId = commonState.componentIds[commonState.componentIds.length - 1]?.id
  if (!activeComponentId) return

  Navigation.mergeOptions(activeComponentId, {
    statusBar: {
      drawBehind: true,
      visible: true,
      style: getStatusBarStyle(theme.isDark),
      backgroundColor: 'transparent',
    },
  })
}

export default async(_setting: LX.AppSetting) => {
  if (getIsSupportedAutoTheme()) {
    setShouldUseDarkColors(getAppearance() == 'dark')

    onAppearanceChange((color) => {
      setShouldUseDarkColors((color ?? 'light') == 'dark')
      if (settingState.setting['common.isAutoTheme']) void getTheme().then(applyTheme)
    })
  }

  global.state_event.on('themeUpdated', syncStatusBar)
  global.state_event.on('configUpdated', (keys) => {
    if (keys.some((key) => GLASS_BG_SETTING_KEYS.includes(key as keyof LX.AppSetting))) {
      notifyLiquidGlassContentChanged()
    }
  })
  applyTheme(await getTheme())
}
