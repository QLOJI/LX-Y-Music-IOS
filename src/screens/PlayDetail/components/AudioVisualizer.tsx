import { Platform, requireNativeComponent, StyleSheet, View, type StyleProp, type ViewStyle } from 'react-native'
import { useTheme } from '@/store/theme/hook'
import { useIsPlay } from '@/store/player/hook'
import { useSettingValue } from '@/store/setting/hook'
import { useAppActive, useNavTransitioning, usePlayDetailOnTop } from '@/store/common/hook'
import { useVolumeFadeActive } from '@/utils/hooks/useVolumeFadeActive'

interface NativeAudioVisualizerProps {
  color?: string
  active?: boolean
  style?: StyleProp<ViewStyle>
}

const NativeAudioVisualizer = Platform.OS == 'android' || Platform.OS == 'ios'
  ? requireNativeComponent<NativeAudioVisualizerProps>('LXAudioVisualizerView')
  : null

/**
 * 播放详情页音频可视化，对应桌面端 renderer/components/common/AudioVisualizer.vue。
 * 画布铺满屏幕宽度并贴住屏幕底部，高度占屏幕下半部分（50%），
 * 频谱柱最高只到封面下方区域。
 * iOS 数据来自 TrackPlayer 音频 Tap 里的 FFT 分析器，Android 来自软件音效 AudioProcessor。
 */
export default () => {
  const theme = useTheme()
  const isPlay = useIsPlay()
  const enable = useSettingValue('player.audioVisualization')
  // 被压栈页盖住（页面仍在窗口树里）/ 退后台/非 active 时停频谱 FFT 与 60fps 重绘
  const playDetailOnTop = usePlayDetailOnTop()
  const transitioning = useNavTransitioning()
  const appActive = useAppActive()
  // 【第 278 轮】渐入/渐出期间（暂停按下后的 3s 淡出、起播预约淡入）继续绘制，频谱柱随音量淡出/淡入
  const fadeActive = useVolumeFadeActive()

  if (!NativeAudioVisualizer || !enable) return null

  return (
    <View pointerEvents="none" style={styles.container}>
      <NativeAudioVisualizer
        style={styles.canvas}
        color={theme['c-primary-light-200-alpha-800']}
        active={(isPlay || fadeActive) && (playDetailOnTop || transitioning) && appActive}
      />
    </View>
  )
}

const styles = StyleSheet.create({
  container: {
    position: 'absolute',
    left: 0,
    right: 0,
    bottom: 0,
    width: '100%',
    height: '50%',
    zIndex: 0,
  },
  canvas: {
    position: 'absolute',
    left: 0,
    top: 0,
    right: 0,
    bottom: 0,
  },
})
