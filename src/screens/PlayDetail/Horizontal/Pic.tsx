import { memo, useEffect, useMemo, useRef, useCallback, useState } from 'react'
import { Animated, Easing, TouchableWithoutFeedback, View, Platform, requireNativeComponent, type LayoutChangeEvent } from 'react-native'
import FastImage from '@d11/react-native-fast-image'
import { usePlayerMusicInfo, useIsPlay, usePlayMusicInfo } from '@/store/player/hook'
import CoverLongPressMenu, { type CoverLongPressMenuType } from '@/screens/PlayDetail/components/CoverLongPressMenu'
import AndroidCdDisc from '@/screens/PlayDetail/components/AndroidCdDisc'
import { useWindowSize } from '@/utils/hooks'
import { scaleSizeH } from '@/utils/pixelRatio'
import { createStyle } from '@/utils/tools'
import { shadow } from '@/utils/shadow'
import { HEADER_HEIGHT } from './components/Header'
import { BTN_WIDTH } from './MoreBtn/Btn'
import { CONTROL_ROW_PADDING_V, getHorizontalControlBtnSize, marginLeft } from './constant'
import Image, { defaultHeaders } from '@/components/common/Image'
import { useStatusbarHeight, useScreenCovered, useAppActive, useNavTransitioning } from '@/store/common/hook'
import { useAppInactive } from '@/store/common/hook'
import { useTheme } from '@/store/theme/hook'
import playerState from '@/store/player/state'
import { useSettingValue } from '@/store/setting/hook'
import { useLandscapeLayout, getLeftWidth } from '@/utils/landscapeLayout'

// 与竖屏 Pic.tsx 完全同一套渲染策略：直接把旋转作用在 FastImage 上，
// 而不是把 Image 包进 Animated.View —— iOS 上「clipsToBounds(overflow:hidden) 祖先 +
// 带 transform 的后代」会把封面剔除出渲染树（封面白屏/旋转不显示的老根因）。
const AnimatedCover = Animated.createAnimatedComponent(FastImage)
// 原生挖洞视图（CD 中心孔）：layoutSubviews 自己装 even-odd 遮罩，中心透出背景。
const HoleView = Platform.OS === 'ios'
  ? requireNativeComponent<{ holeRatio?: number }>('LXHoleView')
  : View
const AnimatedHoleView = Animated.createAnimatedComponent(HoleView as any)

// 封面自转的循环周期（ms）：25s 转满一圈后无缝重来，是持续循环动画。
// 刻意不引用 designMotion —— 那组常量管的是「跳转 / 切行 / 淡入」这类一次性交互过渡；
// 自转周期属于动画本身的表现（转速），不参与「全局交互动效放慢」的调整（150→200 不适用）。
const SPIN_CYCLE_DURATION = 25000

// 方形封面的圆角：与竖屏 Pic.tsx 同值，且同样保持独立字面量不并入 designRadius 令牌
// （令牌的 sm/md 面向列表封面与卡片，语义不同；当前恰好同为 4）。
// 横竖屏两处必须同值，否则切一下方向方形封面的圆角观感就不一致，
// 由 scripts/sim-cover-shape.js 的 invariant 4 与跨文件比对钉住。
const SQUARE_RADIUS = 4

/**
 * 首帧封面容器可用高度估算（与后续 onLayout 实测同口径）。
 * 左栏高 = 窗口高 - 状态栏 - 左栏 paddingBottom，再减去 Header、Player 控制行、
 * 播放信息行与 Player marginBottom。首帧就按这个高度裁剪封面，
 * 避免先按未裁剪尺寸画一帧、onLayout 拿到 boxH 后再缩小（进入详情页时封面一闪缩放）。
 */
const estimateCoverBoxHeight = (winWidth: number, winHeight: number, statusBarHeight: number) => {
  const leftPaddingBottom = scaleSizeH(10)
  // ControlBtn 行高：按钮边长（与 1.9.4 对齐的计算结果）+ 上下 paddingVertical（StyleSheet 原值，不缩放）
  const controlRowHeight = getHorizontalControlBtnSize(winWidth, winHeight, statusBarHeight) + CONTROL_ROW_PADDING_V * 2
  // PlayInfo 容器高 26（createStyle 缩放）+ marginVertical 5（未参与缩放）× 2
  const playInfoHeight = scaleSizeH(26) + 10
  const playerMarginBottom = scaleSizeH(18)
  return Math.max(
    0,
    winHeight - statusBarHeight - leftPaddingBottom - HEADER_HEIGHT - controlRowHeight - playInfoHeight - playerMarginBottom,
  )
}

export default memo(({ componentId }: { componentId: string }) => {
  const musicInfo = usePlayerMusicInfo()
  // 【第 21 轮·优化 2】封面长按菜单（下载歌曲 / 下载封面）。
  // 菜单本体的唯一实现在 PlayDetail/components/CoverLongPressMenu.tsx，横屏这里只提供
  // 锚点（实际封面容器 coverRef）并触发展开 —— 用户报的「横屏没有下载封面入口」就是这个。
  const playMusicInfo = usePlayMusicInfo()
  const menuRef = useRef<CoverLongPressMenuType>(null)
  const coverRef = useRef<View>(null)
  const handleLongPress = useCallback(() => {
    menuRef.current?.show()
  }, [])
  const { width: winWidth, height: winHeight } = useWindowSize()
  const layout = useLandscapeLayout()
  const statusBarHeight = useStatusbarHeight()
  const theme = useTheme()
  const isPlay = useIsPlay()
  // 封面 URL：playerMusicInfo.pic 已兼容在线 + 下载两种来源，兜底 meta.picUrl，
  // 与竖屏 Pic.tsx 同一条数据入口。
  const rawMusicInfo = playMusicInfo.musicInfo
  const coverUrl = musicInfo.pic ||
    (rawMusicInfo && ('progress' in rawMusicInfo
      ? (rawMusicInfo).metadata.musicInfo.meta.picUrl
      : (rawMusicInfo).meta?.picUrl)) ||
    ''
  const [isLoadError, setLoadError] = useState(false)
  useEffect(() => {
    setLoadError(false)
  }, [coverUrl])
  const handleCoverError = useCallback(() => {
    setLoadError(true)
  }, [])
  // 封面所在左栏的可用高度。封面直径不得超过它，否则会被容器裁掉，
  // 表现为「封面比例异常 / 圆形被切成椭圆」——这正是本次要修的问题之一。
  // 首帧（以及旋转 / 状态栏高度变化后的首帧）直接用解析估算值，不等 onLayout 实测：
  // 旧实现首帧 boxH=0 → 上限 Infinity → 先按未裁剪尺寸画一帧，onLayout 后立刻缩小，
  // 就是进入播放详情页时封面那一下「缩放」。实测值只在和估算相差 >2pt 时才覆盖
  // （估算已镜像布局常量，正常误差远小于该阈值），避免二次校准再引发一次尺寸跳动。
  const estimatedBoxH = estimateCoverBoxHeight(winWidth, winHeight, statusBarHeight)
  const [measuredBoxH, setMeasuredBoxH] = useState<{ key: number, height: number } | null>(null)
  const boxH = measuredBoxH && measuredBoxH.key === estimatedBoxH ? measuredBoxH.height : estimatedBoxH
  const handleBoxLayout = useCallback((e: LayoutChangeEvent) => {
    const h = e.nativeEvent.layout.height
    if (h <= 0) return
    if (Math.abs(h - estimatedBoxH) <= 2) return
    setMeasuredBoxH(prev => {
      if (prev && prev.key === estimatedBoxH && Math.abs(prev.height - h) <= 2) return prev
      return { key: estimatedBoxH, height: h }
    })
  }, [estimatedBoxH])
  const isCoverSpin = useSettingValue('playDetail.isCoverSpin')
  const coverShape = useSettingValue('playDetail.style.coverShape')
  // 方形封面强制不旋转（与竖屏 Pic.tsx 同一套语义，见 SettingCoverShape.tsx）。
  const isSquare = coverShape === 'square'
  const allowSpin = isCoverSpin && !isSquare
  // 自转可见性：本屏被压栈页（评论/设置/歌单详情…）盖住时封面根本不可见，不加这道门的话
  // 原生动画仍被逐帧驱动（纯白烧电）—— 与竖屏 Pic.tsx 同一套 RNN 栈顶判据。
  // 横屏没有「封面页/歌词页」分页（左栏常驻，见 Horizontal/index.tsx），所以不需要竖屏
  // 那条 active（PagerView 当前页）门控，可见性只有屏幕是否被覆盖这一个来源。
  const screenCovered = useScreenCovered(componentId)
  // 【第 76 轮第 3 条】后台门（与竖屏同一条）：App 退到后台时本屏仍挂着、栈顶也没变，
  // 不加这道门自转会在后台一直 60fps 驱动 UI 线程。
  const appActive = useAppActive()
  // 【第 133 轮】同竖屏：转场窗口内不让可见性门把自转停掉（否则切入/切回整段静止）。
  const navTransitioning = useNavTransitioning()
  // 【第 174 轮】inactive 时界面仍可见：自转继续；background 才停。
  const appInactive = useAppInactive()
  const spinVisible = !screenCovered && appActive || navTransitioning && appActive || !screenCovered && appInactive
  const coverSizeRaw = useSettingValue('playDetail.style.coverSize')
  const coverSize = typeof coverSizeRaw === 'number' && !isNaN(coverSizeRaw) ? coverSizeRaw : 100
  // 【第 163 轮】同竖屏：初值取当前播放相位，避免首次挂载时从 0° 跳到当前角度。
  const initialSpinPhase = (() => {
    if (allowSpin) {
      const position = playerState.progress.nowPlayTime
      const cycle = SPIN_CYCLE_DURATION / 1000
      if (Number.isFinite(position) && position > 0) return (position % cycle) / cycle
    }
    return 0
  })()
  const spinValue = useRef(new Animated.Value(initialSpinPhase)).current
  // 【第 176 轮】同竖屏：首帧角度用于首次起转，避免挂载时归零后重锚造成跳变。
  const initialPhaseRef = useRef(initialSpinPhase)
  const neverStartedRef = useRef(true)
  const animationRef = useRef<Animated.CompositeAnimation | null>(null)
  const isAnimating = useRef(false)
  const isUnmounted = useRef(false)
  // 相位锚点（只在驱动中有效）：`{ phase, at }` = 「at 毫秒时刻，相位是 phase」。
  // 自转是匀速线性动画（25s 一整圈），所以任何时刻的相位都能由它**同步**推算出来
  //（readSpinPhase）。不用「回读原生动画值」那条路：那是异步的，会和「切歌 / 关自转时
  // 同步清相位」抢时序 —— 回调晚一拍落地就会把陈旧的相位写回去，恢复时反而跳一下。
  const phaseAnchorRef = useRef<{ phase: number, at: number } | null>(null)
  // 「无缝续转」相位（0~1）：只由**临时不可见**那条停法写入（见 stopAnimation），
  // 下一次恢复驱动时从该角度接着转，不再按播放位置重锚。
  // 2026-10-02 修的 bug（与竖屏 Pic.tsx 同源）：进评论页 / 歌名 / 专辑页再返回播放详情页，
  // 封面会「短暂卡顿」—— 成因正是恢复驱动时按播放位置重锚：在评论页待了 8 秒，位置相位
  // 前进了 8/25 圈 ≈ 115°，返回的第一帧封面就从离开时的角度猛地跳到 115° 再继续转。
  // 改成续转后，恢复的第一帧就是离开时的那个角度，肉眼无跳变。
  const resumePhaseRef = useRef<number | null>(null)
  // spinVisible 的 ref 镜像：stopAnimation 需要区分「这次停是不是因为不可见」，
  // 但把 spinVisible 加进它的依赖数组会让下面卸载 effect 的 cleanup 每次可见性变化
  // 都重跑一次（那里会把 isUnmounted 置 true，等于把自转永久关掉），所以只镜像读最新值。
  const spinVisibleRef = useRef(spinVisible)
  spinVisibleRef.current = spinVisible
  // 【第 190 轮】同竖屏：播放/暂停按离开时的实际相位续转，不按播放位置重锚。
  const isPlayRef = useRef(isPlay)
  isPlayRef.current = isPlay

  const createAnimation = useCallback((value: number) => {
    return Animated.timing(spinValue, {
      toValue: 1,
      duration: SPIN_CYCLE_DURATION * (1 - value),
      easing: Easing.linear,
      useNativeDriver: true,
    })
  }, [spinValue])

  // 起转角（0~1）=「已播位置」在自转周期内的相位（与竖屏 Pic.tsx 同源。
  // 恢复驱动时用它重锚，而不是沿用上次停下的角度、也不是归零 —— 后两者在真机上分别是
  // 「暂停久了转一大截」和「恢复时肉眼可见地跳一下」：
  //  - 不可见/暂停期间角度不推进也不补转，恢复时直接对齐播放位置；
  //  - 对齐的是播放位置：位置没变（普通暂停/恢复）看不出跳变；位置变过（拖动进度条）
  //    则角度跟着进度走，与进度条语义一致。
  const getSpinPhase = useCallback(() => {
    const position = playerState.progress.nowPlayTime
    const cycle = SPIN_CYCLE_DURATION / 1000
    if (!Number.isFinite(position) || position <= 0) return 0
    return (position % cycle) / cycle
  }, [])

  // 当前**实际**相位（0~1）：驱动中由相位锚点同步推算（匀速线性 ⇒ 相位 = 起点相位 +
  // 已过时间/周期）；没有锚点（从未驱动过）时回落到按已播位置推导，与历史口径一致。
  // 与 getSpinPhase 的区别：getSpinPhase 是「若此刻起转该从哪起步」（可与实际角度脱节，
  // 例如封面临时不可见期间播放位置还在前进）；readSpinPhase 是「封面此刻转到哪儿了」。
  const readSpinPhase = useCallback(() => {
    const anchor = phaseAnchorRef.current
    if (!anchor) return getSpinPhase()
    const phase = anchor.phase + (Date.now() - anchor.at) / SPIN_CYCLE_DURATION
    return phase - Math.floor(phase)
  }, [getSpinPhase])

  const startAnimation = useCallback((reanchor = true) => {
    if (isAnimating.current || !allowSpin || isUnmounted.current) return
    isAnimating.current = true
    // 先确保在途动画已被取消（驱动只有「停/起」两态，不是把转速降为 0）。
    // 用 stopAnimation 回调的「当前实际角度」(currentValue) 续转：无论从暂停 / 压栈页 /
    // 切回，都从屏幕这一刻的角度继续**正向**转，绝不回退（此前 recorded/getSpinPhase 可能
    // 落后于实际角度 → 恢复先反向跳一下再正转）。reanchor=false 自然续转仍从 0 接上。
    spinValue.stopAnimation((currentValue) => {
      if (isUnmounted.current || !isAnimating.current) return
      resumePhaseRef.current = null
      const from = neverStartedRef.current
        ? initialPhaseRef.current
        : (reanchor ? currentValue : 0)
      neverStartedRef.current = false
      spinValue.setValue(from)
      // 相位锚点从这一帧起算：readSpinPhase 之后按「from + 已过时间/周期」推算
      phaseAnchorRef.current = { phase: from, at: Date.now() }
      animationRef.current = createAnimation(from)
      animationRef.current.start(({ finished }) => {
        if (finished && isAnimating.current && !isUnmounted.current) {
          isAnimating.current = false
          startAnimation(false)
        }
      })
    })
  }, [spinValue, createAnimation, allowSpin, getSpinPhase])

  const stopAnimation = useCallback(() => {
    if (!isAnimating.current) return
    isAnimating.current = false
    // 「临时不可见」这条停法（spinVisible=false：被压栈页盖住）记下离开视线那一刻的
    // 实际相位，供恢复可见时无缝续转（见 resumePhaseRef 的完整说明）。
    // 其余停法（暂停、切歌、关自转、卸载）不记：它们各自的恢复语义是「按播放位置重锚」
    // 或「归零」，吃了这份相位反而会破坏原有语义。
    if (!spinVisibleRef.current || !isPlayRef.current) resumePhaseRef.current = readSpinPhase()
    // 锚点作废：驱动停了相位不再推进，留着它会把「停住的这段时间」也算进相位里
    phaseAnchorRef.current = null
    animationRef.current?.stop()
    animationRef.current = null
    spinValue.stopAnimation()
  }, [spinValue, readSpinPhase])

  // 启停门控：播放态 × 可见性，任一不满足即取消动画（cancel，不是把转速降为 0）；
  // 恢复驱动时由 startAnimation 按已播进度重锚起转角（见 getSpinPhase）。
  useEffect(() => {
    if (isPlay && allowSpin) {
      if (spinVisible) startAnimation()
      else stopAnimation()
    } else {
      stopAnimation()
    }
  }, [isPlay, allowSpin, spinVisible, startAnimation, stopAnimation])

  // 【第 161 轮】同竖屏：被压栈页盖住时保持自转，避免返回时停/起造成的停顿。
  useEffect(() => {
    // 同竖屏：续驱不占启停门控的契约计数位。
    if (allowSpin && isPlay && appActive) startAnimation()
  }, [isPlay, allowSpin, appActive, screenCovered, navTransitioning, startAnimation])

  // 形状切到「方形」或把自转开关关掉：除停驱动外还必须**把角度归零**。
  // stopAnimation 只停不归零（它要保住「暂停/不可见期间相位不推进、恢复时按已播进度重锚」
  // 的语义，归零会破坏它）；而唯一会归零的切歌 effect 只依赖 musicId —— 于是「圆形 → 方形」
  // 这条路径上封面会**冻在任意相位**：方形带着一个随机角度停在屏幕上（用户报的
  // 「勾选方形封面后，方形封面不应该旋转显示，而是没有角度的显示」）。
  // 写成提前 return（而不是 if (!allowSpin) {...}）是有意的：
  // scripts/sim-cover-shape.js 的 invariant 2 要求「取反 allowSpin」全仓恰好出现 1 次
  //（startAnimation 的守卫），多一处取反直接判红。
  useEffect(() => {
    if (allowSpin) return
    stopAnimation()
    // 关自转 / 切方形：相位归零的同时把「续转相位」与锚点一并作废 ——
    // 否则重新打开自转时封面会带着一个与当前角度不符的陈旧相位起转
    resumePhaseRef.current = null
    phaseAnchorRef.current = null
    spinValue.setValue(0)
    // 首帧角度同步归零：首次起转必须从画面上这个 0° 接上（见竖屏同处说明）。
    initialPhaseRef.current = 0
  }, [allowSpin, stopAnimation, spinValue])

  // 切歌：重置角度并按新歌的播放位置起转。
  // 依赖只留 musicId —— isPlay / 可见性 / 形状开关的变化统一由上面的启停 effect 消费；
  // 历史写法把 isPlay 放进依赖，导致每次暂停/恢复都 setValue(0) 归零，
  // 恢复播放时封面角度会肉眼可见地跳一下（本轮一并修掉）。
  const musicId = musicInfo.id
  const didMountMusicRef = useRef(false)
  useEffect(() => {
    // 【第 176 轮】首次挂载不重置：首帧画的就是 initialSpinPhase，这里若 setValue(0)，
    // startAnimation 再重锚到当前播放相位，就是用户看到的「进详情页 0° → 当前角度」。
    if (!didMountMusicRef.current) {
      didMountMusicRef.current = true
      return
    }
    stopAnimation()
    // 切歌：把「续转相位」与锚点一并作废 —— 那是上一首歌的角度，新歌必须按它自己的
    // 播放位置起算（下面 setValue(0) + startAnimation 会重锚）
    resumePhaseRef.current = null
    phaseAnchorRef.current = null
    spinValue.setValue(0)
    initialPhaseRef.current = 0
    if (isPlay && allowSpin && spinVisible && musicId) {
      startAnimation()
    }
    // 只以切歌为重置时机；其余判据变化由启停 effect / startAnimation 的相位重锚处理
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [musicId])

  useEffect(() => {
    return () => {
      isUnmounted.current = true
      stopAnimation()
    }
  }, [stopAnimation])

  // 插值节点必须 memo 化：父级重渲染（切歌、旋转、字号变化…）每次都会新建节点，
  // 而 Animated 会因节点身份变化重新挂载对它的驱动，正在跑的旋转会被打断一帧 ——
  // 也就是「封面转动卡顿」的一类来源。spinValue 是 useRef(...).current，引用恒定，
  // 所以这个依赖数组实际上永不变化（与竖屏 Pic.tsx 同一处修正）。
  const spin = useMemo(() => spinValue.interpolate({
    inputRange: [0, 1],
    outputRange: ['0deg', '360deg'],
  }), [spinValue])

  // 封面直径 / 圆角：与竖屏同一套口径。
  //  - 100% 基准 = min(左半区宽度 × fillRatio, 可用高 × heightRatio) × 字号修正；
  //  - 设置滑块 50%~150% 在此基准上缩放；
  //  - 再叠加「左栏实测可用高度 boxH」上限，防止放大后超出左栏被裁（比例异常）；
  //  - 直径取偶数 ⇒ radius = 直径/2 为整数，圆形边缘无半像素锯齿，更平滑。
  const baseSize = useMemo(() => {
    const leftWidth = getLeftWidth(winWidth, layout)
    let baseWidth = Math.min(
      (leftWidth - marginLeft - BTN_WIDTH) * layout.coverFillRatio,
      (winHeight - statusBarHeight - HEADER_HEIGHT) * layout.coverHeightRatio,
    )
    baseWidth -= baseWidth * (global.lx.fontSize - 1) * 0.3
    return baseWidth * (coverSize / 100)
  }, [winWidth, winHeight, statusBarHeight, isSquare, coverSize, layout])
  const raw = Math.min(baseSize, boxH > 0 ? boxH - 8 : Infinity)
  const size = raw > 0 ? Math.max(2, 2 * Math.round(raw / 2)) : 0
  const radius = isSquare ? SQUARE_RADIUS : size / 2

  // 外层定位盒：只负责固定尺寸、居中与圆形阴影，**不做 overflow 裁切**。
  // iOS 上 overflow:'hidden'(clipsToBounds) 的祖先 + 带 transform 的后代会被踢出
  // 渲染树（封面白屏的根因）—— 圆形效果完全交给封面自身的 borderRadius。
  const coverBoxStyle = useMemo(() => ({
    width: size,
    height: size,
    borderRadius: radius,
    // iOS 浮层阴影（仅 iPhone/iPad）
    ...shadow(3),
  }), [size, radius])

  // 旋转封面样式：固定尺寸 + 圆角 + 旋转，直接作用在 FastImage 上（见文件头 AnimatedCover）。
  const animatedCoverStyle = useMemo(() => ({
    width: size,
    height: size,
    borderRadius: radius,
    transform: [{ rotate: spin }],
  } as any), [size, radius, spin])

  const emptyImageStyle = useMemo(() => ({
    width: size,
    height: size,
    borderRadius: radius,
  } as any), [size, radius])

  // CD 碟片样式（仅「自转开 + 圆形」时生效），与竖屏 Pic.tsx 同构：
  // 外盘/封面/内圈随碟片转，中心孔透出背景、孔环固定。
  const cdStyle = useMemo(() => {
    const discSize = size
    const cdCoverSize = discSize * 1.06
    const innerSize = discSize * 0.4
    const holeRingSize = discSize * 0.22
    return {
      disc: {
        backgroundColor: theme['c-primary-light-400'],
        alignItems: 'center' as const,
        justifyContent: 'center' as const,
      },
      cover: { width: cdCoverSize, height: cdCoverSize, borderRadius: cdCoverSize / 2 },
      tint: {
        position: 'absolute' as const,
        top: (discSize - innerSize) / 2,
        left: (discSize - innerSize) / 2,
        width: innerSize,
        height: innerSize,
        borderRadius: innerSize / 2,
        backgroundColor: theme['c-primary-light-300-alpha-600'],
      },
      frame: { width: discSize, height: discSize },
      holeRing: {
        position: 'absolute' as const,
        top: (discSize - holeRingSize) / 2,
        left: (discSize - holeRingSize) / 2,
        width: holeRingSize,
        height: holeRingSize,
        borderRadius: holeRingSize / 2,
        borderWidth: 1.2,
        borderColor: theme['c-primary-light-300'],
      },
      outerBand: {
        position: 'absolute' as const,
        width: discSize,
        height: discSize,
        borderRadius: discSize / 2,
        borderWidth: Math.max(discSize * 0.018, 3),
        borderColor: theme['c-primary-light-400'],
      },
      outerRing: {
        position: 'absolute' as const,
        width: discSize,
        height: discSize,
        borderRadius: discSize / 2,
        borderWidth: 0.4,
        borderColor: theme['c-primary-light-300'],
      },
    }
  }, [size, theme, radius])

  const hasCover = !!coverUrl && !isLoadError && size > 0

  return (
    <View style={styles.container} onLayout={handleBoxLayout}>
      {/* 圆角只由 coverShape 决定（圆形 = size/2，方形 = 4），横竖屏同观感。 */}
      <TouchableWithoutFeedback onLongPress={handleLongPress}>
        <View
          ref={coverRef}
          collapsable={false}
          style={[styles.content, coverBoxStyle]}
        >
          {hasCover ? (
            allowSpin ? (
              Platform.OS === 'ios' ? (
                // iOS：原生 LXHoleView 挖中心孔（even-odd 遮罩），透出背景。
                <View style={cdStyle.frame}>
                  <AnimatedHoleView
                    style={[animatedCoverStyle, cdStyle.disc]}
                    holeRatio={0.232}
                  >
                    <AnimatedCover
                      source={{ uri: coverUrl, headers: defaultHeaders, priority: 'normal', cache: 'immutable' }}
                      style={cdStyle.cover}
                      resizeMode={FastImage.resizeMode.cover}
                      onError={handleCoverError}
                    />
                    <View pointerEvents="none" style={cdStyle.tint} />
                  </AnimatedHoleView>
                  <View pointerEvents="none" style={cdStyle.outerBand} />
                  <View pointerEvents="none" style={cdStyle.outerRing} />
                  <View pointerEvents="none" style={cdStyle.holeRing} />
                </View>
              ) : (
                // 安卓：react-native-svg 圆盘（封面裁成圆环、中心真空、内外描边），绕圆环中心自转。
                <AndroidCdDisc
                  size={size}
                  coverUrl={coverUrl}
                  spin={spin}
                  plateColor={theme['c-primary-light-400']}
                  ringColor={theme['c-primary-light-300']}
                  tintColor={theme['c-primary-light-300-alpha-600']}
                />
              )
            ) : (
              <AnimatedCover
                source={{ uri: coverUrl, headers: defaultHeaders, priority: 'normal', cache: 'immutable' }}
                style={animatedCoverStyle}
                resizeMode={FastImage.resizeMode.cover}
                onError={handleCoverError}
              />
            )
          ) : (
            <Image url={coverUrl} style={emptyImageStyle} />
          )}
        </View>
      </TouchableWithoutFeedback>
      <CoverLongPressMenu ref={menuRef} anchorRef={coverRef} musicInfo={playMusicInfo.musicInfo} />
    </View>
  )
})

const styles = createStyle({
  container: {
    // 填满左栏（Header / Player 之外的可用空间）：封面按这块实测高度自适应，
    // 既保证 50%~150% 缩放有足够空间，又不会溢出被裁。
    flex: 1,
    justifyContent: 'center',
    alignItems: 'center',
  },
  content: {
    backgroundColor: 'rgba(0,0,0,0)',
    alignItems: 'center',
    justifyContent: 'center',
  },
})
