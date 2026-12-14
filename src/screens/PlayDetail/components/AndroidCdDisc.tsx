import { memo } from 'react'
import { Animated } from 'react-native'
import Svg, { Circle, Defs, G, Image as SvgImage, Mask } from 'react-native-svg'

/**
 * 安卓端 CD 碟片。
 *
 * iOS 走原生 LXHoleView（even-odd 遮罩挖中心孔）。安卓没有该原生组件，
 * 且 FastImage 的 borderRadius 在安卓不保证裁剪 → 此前封面以方形旋转、四个角
 * 戳出圆环（用户截图）。这里用 react-native-svg 画一张真正的碟片：
 *  - 用 Mask 把封面裁成「外圆减内孔」的圆环（封面绝不超出外圆，中心是真空心，透出背景）；
 *  - 外面再叠内外两圈描边（盘边 / 孔环）；
 *  - 整块 SVG 放进 Animated.View 做旋转 —— 遮罩/圆环都是同心圆，转起来就是绕圆环中心自转。
 *
 * 封面用 Svg 的 <Image> 直接按 URI 加载；底层先铺一块盘面色圆，图片加载失败时
 * 至少还显示一张纯色碟片，而不是空白。
 */
interface Props {
  size: number
  coverUrl: string
  /** 自转插值（0deg~360deg），由播放页的 spinValue 提供 */
  // eslint-disable-next-line @typescript-eslint/no-explicit-any
  spin: any
  /** 盘面底色 */
  plateColor: string
  /** 盘边 / 孔环描边色 */
  ringColor: string
  /** 内圈半透明染色 */
  tintColor: string
}

const HOLE_RATIO = 0.232 // 中心孔直径 / 碟片直径（与 iOS LXHoleView 的 holeRatio 同口径）
const TINT_RATIO = 0.4 // 内圈染色直径 / 碟片直径

export default memo(({ size, coverUrl, spin, plateColor, ringColor, tintColor }: Props) => {
  if (size <= 0) return null
  const R = size / 2
  const holeR = (size * HOLE_RATIO) / 2
  const tintR = (size * TINT_RATIO) / 2
  const band = Math.max(size * 0.018, 3)
  return (
    <Animated.View style={{ width: size, height: size, transform: [{ rotate: spin }] }}>
      <Svg width={size} height={size} viewBox={`0 0 ${size} ${size}`}>
        <Defs>
          <Mask id="cdMask" maskUnits="userSpaceOnUse" maskContentUnits="userSpaceOnUse">
            {/* 外圆（白=保留）+ 内圆（黑=挖掉）→ 圆环 */}
            <Circle cx={R} cy={R} r={R} fill="#FFFFFF" />
            <Circle cx={R} cy={R} r={holeR} fill="#000000" />
          </Mask>
        </Defs>
        <G mask="url(#cdMask)">
          {/* 盘面底（图片加载失败时的兜底）也放进遮罩组：这样中心孔对内层同样生效，
              孔里透出的是页面背景，而不是这层盘面色（之前中心发灰就是这个原因）。 */}
          <Circle cx={R} cy={R} r={R} fill={plateColor} />
          <SvgImage
            href={{ uri: coverUrl }}
            x={0}
            y={0}
            width={size}
            height={size}
            preserveAspectRatio="xMidYMid slice"
          />
          {/* 内圈半透明染色（压在封面上，和 iOS 的 tint 同观感） */}
          <Circle cx={R} cy={R} r={tintR} fill={tintColor} />
        </G>
        {/* 外圈盘边（粗）+ 外沿（细） */}
        <Circle cx={R} cy={R} r={R - band / 2} fill="none" stroke={plateColor} strokeWidth={band} />
        <Circle cx={R} cy={R} r={R - 0.5} fill="none" stroke={ringColor} strokeWidth={0.8} />
        {/* 中心孔环 */}
        <Circle cx={R} cy={R} r={holeR} fill="none" stroke={ringColor} strokeWidth={1.2} />
      </Svg>
    </Animated.View>
  )
})
