import { Animated, Platform, requireNativeComponent, View } from 'react-native'

// 原生挖洞视图（CD 中心孔）：layoutSubviews 自己装 even-odd 遮罩，中心透出背景。
// requireNativeComponent 同名只能注册一次（RN 会抛 "Tried to register two views with the same name"），
// 横竖屏 Pic 共用这一份注册（第 265 轮）。
export const HoleView = Platform.OS === 'ios'
  ? requireNativeComponent<{ holeRatio?: number }>('LXHoleView')
  : View
export const AnimatedHoleView = Animated.createAnimatedComponent(HoleView as any)
