import { StyleSheet, TouchableOpacity, View } from 'react-native'
import { Icon } from '@/components/common/Icon'
import { useTheme } from '@/store/theme/hook'
// import { useIsPlay } from '@/store/player/hook'
import { playNext, playPrev, togglePlay } from '@/core/player/player'
// import { scaleSizeW } from '@/utils/pixelRatio'
import { useIsPlay } from '@/store/player/hook'
import { useWindowSize } from '@/utils/hooks'
import { useStatusbarHeight } from '@/store/common/hook'
import { CONTROL_ROW_PADDING_V, getHorizontalControlBtnSize } from '../constant'
import { useButtonRadius } from '@/utils/buttonRadius'

// const WIDTH = scaleSizeW(48)

const PrevBtn = ({ size }: { size: number }) => {
  const theme = useTheme()
  const buttonRadius = useButtonRadius()
  const handlePlayPrev = () => {
    void playPrev()
  }
  return (
    <TouchableOpacity
      style={[{ ...styles.cotrolBtn, width: size, height: size }, { borderRadius: buttonRadius(size) /* 「按钮圆角」：按钮自身边长 = size（按容器高/宽动态计算的正方形控制键） */ }]}
      activeOpacity={0.5}
      onPress={handlePlayPrev}
    >
      <Icon name="prevMusic" color={theme['c-button-font']} rawSize={size * 0.7} />
    </TouchableOpacity>
  )
}
const NextBtn = ({ size }: { size: number }) => {
  const theme = useTheme()
  const buttonRadius = useButtonRadius()
  const handlePlayNext = () => {
    void playNext()
  }
  return (
    <TouchableOpacity
      style={[{ ...styles.cotrolBtn, width: size, height: size }, { borderRadius: buttonRadius(size) /* 「按钮圆角」：按钮自身边长 = size（按容器高/宽动态计算的正方形控制键） */ }]}
      activeOpacity={0.5}
      onPress={handlePlayNext}
    >
      <Icon name="nextMusic" color={theme['c-button-font']} rawSize={size * 0.7} />
    </TouchableOpacity>
  )
}

const TogglePlayBtn = ({ size }: { size: number }) => {
  const theme = useTheme()
  const isPlay = useIsPlay()
  const buttonRadius = useButtonRadius()
  return (
    <TouchableOpacity
      style={[{ ...styles.cotrolBtn, width: size, height: size }, { borderRadius: buttonRadius(size) /* 「按钮圆角」：按钮自身边长 = size（按容器高/宽动态计算的正方形控制键） */ }]}
      activeOpacity={0.5}
      onPress={togglePlay}
    >
      <Icon name={isPlay ? 'pause' : 'play'} color={theme['c-button-font']} rawSize={size * 0.7} />
    </TouchableOpacity>
  )
}

export default () => {
  const { width: winWidth, height: winHeight } = useWindowSize()
  const statusBarHeight = useStatusbarHeight()
  // 严格按 lx-music-mobile-1.9.4-master 横屏控制按钮口径计算边长（含高度/宽度双约束与下限）
  const size = getHorizontalControlBtnSize(winWidth, winHeight, statusBarHeight)
  return (
    <View style={{ ...styles.content, gap: size * 0.5 }}>
      <PrevBtn size={size} />
      <TogglePlayBtn size={size} />
      <NextBtn size={size} />
    </View>
  )
}

const styles = StyleSheet.create({
  content: {
    flexGrow: 1,
    flexShrink: 1,
    flexDirection: 'row',
    paddingVertical: CONTROL_ROW_PADDING_V,
    gap: 22,
    // backgroundColor: 'rgba(0,0,0,0.1)',
    alignItems: 'center',
    justifyContent: 'center',
  },
  cotrolBtn: {
    justifyContent: 'center',
    alignItems: 'center',

    // backgroundColor: '#ccc',
    // marginLeft: 10,
  },
})
