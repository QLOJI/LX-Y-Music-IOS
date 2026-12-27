import { memo, useMemo, useEffect, useLayoutEffect, useRef, useCallback, useState } from 'react'
import {
  View,
  FlatList,
  type FlatListProps,
  type LayoutChangeEvent,
  type NativeScrollEvent,
  type NativeSyntheticEvent,
  TouchableOpacity,
  PanResponder,
  Animated,
  Easing,
} from 'react-native'
// import { useLayout } from '@/utils/hooks'
import { type Line, useLrcPlay, useLrcSet, useLrcWordsMap, anchorLyric as lrcAnchorToTime, findLineIndexByTime } from '@/plugins/lyric'
import type { LxLyricWord } from '@/plugins/lxLyricPlayer'
import { getPosition } from '@/plugins/player'
import { LyricScrollLayout } from '@/utils/lyricScroll'
import { audioClock } from '@/core/player/audioClock'
import { createStyle } from '@/utils/tools'
import { scrollToRaf } from '@/utils/scroll'
import { updateSetting } from '@/core/common'
import { useTheme } from '@/store/theme/hook'
import { useSettingValue } from '@/store/setting/hook'
import { useIsPlay } from '@/store/player/hook'
import { useAppActive, useComponentIds, useNavReturning } from '@/store/common/hook'
import { COMPONENT_IDS } from '@/config/constant'
import { AnimatedColorText } from '@/components/common/Text'
import { setSpText } from '@/utils/pixelRatio'
import settingState from '@/store/setting/state'
import playerState from '@/store/player/state'
import { useWindowSize } from '@/utils/hooks'
import KaraokeLyric from '@/screens/PlayDetail/components/KaraokeLyric'
import PlayLine, { type PlayLineType } from '@/screens/PlayDetail/components/PlayLine'
// 播放页动效时长的统一来源（数值与背景见 lyricAnimation.ts）；
// 例外：大歌词「换行停留」时长按需求 #1 直接对齐 REF 参考工程，以本文件下方的
// LINE_CHANGE_HOLD_MS 定义（原因见其注释）；「换行滑动」时长已收口回 lyricAnimation
// 的 RETURN_TO_ACTIVE_MS —— 小歌词的停手回位复用的就是它，必须同源。
import { IDLE_RETURN_MS, LINE_CHANGE_HOLD_MS, LYRIC_DOUBLE_TAP_MS, LINE_ZOOM_MS, OVERLAY_FADE_MS, RETURN_TO_ACTIVE_MS, easeInOutSine } from '@/screens/PlayDetail/lyricAnimation'
// import { screenkeepAwake } from '@/utils/nativeModules/utils'
// import { log } from '@/utils/log'
// import { toast } from '@/utils/tools'

type FlatListType = FlatListProps<Line>

// 大歌词手动定位：拖动超过这么多 pt 才显示定位浮层。
// 横向翻页会被外层 PagerView 抢走手势，那时列表只收到 beginDrag / endDrag（位移为 0），
// 不该为此闪一个空浮层出来。（与小歌词 MiniLyric 的 OVERLAY_SHOW_MOVE 同值同义。）
const OVERLAY_SHOW_MOVE = 2

// 手动定位期间，浮层的几何快照（逐行行高）多久重推一次（2026-10-13 第 73 轮）。
// 取 100ms：≈10Hz，比拖动中「新行被渲染并测量」的节奏快得多（一屏就能渲染完一批），
// 又远低于一帧的预算（getLineHeights 是 O(行数) 的数组构造 + 一次 setState）。
// 详见 handleScroll 里的重推点。
const PLAY_LINE_LAYOUT_REFRESH_MS = 100

// }

interface LineProps {
  line: Line
  lineNum: number
  activeLine: number
  onLayout: (lineNum: number, height: number, width: number, isActive: boolean) => void
  onPress: (index: number) => void
  isSmallWindow?: boolean
  wordsByIndex: ReadonlyArray<LxLyricWord[] | null>
  /** 【第 173 轮】歌词页是否为当前页：隐藏页不跑逐字 rAF（不可见，纯耗电）。 */
  pageActive: boolean
  /** 【第 177 轮】详情页是否在栈顶（或正在返回）：被评论/设置盖住时停逐字 rAF。 */
  pageOnTop: boolean
  /** 【第 175 轮】歌词文本框宽度（用于对齐边锚定的缩放补偿）。 */
  lineWidth: number
}
const LrcLine = memo(
  ({ line, lineNum, activeLine, onLayout, onPress, isSmallWindow, wordsByIndex, pageActive, pageOnTop, lineWidth }: LineProps) => {
    const theme = useTheme()
    const lrcFontSize = useSettingValue('playDetail.vertical.style.lrcFontSize')
    const textAlign = useSettingValue('playDetail.style.align')
    const isActive = activeLine == lineNum
    // 【第 171 轮】当前播放行缩放（1.0~1.5）：只动 transform，不改字号/行高/换行，
    // 因此列表的累计高度与居中定位完全不变；缩放围绕行视图中心，位置固定在中间。
    // 换行时新旧两行同时过渡，时长与换行滑动同源（RETURN_TO_ACTIVE_MS），观感一致。
    const lrcZoomSetting = useSettingValue('playDetail.vertical.style.lrcZoom')
    const zoom = Math.min(150, Math.max(100, lrcZoomSetting)) / 100
    const lineScale = useRef(new Animated.Value(isActive ? zoom : 1)).current
    // 【第 172 轮】目标值没变就不启动动画：歌词装载时几百行同时挂载，旧写法会给每一行
    // 起一次 Animated.timing（toValue 与初值相同），把歌词加载/首屏拖慢。
    const appliedScaleRef = useRef(isActive ? zoom : 1)
    useEffect(() => {
      const target = isActive ? zoom : 1
      if (appliedScaleRef.current === target) return
      appliedScaleRef.current = target
      Animated.timing(lineScale, {
        toValue: target,
        duration: LINE_ZOOM_MS,
        // 260ms 不变；曲线与换行滑行同为 easeInOutSine：起步/收尾的加速度更柔，
        // 不再是 cubic 那种中段突然加速的「生硬」感。
        easing: Easing.inOut(Easing.sin),
        useNativeDriver: true,
      }).start()
    }, [isActive, zoom, lineScale])
    // 【第 190 轮】换行边界 = 实测文本宽度（lineWidth，渲染侧按设备实宽传入）。
    // 激活行要放大到 zoom 倍：文本块先按 lineWidth/zoom 排版，超出就自动换行，
    // 缩放后正好铺满 lineWidth，两端不会再被屏幕裁掉。非激活行按原宽排版。
    const alignmentSign = textAlign === 'left' ? 1 : textAlign === 'right' ? -1 : 0
    const blockWidth = lineWidth > 0 ? (isActive && zoom > 1 ? lineWidth / zoom : lineWidth) : 0
    // 缩放锚点跟随对齐：居左锚左缘、居右锚右缘、居中锚中心。块宽变了，补偿量也要按块宽算。
    // 激活行：块宽 W/zoom，缩放后右/左缘补回 (W/zoom*s − W)/2（s=zoom 时为 0）。
    // 非激活行：可能是刚退场的行，仍在 zoom→1 的回缩动画里，沿用原全宽补偿避免右/左缘瞬间露边。
    const lineShift = useMemo(() => {
      if (!alignmentSign || lineWidth <= 0) return null
      if (isActive && zoom > 1) {
        return lineScale.interpolate({
          inputRange: [1, zoom],
          outputRange: [alignmentSign * (lineWidth / zoom - lineWidth) / 2, 0],
        })
      }
      return lineScale.interpolate({
        inputRange: [1, 1.5],
        outputRange: [0, alignmentSign * lineWidth * 0.25],
      })
    }, [lineScale, lineWidth, alignmentSign, isActive, zoom])
    const lineTransform = lineShift
      ? [{ translateX: lineShift }, { scale: lineScale }]
      : [{ scale: lineScale }]
    const size = lrcFontSize / 10
    const lineHeight = setSpText(size) * 1.3
    // 有逐字时间轴的行始终用卡拉OK渲染器（非激活时静态显示未播放颜色）：
    // 嵌套 Text 与纯文本的换行断点不同，若激活时才切换渲染器，行高会在切行瞬间突变，
    // 造成抖动且实测高度与累计偏移基准不一致、高亮行偏离中心。
    const words = wordsByIndex[lineNum] ?? null

    const colors = useMemo(() => {
      return isActive
        ? ([theme.isDark ? theme['c-font'] : theme['c-primary-font-active'], theme['c-primary-alpha-200'], 1] as const)
        // 非激活行透明度 0.8 → 0.6：对齐 REF 『非激活 0.6 → 激活 1』的落差。
        // 0.8→1 的差太小，叠加 200ms 淡入后几乎看不出过渡，等于没做柔性切换。
        : ([theme['c-450'], theme['c-400'], 0.6] as const)
    }, [isActive, theme])

    // 行布局（字号/字重/行高）与激活状态解耦：激活行仅靠颜色高亮，不再放大加粗。
    // 否则切行瞬间文字变宽 → 换行数变化 → 行高突变，FlatList 重布局 + 回正滚动叠加
    // 造成「换行时抖动」，且激活/非激活两套高度基准不一致会让高亮行偏离居中位置。
    // 仍上报 isActive 供 LyricScrollLayout 记录（激活高度现恒等于非激活高度，两套基准天然一致）。
    const handleLayout = ({ nativeEvent }: LayoutChangeEvent) => {
      onLayout(lineNum, nativeEvent.layout.height, nativeEvent.layout.width, isActive)
    }

    const handlePress = useCallback(() => {
      onPress(lineNum)
    }, [onPress, lineNum])

    return (
      <TouchableOpacity
        activeOpacity={0.7}
        onPress={handlePress}
        accessibilityRole="button"
        accessibilityLabel={line.text || undefined}
      >
        <View style={[styles.line, isSmallWindow && { paddingTop: 6, paddingBottom: 6 }]} onLayout={handleLayout}>
          <Animated.View style={[
            { transform: lineTransform, alignSelf: 'center' },
            blockWidth > 0 ? { width: blockWidth } : null,
          ]}>
          {words
            ? (
              <KaraokeLyric
                style={{
                  ...styles.lineText,
                  textAlign,
                  lineHeight,
                  fontWeight: '400',
                  opacity: colors[2],
                }}
                words={words}
                lineTime={line.time}
                size={size}
                isActive={isActive && pageActive && pageOnTop}
                playedColor={colors[0]}
                inactiveColor={theme['c-450']}
              />
              )
            : (
              <AnimatedColorText
                style={{
                  ...styles.lineText,
                  textAlign,
                  lineHeight,
                  fontWeight: '400',
                }}
                textBreakStrategy="simple"
                color={colors[0]}
                opacity={colors[2]}
                size={size}
                // 颜色瞬时 + 透明度 200ms 淡入：原先 duration={0} 让颜色与透明度都走 1ms
                // 伪瞬时，高亮切换毫无过渡，是「生硬」的直接来源（对齐 REF 的柔软形态）。
                // 颜色仍即时（colorDuration=0），高亮行不会滞后；放慢的只有透明度。
                // 两个动画节点必须同为 useNativeDriver:true，混用会 Fatal（见 Text.tsx 注释）。
                duration={OVERLAY_FADE_MS}
                colorDuration={0}
              >
                {line.text}
              </AnimatedColorText>
              )}
          {line.extendedLyrics.map((lrc, index) => {
            return (
              <AnimatedColorText
                style={{
                  ...styles.lineTranslationText,
                  textAlign,
                  lineHeight: lineHeight * 0.8,
                  ...(isSmallWindow && { paddingTop: 2 }),
                }}
                textBreakStrategy="simple"
                key={index}
                color={colors[1]}
                opacity={colors[2]}
                size={size * 0.8}
                duration={OVERLAY_FADE_MS}
                colorDuration={0}
              >
                {lrc}
              </AnimatedColorText>
            )
          })}
          </Animated.View>
        </View>
      </TouchableOpacity>
    )
  },
  (prevProps, nextProps) => {
    return (
      prevProps.line === nextProps.line &&
      prevProps.activeLine != nextProps.lineNum &&
      nextProps.activeLine != nextProps.lineNum &&
      prevProps.onPress === nextProps.onPress &&
      prevProps.wordsByIndex === nextProps.wordsByIndex &&
      // onLayout 引用稳定（useCallback），无需比较；isSmallWindow 变化时必须放行更新，
      // 否则小屏/大屏切换后行内边距不刷新。
      prevProps.isSmallWindow === nextProps.isSmallWindow &&
      // 【第 173 轮】页面可见性变化必须放行：否则隐藏/显示时无法启停逐字 rAF。
      prevProps.pageActive === nextProps.pageActive &&
      // 【第 271 轮】被压栈页盖住（pageOnTop 翻转）必须放行当前行，才能停掉逐字 rAF；
      // 非活跃行不受影响、无需放行。
      (prevProps.pageOnTop === nextProps.pageOnTop ||
        (prevProps.activeLine != nextProps.lineNum && nextProps.activeLine != nextProps.lineNum)) &&
      prevProps.lineWidth === nextProps.lineWidth
    )
  },
)

export default ({ active = true, pagerHeight = 0 }: { active?: boolean, pagerHeight?: number }) => {
  const lyricLines = useLrcSet()
  const { line: engineLine } = useLrcPlay()
  // 播放态（暂停/停止即 false）：给下面的「每帧连续滚动循环」加门控用。
  // 暂停时音频时钟不再推进，循环体只会逐帧算不出变化而早退，但 rAF 仍每帧被
  // CADisplayLink 唤醒（120Hz 解锁后成本翻倍）——只冻结时间不停帧，省不掉这份开销。
  const isPlay = useIsPlay()
  // 【第 198 轮】暂停态订阅进度：冷启动恢复时引擎行可能还是 0，只在进度事件到达后
  // 才能知道当前行；歌词页即使在屏幕外也要跟着进度把列表滚到正确位置。
  const [pausedPosition, setPausedPosition] = useState(() => playerState.progress.nowPlayTime)
  useEffect(() => {
    if (isPlay) return
    setPausedPosition(playerState.progress.nowPlayTime)
    const handlePausedProgress = (progress: { nowPlayTime: number }) => {
      setPausedPosition(progress.nowPlayTime)
    }
    global.state_event.on('playProgressChanged', handlePausedProgress)
    return () => {
      global.state_event.off('playProgressChanged', handlePausedProgress)
    }
  }, [isPlay])
  // 【第 202 轮】与大/小歌词同口径：暂停态（尤其冷启动）优先用进度条推导当前行。
  // 此前大歌词的初始 active 仍然直接用引擎行：引擎还停在 0 时，切页首帧先高亮第 0 行，
  // 激活后 activity effect 又把它改成当前行 —— 用户看到「闪一下开头 + 字体缩放动画」。
  // 这里让 line 在首次渲染时就是进度条对应的行，激活前后同值，不再重放缩放。
  const line = useMemo(() => {
    // 暂停态完全以进度条为准：引擎行会随进入/返回详情页的重锚而变化，
    // 拿它当暂停行会让大歌词跟着上下跳；进度条在暂停时是稳定值。
    if (isPlay) return engineLine
    if (!(pausedPosition > 0) || !lyricLines.length) return engineLine
    const fromProgress = findLineIndexByTime(lyricLines, pausedPosition * 1000)
    return fromProgress >= 0 ? fromProgress : engineLine
  }, [engineLine, isPlay, pausedPosition, lyricLines])
  // 前台门：退后台 / 锁屏 / 控制中心时界面不可见，每帧滚动循环没有意义。
  // 本 App 有后台音频、进程常驻，不加这道门 120Hz 的 scrollToOffset 会在后台一直跑。
  const appActive = useAppActive()
  // 歌词页可见性（与横屏 Horizontal/Lyric.tsx 同一判据）：本组件没有 componentId 入参，
  // 改用 RNN 组件栈的栈顶名字判断——componentIds 自栈底到栈顶，栈顶是 playDetail（本播放页）
  // 才说明歌词页真的在前台；被评论页 / 设置页 / 歌单详情等压栈覆盖（栈顶换名）时不可见。
  // 用途同横屏：不可见时停掉下面的每帧滚动循环（省电降温，见该循环 effect 的门控说明）。
  const ids = useComponentIds()
  const panelVisible = String(ids[ids.length - 1]?.name) === COMPONENT_IDS.playDetail
  // 【第 177 轮】逐字 rAF 的可见性门：返回动画一开始（navReturning）就放行，
  // 不让高亮在整段返回转场里停在「未唱」状态；被压栈页盖住且不在转场时才真正停帧。
  const navReturning = useNavReturning()
  const lyricTickEnabled = panelVisible || navReturning
  // 逐字时间轴（与 lyricLines 同序）：第 i 项为第 i 行歌词的逐字数组；无逐字（纯 LRC）为 null。
  // 激活行据此走逐字卡拉OK渲染，否则退回整行高亮。
  const wordsByIndex = useLrcWordsMap()
  const { height: winHeight } = useWindowSize()
  const isSmallWindow = winHeight < 700
  // 歌词页实际可用高度由父容器（PagerView 子页面）的 onLayout 给出，
  // 不再用 winHeight - HEADER_HEIGHT 估算：后者未扣除状态栏高和底部 Player
  // 控制区高，导致 FlatList 被撑得比歌词页还大，下方被 PagerView 裁剪或顶上去。
  const [pageHeight, setPageHeight] = useState(winHeight > 0 ? Math.max(0, winHeight - 180) : 0)
  // 【第 175 轮】歌词文本框宽度（列表宽 - 左右 contentContainer 内边距）：
  // 缩放锚点补偿要用它（见 LrcLine 的 lineShift）。
  const [lyricBoxWidth, setLyricBoxWidth] = useState(0)
  const lyricContentWidth = Math.max(0, lyricBoxWidth - (isSmallWindow ? 24 : 40))
  // 用 ref 持有最新页面高度：handleScrollToActive 内部多处依赖 pageHeight 计算居中偏移，
  // 而 [active] effect 里延迟的 re-center（rAF / getPosition().then）闭包捕获的是旧渲染的
  // pageHeight（初始估算 winHeight-180），此时真实高度（onLayout）可能尚未到来，
  // 导致切到歌词页时高亮行偶发不居中。改为读 ref，确保延迟定位始终用真实高度。
  const pageHeightRef = useRef(pageHeight)
  const flatListRef = useRef<FlatList>(null)
  // active 页面首次挂载时即可自动定位；只有用户手动拖动歌词时才暂时暂停。
  const isPauseScrollRef = useRef(false)
  const scrollTimoutRef = useRef<NodeJS.Timeout | null>(null)
  const delayScrollTimeout = useRef<NodeJS.Timeout | null>(null)
  // 手势结束事件丢失时，停手回位/浮层收起不能永久卡住。
  const isTouchingRef = useRef(false)
  const isMomentumRef = useRef(false)
  const pauseWatchdogRef = useRef<NodeJS.Timeout | null>(null)
  // 歌词页是从封面页切换时才挂载；初始值直接取引擎当前行，避免新页面先回到第 0 行。
  const lineRef = useRef({ line: line >= 0 ? line : 0, prevLine: line >= 0 ? line : 0 })
  // 【第 195 轮】首帧定位遮罩：歌词列表挂载时默认在 offset 0（开头），若此时用户刚好
  // 点小歌词/左滑切到歌词页，就会先看到开头一帧再被 scrollToOffset 拉回当前行。
  // 在「首次定位真正落地」之前把列表藏起来（页面本来在屏幕外，不影响封面页），
  // 定位落地后立即显形 —— 宁可空一帧，也不闪开头。换歌词/切歌时重新进入遮罩。
  const [initialPositioned, setInitialPositioned] = useState(false)
  const initialPositionedRef = useRef(false)
  // 最近一次「把列表滚到哪一行」的记录：暂停进度事件到达时据此去重，避免同一行反复强滚。
  const positionedLineRef = useRef(-1)
  const markInitialPositioned = useCallback(() => {
    if (initialPositionedRef.current) return
    initialPositionedRef.current = true
    setInitialPositioned(true)
  }, [])
  const resetInitialPositioned = useCallback(() => {
    initialPositionedRef.current = false
    setInitialPositioned(false)
  }, [])
  // 记录上一帧的 active，用于检测“从封面页切回歌词页”的上升沿，
  // 上升沿这一次强制走 force 路径，避免被 [line, active] effect 的“舒适区动画滚动”抢先。
  const activeRef = useRef(active)
  // 缓存歌词行高与累计偏移，把滚动定位从 O(n²) 降到 O(1)。
  const lyricScrollLayoutRef = useRef(new LyricScrollLayout(isSmallWindow ? 40 : 54))
  const scrollCancelRef = useRef<(() => void) | null>(null)
  const scrollYRef = useRef(0)
  // 最近的完整滚动信息：固定时长回位动画（scrollToRaf）要用它的内容高/视口高做边界钳制。
  const scrollInfoRef = useRef<NativeSyntheticEvent<NativeScrollEvent>['nativeEvent'] | null>(null)
  // 连续滚动指数平滑：rAF 算出的目标 offset 不直接写入列表，而是让跟随值按固定速率收敛到目标。
  // 逐字歌词「句内停住」模式下两句之间没有间隙时，切行瞬间目标会从当前行中心硬跳到下一行中心
  // （长句换行后行高更大、跳变越明显），行高测量后的回正修正同样是硬跳；
  // 平滑收敛把这些瞬跳都变成约 200ms 的短滑动，消除换行长句切行时的顿挫感。
  const smoothOffsetRef = useRef(0)
  // 连续跟随的瞬时速度（pt/s）与本次 glide 的起始速度：快歌连续换行时用它接力，
  // 避免「ease 被截断 → 指数平滑重新起步」造成的速度断点。
  const smoothVelocityRef = useRef(0)
  const glideStartVelocityRef = useRef(0)
  const lastWrittenOffsetRef = useRef(-1)
  const lastFrameTsRef = useRef(0)
  const wasPauseRef = useRef(true)
  // 「切回来要瞬时到位」（用户第 12 轮第 1 条：返回播放详情页时大歌词从旧位置慢慢滑
  // 600ms 才追上当前行）。只在 rAF 循环**被整段停掉**的场景置真——暂停（isPlay=false）、
  // 被评论页/设置页盖住（panelVisible=false），即「切走再切回」；用户手动滚动/拖动歌词
  // 期间循环没停（只是逐帧早退），那条路径保持原来的平滑回位观感，不受本标志影响。
  const resumeInstantRef = useRef(false)
  // 【第 304 轮】从后台回前台（含被其它音频暂停后自动续播）不瞬跳、不强制硬跳：
  // 按「停手自动回位」同速同曲线（RETURN_TO_ACTIVE_MS + easeInOutSine）滑回当前行。
  const bgResumePendingRef = useRef(false)
  const resumeAutoReturnRef = useRef(false)
  // 自动回位滑行进行到此刻之前：app_event 'play' / 换行 effect 不抢着强制定位（把滑行掐断）
  const bgReturningUntilRef = useRef(0)
  // 跳转/首开时大量行尚未测量，定位落地后需在新行完成测量时静默回正一次。
  const recentreTimerRef = useRef<NodeJS.Timeout | null>(null)

  // ---- 歌词手动定位浮层（PlayLine）：拖动歌词 → 虚线 + 目标行时间 + 播放三角 → 点三角 seek ----
  // 与小歌词 MiniLyric 同一套浮层、同一套交互，此前只挂在小歌词上，大歌词没有（需求 2 的缺口）。
  // 浮层基准线取 0.5（不是 PlayLine 默认的 0.4）：0.4 是参考工程大歌词的值，而本工程的大歌词
  // 已把高亮行钉在【正中】（handleScrollToActive 的 viewPosition 0.5，见其注释），
  // 浮层虚线必须与定位口径一致，否则虚线会压在高亮行的上一行。
  const playLineRef = useRef<PlayLineType>(null)
  // 是否允许歌词手动定位（既有设置位，同时控制浮层显隐；小歌词读的是同一个键）
  const isShowLyricProgress = useSettingValue('playDetail.isShowLyricProgressSetting')
  // 本次拖动开始时的滚动偏移（判断「是否真的动过」，见 OVERLAY_SHOW_MOVE 的说明）
  const dragStartOffsetRef = useRef<number | null>(null)
  // 浮层当前是否已显示（放 ref 不放 state：拖动的每一帧都不该让本组件重渲染）
  const isOverlayShownRef = useRef(false)

  // 把浮层需要的几何喂给它：定位基准线上方的留白 + 逐行行高 + 歌词行（取时间显示）。
  // 必须与 handleScrollToActive 的定位计算同源：留白 = 视高的 50%（与 contentContainerStyle
  // 的 paddingTop、与定位用的 paddingV 同值），行高取 LyricScrollLayout 的缓存
  //（已测行实测值 / 未测行分桶估算，与 getTargetOffsetPrecise 完全一致）。
  // 调用时机：进入手动定位态（handleScrollBeginDrag）推一次，之后**拖动期间**由
  // handleScroll 按 PLAY_LINE_LAYOUT_REFRESH_MS 节流续推（后半段是 2026-10-13 第 73 轮
  // 补的，原因见那里的注释）；浮层隐藏期间不推。
  const pushPlayLineLayout = useCallback(() => {
    if (!isShowLyricProgress) return
    const listHeight = pageHeightRef.current > 0 ? pageHeightRef.current : pagerHeight
    if (listHeight <= 0) return
    playLineRef.current?.updateLayoutInfo({
      spaceHeight: listHeight * 0.5,
      lineHeights: lyricScrollLayoutRef.current.getLineHeights(lyricLines.length),
    })
    playLineRef.current?.updateLyricLines(lyricLines)
  }, [isShowLyricProgress, lyricLines, pagerHeight])
  // handleScroll 的依赖是 []（拖动每帧都要跑，不能每次重绑），拿不到最新一版
  // pushPlayLineLayout（它随 lyricLines / pagerHeight 变化），用 ref 转发。
  const pushPlayLineLayoutRef = useRef(pushPlayLineLayout)
  pushPlayLineLayoutRef.current = pushPlayLineLayout
  // 上一次续推浮层几何快照的时间戳（节流基准，见 handleScroll）
  const lastPlayLineLayoutTsRef = useRef(0)

  // 用户动作（拖动进度条 / 跳转 / 恢复播放）期间强制让歌词列表立即滚动到高亮行，
  // 使高亮行与进度条（及音频）绝对同步；被动逐秒重锚时仍用舒适区节流，避免逐行微滚动卡顿。
  const forceScrollRef = useRef(false)
  const forceScrollTimer = useRef<NodeJS.Timeout | null>(null)
  const setForceScroll = useCallback((on: boolean, persist = false) => {
    forceScrollRef.current = on
    if (forceScrollTimer.current) {
      clearTimeout(forceScrollTimer.current)
      forceScrollTimer.current = null
    }
    // 瞬时动作（persist=false）在 500ms 后自动复位；持续动作（persist=true，如拖动进度条）
    // 保持 force 直到手动复位，避免拖动过程中被定时器复位后“舒适区”节流导致高亮行滞后/错位。
    if (on && !persist) {
      forceScrollTimer.current = setTimeout(() => {
        forceScrollRef.current = false
        forceScrollTimer.current = null
      }, 500)
    }
  }, [])

  const initialDistanceRef = useRef(0)
  const initialFontSizeRef = useRef(0)
  // 缩放节流：updateSetting 每次调用都会全量序列化 setting 并写 AsyncStorage，
  // 缩放手势每帧触发会导致连串写盘 + configUpdated 广播，造成掉帧。
  // move 中按 120ms 节流提交（UI 仍平滑跟随），最新期望值暂存 pending，
  // 松手时一次性提交终值，保证最终字号准确落盘。
  const lastZoomCommitRef = useRef(0)
  const pendingZoomSizeRef = useRef<number | null>(null)

  const panResponder = useMemo(() => PanResponder.create({
    // 仅当两根手指同时按下时才接管手势（双指缩放歌词字号），
    // 单指留给 FlatList 自身做垂直滚动。用 gestureState.numberActiveTouches
    // 判断，避免直接读 evt.nativeEvent.touches（iOS 某些触摸事件下为 undefined，
    // 会抛 “Cannot read property 'length' of undefined” 导致整个歌词界面崩溃）。
    onStartShouldSetPanResponder: (_, gestureState) => gestureState.numberActiveTouches === 2,
    onMoveShouldSetPanResponder: (_, gestureState) => gestureState.numberActiveTouches === 2,
    onPanResponderGrant: (evt) => {
      const touches = evt.nativeEvent.touches ?? evt.nativeEvent.changedTouches
      if (!touches || touches.length < 2) return
      const dx = touches[0].pageX - touches[1].pageX
      const dy = touches[0].pageY - touches[1].pageY
      initialDistanceRef.current = Math.sqrt(dx * dx + dy * dy)
      initialFontSizeRef.current = settingState.setting['playDetail.vertical.style.lrcFontSize']
      lastZoomCommitRef.current = 0
      pendingZoomSizeRef.current = null
    },
    onPanResponderMove: (evt) => {
      const touches = evt.nativeEvent.touches ?? evt.nativeEvent.changedTouches
      if (!touches || touches.length < 2 || initialDistanceRef.current <= 0) return
      const dx = touches[0].pageX - touches[1].pageX
      const dy = touches[0].pageY - touches[1].pageY
      const distance = Math.sqrt(dx * dx + dy * dy)

      const scale = distance / initialDistanceRef.current
      let newSize = Math.round((initialFontSizeRef.current * scale) / 2) * 2
      newSize = Math.max(100, Math.min(newSize, 300)) // ensure within bounds

      if (settingState.setting['playDetail.vertical.style.lrcFontSize'] === newSize) return
      // 节流提交：间隔内的帧只更新 pending，松手时补交终值，避免每帧写盘。
      pendingZoomSizeRef.current = newSize
      const now = Date.now()
      if (now - lastZoomCommitRef.current >= 120) {
        lastZoomCommitRef.current = now
        updateSetting({ 'playDetail.vertical.style.lrcFontSize': newSize })
      }
    },
    onPanResponderRelease: () => {
      initialDistanceRef.current = 0
      // 松手补交：把节流期间暂存的最终字号落盘，保证手势结束后的字号与用户预期一致。
      const pending = pendingZoomSizeRef.current
      pendingZoomSizeRef.current = null
      if (pending != null && settingState.setting['playDetail.vertical.style.lrcFontSize'] !== pending) {
        updateSetting({ 'playDetail.vertical.style.lrcFontSize': pending })
      }
    },
    onPanResponderTerminate: () => {
      initialDistanceRef.current = 0
      // 手势被系统接管（如来电/通知下拉）时同样补交终值，避免缩放结果丢失。
      const pending = pendingZoomSizeRef.current
      pendingZoomSizeRef.current = null
      if (pending != null && settingState.setting['playDetail.vertical.style.lrcFontSize'] !== pending) {
        updateSetting({ 'playDetail.vertical.style.lrcFontSize': pending })
      }
    },
  }), [])

  // useLock()
  // const [imgUrl, setImgUrl] = useState(null)
  // const theme = useGetter('common', 'theme')
  // const { onLayout, ...layout } = useLayout()

  // }, [playMusicInfo])

  // const imgWidth = useMemo(() => layout.width * 0.75, [layout.width])
  const getLineIndexForTime = useCallback((time: number) => {
    return findLineIndexByTime(lyricLines, time)
  }, [lyricLines])

  /**
   * 【第 196 轮】暂停态下由进度条换算的行号（-1 = 播放中/进度未知，不采用）。
   * 冷启动恢复时歌词引擎可能还停在 0 行，而进度条已经是 2:30；首次定位若盲信引擎，
   * 列表会先滚到开头。这里优先用进度条（用户看到的真相），并把引擎一并锚过去。
   */
  const getPausedLineHint = useCallback(() => {
    if (playerState.isPlay) return -1
    const seconds = playerState.progress.nowPlayTime
    if (!Number.isFinite(seconds) || seconds <= 0) return -1
    return getLineIndexForTime(seconds * 1000)
  }, [getLineIndexForTime])

  // 歌词高亮行定位：让当前行落在歌词界面【正中央】（等效 viewPosition≈0.5），满足第 5 条同步要求。
  // 第 7 条“高亮行上移一行”已按用户要求取消，故不再额外偏移一个 itemHeight，仅居中。
  // 跨行切换时无条件滚动到该位置，确保播放中高亮行与音频同步且位置一致。
  // 同一行重锚时再用“舒适区 15%”节流，避免逐秒重锚把歌词列表反复微滚动造成抖动。
  // force=true 时无视舒适区，用于切回歌词页 / 切歌 / 拖动进度条 / 点击歌词 / 恢复播放等需要立即定位的场景。
  const lastScrolledLineRef = useRef(-1)
  // ---- 偏移写入的「单写者」不变式（2026-10-01，需求 6：防抖动 / 回跳 / 停错位置）----
  // 连续滚动循环（scrollToActiveContinuous）在跑的时候，列表偏移**只能由它写**。
  // 此前 handleScrollToActive 的非强制分支还会另发一个 animated:true 的原生滚动，
  // 于是同一个偏移有两路写者：原生动画刚把列表带走，循环的下一帧就用自己那份旧基准
  // （smoothOffsetRef）算出差值，把列表写回旧位置 —— 用户看到的就是上下抖动、回跳，
  // 最后停在错误的位置。而走非强制分支的两条路径（行高测量回正 scheduleRecentre、
  // 停手 1.5s 后的回位）恰恰都发生在播放中、循环正在跑的时候，所以这个冲突是必现的。
  // 现在：非强制请求不再自己滚，改为排一个「滑到 targetOffset」的任务（pendingGlideRef），
  // 由循环按**与换行滑动完全相同的一条 easeInOut 轨迹**落地（观感统一，也不再互抢）。
  const isScrollLoopRunningRef = useRef(false)
  const pendingGlideRef = useRef<{ index: number, target: number } | null>(null)
  // useCallback 稳定引用：handleLinePress / scheduleRecentre / 各 effect 依赖它，
  // 若每次渲染重建会让 handleLinePress 引用跟着变，LrcLine 的 memo 比较器
  // （onPress 引用比较）将永远失效，行切换时全部可见行都被迫重渲染。
  const handleScrollToActive = useCallback((index = lineRef.current.line, force = false) => {
    if (index < 0 || !flatListRef.current || isPauseScrollRef.current) return
    if (scrollCancelRef.current) {
      scrollCancelRef.current()
      scrollCancelRef.current = null
    }
    const listHeight = pageHeightRef.current > 0 ? pageHeightRef.current : pagerHeight
    if (listHeight <= 0) return
    // 上下留白必须等于列表高的 50%（与横屏歌词页、与 contentContainerStyle 同源）：
    // 居中偏移 = 留白 + 前序行高累计 + 本行高/2 - 列表高/2，只有留白 >= 50% 时该值才恒落在
    // [0, 最大可滚距离] 区间内。留白为 12% 时，歌曲开头会算出负偏移、结尾会超出最大可滚距离，
    // 两端都被 FlatList 钳制，高亮行只能停在偏上/偏下的位置（两行及以上的长句行高更大，更显眼）。
    const paddingV = pageHeightRef.current > 0 ? pageHeightRef.current * 0.5 : 0
    // 等效 viewPosition:0.5：让高亮行落在歌词界面【正中央】（第 5 条同步要求：高亮行居中）。
    // 第 7 条“高亮行上移一行”已取消，故不再额外偏移一个 itemHeight。
    // 使用精确偏移：已测量行用真实行高，未测量行按「是否有翻译」分档估算，
    // 避免切到歌词页 / 跳到中后段时 FlatList 虚拟化导致之前行未测量、平均估算偏差过大，
    // 高亮行偶发不居中。
    const targetOffset = lyricScrollLayoutRef.current.getTargetOffsetPrecise(index, listHeight, lyricLines, 0.5, paddingV)
    const lineChanged = index !== lastScrolledLineRef.current
    // 非强制 + 同一行 + 当前行已在可视舒适区内（距目标 < 15% 视高）则跳过本次滚动（防抖动）；
    // 跨行切换 / 强制场景无条件滚动到中央，保证高亮行与音频同步且居中。
    if (!force && !lineChanged && Math.abs(targetOffset - scrollYRef.current) < listHeight * 0.15) return
    // 非强制 + 连续滚动循环正在跑：不自己滚（见 isScrollLoopRunningRef 的单写者说明），
    // 把这次定位排给循环，由它按统一的滑动轨迹落地。
    if (!force && isScrollLoopRunningRef.current) {
      pendingGlideRef.current = { index, target: targetOffset }
      lastScrolledLineRef.current = index
      return
    }
    try {
      if (!force) {
        // 【第 190 轮】暂停 / 循环未跑时的回位也走固定时长动画（与横屏大歌词、小歌词同一个
        // RETURN_TO_ACTIVE_MS）；原生的 animated:true 时长随距离变化，最上端/最下端回中更慢。
        const info = scrollInfoRef.current
        if (info) {
          // 【第 253 轮】回位改 rAF 逐帧写浮点偏移：不再跟 10ms 定时器错拍。
          scrollCancelRef.current = scrollToRaf(flatListRef.current, info, targetOffset, RETURN_TO_ACTIVE_MS, () => {
            scrollCancelRef.current = null
          }, easeInOutSine)
          lastScrolledLineRef.current = index
          return
        }
      }
      // force=true（切回歌词页 / 切歌 / 初次加载 / 拖动 / 点击）时立即定位，不用动画，避免高亮行“姗姗来迟”。
      flatListRef.current.scrollToOffset({ offset: targetOffset, animated: !force })
      lastScrolledLineRef.current = index
      // force 瞬时定位后把平滑跟随值直接对齐目标：连续滚动循环从同一基准出发，
      // 不会把列表拽回旧位置。非 force（动画滚动）不改动跟随值，交给循环平滑收敛。
      if (force) {
        smoothOffsetRef.current = targetOffset
        smoothVelocityRef.current = 0
        // 首帧/切页的强制定位可能不触发 onScroll；这里同步拖动起点用的偏移。
        scrollYRef.current = targetOffset
        lastWrittenOffsetRef.current = targetOffset
        // 硬跳定位后取消进行中的切行滑动与未走完的停留窗口，否则下一帧会被滑动轨迹
        // 拉回旧位置、或被停留窗口冻住；同时把“上一次滚动到的行”对齐，避免下一帧把
        // 这次硬跳当成换行再滑一次。
        // 已经硬跳到目标，排队中的非强制滑动请求随之作废（它的落点可能来自旧布局，
        // 由循环按当前行重算即可）。
        pendingGlideRef.current = null
        glideStartTsRef.current = -1
        lineChangeTsRef.current = -1
        glideStartedRef.current = true
        lastContinuousIndexRef.current = index
        bgResumePendingRef.current = false
        resumeAutoReturnRef.current = false
        bgReturningUntilRef.current = 0
      }
    } catch { }
  }, [lyricLines, pagerHeight])

  const clearPauseWatchdog = useCallback(() => {
    if (!pauseWatchdogRef.current) return
    clearTimeout(pauseWatchdogRef.current)
    pauseWatchdogRef.current = null
  }, [])
  // 拖动结束事件丢失时，手动定位态会永久不解除：表现为歌词再也不跟回当前进度。
  // 手指已抬起且超过 IDLE_RETURN_MS+1s 仍无收尾，就强制走一次正常停手回位。
  const armPauseWatchdogRef = useRef<() => void>(() => {})
  const armPauseWatchdog = useCallback(() => {
    clearPauseWatchdog()
    pauseWatchdogRef.current = setTimeout(() => {
      pauseWatchdogRef.current = null
      if (!isPauseScrollRef.current) return
      if (isTouchingRef.current || isMomentumRef.current) {
        armPauseWatchdogRef.current()
        return
      }
      if (scrollTimoutRef.current) {
        clearTimeout(scrollTimoutRef.current)
        scrollTimoutRef.current = null
      }
      isPauseScrollRef.current = false
      dragStartOffsetRef.current = null
      isOverlayShownRef.current = false
      playLineRef.current?.setVisible(false)
      handleScrollToActive()
    }, IDLE_RETURN_MS + 1000)
  }, [clearPauseWatchdog, handleScrollToActive])
  armPauseWatchdogRef.current = armPauseWatchdog
  useEffect(() => clearPauseWatchdog, [clearPauseWatchdog])

  // 连续平滑滚动：每帧把「当前高亮行」精确居中。
  // 目标行一律取高亮行本身（lineRef.current.line，与行着色同一个来源）：
  // 原先这里用 audioClock 另算一个行号，两处时间基准不同，换行边界附近会出现
  // 「滚动目标已到下一行、而高亮还停在当前行」，视觉上就是高亮行整行偏离中心；
  // 行高越大偏得越多——这正是两行及以上的长句最容易看出不居中的原因。
  // 同时不再做「句末提前滚到下一行」的预滚动：那会让整句末尾那段（最长约 0.7s）
  // 高亮行被持续拉离中心，与「高亮行必须居中」的要求冲突。
  // 现在改为切行瞬间把目标切到新行，并用固定时长的 easeInOut 滑动滑到新行居中。
  const lastContinuousTimeRef = useRef(-1)
  const lastContinuousIndexRef = useRef(-1)
  // 切行滑动：起点偏移 / 终点偏移 / 滑动起始时间戳（< 0 表示当前不在滑动中）。
  const glideFromRef = useRef(0)
  const glideToRef = useRef(0)
  // glideStartTsRef：本次切行滑动的起始时间戳（< 0 = 当前不在滑动中）。
  // ⚠️ 这一行曾在「换行节奏对齐 REF」那轮改写里连同注释块一起被删掉、而所有使用点
  // （handleScrollToActive 的硬跳复位、scrollToActiveContinuous 的起滑/重新锚定、
  // 复位 effect、恢复首帧 effect）都还留着。运行时后果是打开播放详情页（点迷你播放器）
  // 立刻抛 ReferenceError: Property 'glideStartTsRef' doesn't exist——Hermes 对完全
  // 未声明的标识符就是这么报的，挂在 useEffect 里所以栈上是 commitHookEffectListMount。
  // 改这段时务必保留声明：它和 glideFromRef / glideToRef 是一组，缺一即崩。
  const glideStartTsRef = useRef(-1)
  // 换行节奏对齐 REF 参考工程（需求 #1「换行动画顺滑不生硬」）：
  //   REF 是「连续换行（diff==1）后先停留，再用固定时长滑到新行」——
  //   停留见 REF Vertical/Lyric.tsx:290-298（diff==1 时 setTimeout 后才 handleScrollToActive），
  //   滑动见 REF Vertical/Lyric.tsx:186（scrollTo(..., 600)）；非连续跳变则立即定位。
  // 【第 30 轮】停留时长从 REF 的 600ms 收到 lyricAnimation 的 LINE_CHANGE_HOLD_MS
  //   （designMotion.quick，200）——用户报「逐词加载完到下一行，换行动画有很大延迟」，
  //   延迟就是这段干等；滑动时长不动，仍是下面的 RETURN_TO_ACTIVE_MS。
  //   现在两个时长都在共享文件里（大歌词横竖屏 + 小歌词回位同源），本文件不再留魔数。
  // ⚠️ 停留窗口锚定在【一串连续换行的第一行】，不是锚定最后一次换行：
  //   串内后续换行只更新滑动目标、绝不重置 lineChangeTsRef。否则行间隔小的快歌里
  //   窗口会被每次换行续命、列表长时间不动（比原缺陷更糟）。REF 同样是「首个停留窗口到点
  //   即起滑，后续换行只改目标」，因此不会冻住。「新的一串」判据：距锚点已超过
  //   停留+滑动（即上一轮整周期已走完）。
  //   滑动时长用 lyricAnimation 的 RETURN_TO_ACTIVE_MS —— 小歌词 MiniLyric 的停手回位
  //   复用的就是这条滑动的时长，用户要求两者同速（「小歌词滑完返回播放进度比大歌词快」），
  //   所以它必须住在共享文件里、由两边共同引用，而不是各写一个 600 在这里和小歌词那边。
  //   别与 LINE_CHANGE_GLIDE_MS 混淆：那个（designMotion.quick，200）是小歌词「换行跟随」的
  //   时长，本次不动。
  const LINE_CHANGE_GLIDE_REF_MS = RETURN_TO_ACTIVE_MS
  // lineChangeTsRef：当前这串连续换行的停留锚点（< 0 = 不在串内，直接平滑跟随）。
  const lineChangeTsRef = useRef(-1)
  // glideStartedRef：本串是否已经起过滑（防止停留到点后每帧重复起滑；新的一串开始时复位；
  // 跳变/强制定位等无停留段的路径直接置 true）。
  const glideStartedRef = useRef(true)
  // 滑动用固定时长 + easeInOutQuad（与 REF utils/scroll.ts 的 easeInOutQuad 同族）：
  // 原先切行后用「指数速率 12/s → 40/s」追，40/s 单帧就吃掉 47% 的距离，观感是
  // “顿一下再猛追”；固定时长滑动的起步/收尾都平缓、中段略快，每帧位移连续变化，
  // 整段看起来才是平滑地滑上去（行高越大越明显）。
  // 同一行内的平滑速率：只用来吸收行高测量带来的小幅修正（12/s ≈ 200ms 收敛 95%），
  // 目标本身基本不动，不会产生可见位移。
  const SMOOTH_RATE_NORMAL = 12
  const scrollToActiveContinuous = (ts: number) => {
    const t = audioClock.getTime() * 1000 // ms
    if (t === lastContinuousTimeRef.current) {
      lastFrameTsRef.current = ts
      return // 暂停/无推进时跳过，避免空转 Bridge 写
    }
    lastContinuousTimeRef.current = t
    if (!flatListRef.current || !lyricLines.length) return
    const listHeight = pageHeightRef.current > 0 ? pageHeightRef.current : pagerHeight
    if (listHeight <= 0) return
    // 与 handleScrollToActive 同源：留白 50% 视高，保证任何一行（含两行以上的长句）都能被精确居中。
    const paddingV = pageHeightRef.current > 0 ? pageHeightRef.current * 0.5 : 0
    // 末位参数 false：统一用非激活行高做基准，切行前后同基准，不会突跳。
    let i = lineRef.current.line
    if (i < 0 || i >= lyricLines.length) i = 0
    let continuousOffset = lyricScrollLayoutRef.current.getTargetOffsetPrecise(i, listHeight, lyricLines, 0.5, paddingV, 0, false)
    // 消费「播放中排入的非强制定位请求」（测量回正 / 停手回位，见 isScrollLoopRunningRef 注释）：
    // 把它当成一次正常的换行滑动来跑 —— 起点取当前位置（位移连续、不跳变），落点用请求里
    // 已经算好的 targetOffset（一次性定位按激活行高算，比循环的常态口径更贴近真实居中位置）。
    const pendingGlide = pendingGlideRef.current
    if (pendingGlide) {
      pendingGlideRef.current = null
      i = pendingGlide.index
      continuousOffset = pendingGlide.target
      // 落点行已经指定：取消停留窗口、并把「上一次滚动到的行」对齐到它。否则下面的换行
      // 分支会把这次定位当成一次新换行 —— 先冻满 600ms 停留窗口再滑，这段停顿就是
      // 用户看到的「停在错误的位置」。
      lineChangeTsRef.current = -1
      glideStartedRef.current = true
      lastContinuousIndexRef.current = i
      glideFromRef.current = smoothOffsetRef.current
      glideToRef.current = continuousOffset
      glideStartTsRef.current = ts
      glideStartVelocityRef.current = smoothVelocityRef.current
    }
    if (i !== lastContinuousIndexRef.current) {
      // REF 把换行分两类（REF Vertical/Lyric.tsx:290-298）：连续推进一行（diff==1）先停留
      // 600ms 再滑；非连续跳变立即定位。恢复首帧 lastContinuousIndexRef=-1 属未知态，按跳变处理。
      const isContinuousAdvance = lastContinuousIndexRef.current >= 0 && i === lastContinuousIndexRef.current + 1
      lastContinuousIndexRef.current = i
      if (!isContinuousAdvance) {
        // 跳变（seek / 恢复首帧未知态）：取消停留窗口，立即起滑，避免恢复播放后还要干等 600ms。
        lineChangeTsRef.current = -1
        glideStartedRef.current = true
        glideFromRef.current = smoothOffsetRef.current
        glideToRef.current = continuousOffset
        glideStartTsRef.current = ts
        glideStartVelocityRef.current = 0
        // 后台回前台的首个跟随走的就是这一支：LINE_CHANGE_GLIDE_REF_MS = RETURN_TO_ACTIVE_MS，
        // 零初速 ⇒ easeInOutSine —— 与「停手自动回位」同速同曲线。
        if (resumeAutoReturnRef.current) {
          resumeAutoReturnRef.current = false
          bgReturningUntilRef.current = Date.now() + RETURN_TO_ACTIVE_MS + 200
        }
      } else {
        const runElapsed = lineChangeTsRef.current >= 0 ? ts - lineChangeTsRef.current : Number.POSITIVE_INFINITY
        if (runElapsed > LINE_CHANGE_HOLD_MS + LINE_CHANGE_GLIDE_REF_MS) {
          // 新的一串连续换行（上一轮的停留+滑动整周期已走完）：锚定停留起点，600ms 后再起滑。
          lineChangeTsRef.current = ts
          glideStartedRef.current = false
          glideStartTsRef.current = -1
        } else if (glideStartTsRef.current >= 0) {
          // 同一串连续换行里又来了新行：不取消滑动、不切回零速起步。
          // 以当前位置和当前速度重新起一段 Hermite，目标换成新行 —— 位置/速度都连续，
          // 快歌连续换行不会再出现「一顿一顿」。
          lineChangeTsRef.current = -1
          glideStartedRef.current = true
          glideFromRef.current = smoothOffsetRef.current
          glideToRef.current = continuousOffset
          glideStartTsRef.current = ts
          glideStartVelocityRef.current = smoothVelocityRef.current
        }
        // 同一串内、仍在停留窗口：什么都不做——只更新目标（起滑那一帧会用上当帧的
        // continuousOffset），停留锚点绝不重置。这是快歌（行间隔 <600ms）不被冻住的关键。
      }
    }
    const dt = lastFrameTsRef.current > 0 ? Math.min(Math.max((ts - lastFrameTsRef.current) / 1000, 0.001), 0.05) : 0.016
    lastFrameTsRef.current = ts
    const smoothBefore = smoothOffsetRef.current
    const holdElapsed = lineChangeTsRef.current >= 0 ? ts - lineChangeTsRef.current : Number.POSITIVE_INFINITY
    if (holdElapsed < LINE_CHANGE_HOLD_MS && !glideStartedRef.current) {
      // 停留窗口内：保持原位不动。这里【必须】跳过下面的指数平滑——目标已切到新行，
      // 若照常平滑会提前蠕动，停留段就名存实亡（这正是与 REF 观感的关键差异点）。
    } else {
      if (lineChangeTsRef.current >= 0 && !glideStartedRef.current) {
        // 停留到点：起滑（一串连续换行只在这里起滑一次，之后由上面的「重新锚定」跟随新行）。
        glideStartedRef.current = true
        glideFromRef.current = smoothOffsetRef.current
        glideToRef.current = continuousOffset
        glideStartTsRef.current = ts
        glideStartVelocityRef.current = 0
      }
      const glideElapsed = glideStartTsRef.current >= 0 ? ts - glideStartTsRef.current : Number.POSITIVE_INFINITY
      if (glideElapsed < LINE_CHANGE_GLIDE_REF_MS) {
        // 滑动中：easeInOutQuad。终点取起滑/重新锚定当帧记录的新行偏移；若这期间行高测量修正了
        // 目标，滑动结束后由下面的指数平滑继续收敛（小幅位移，无感），不会硬跳。
        const p = glideElapsed / LINE_CHANGE_GLIDE_REF_MS
        const from = glideFromRef.current
        const to = glideToRef.current
        const distance = to - from
        const rawMomentum = glideStartVelocityRef.current * (LINE_CHANGE_GLIDE_REF_MS / 1000)
        // 同向时限制在距离的 1.25 倍内，避免速度过大越过目标再回弹。
        const momentum = Math.sign(rawMomentum) === Math.sign(distance)
          ? Math.sign(rawMomentum) * Math.min(Math.abs(rawMomentum), Math.abs(distance) * 1.25)
          : rawMomentum
        if (momentum !== 0) {
          // 三次 Hermite：起点速度 = 上一帧速度，终点速度 = 0，位置/速度连续。
          const p2 = p * p
          const p3 = p2 * p
          const h00 = 2 * p3 - 3 * p2 + 1
          const h10 = p3 - 2 * p2 + p
          const h01 = -2 * p3 + 3 * p2
          smoothOffsetRef.current = h00 * from + h10 * momentum + h01 * to
        } else {
          // 【第 194 轮】easeInOutSine：起停更柔，时长不变（不会整体变慢）。
          const eased = easeInOutSine(p)
          smoothOffsetRef.current = from + distance * eased
        }
      } else {
        // 无停留、无滑动（或本串滑动已结束）：指数平滑跟随。同一串内后续换行走这里，
        // 每帧重算目标，天然跟得上；12/s ≈ 200ms 收敛 95%，位移连续。
        glideStartTsRef.current = -1
        const delta = continuousOffset - smoothOffsetRef.current
        if (Math.abs(delta) < 0.5) smoothOffsetRef.current = continuousOffset
        else smoothOffsetRef.current += delta * (1 - Math.exp(-dt * SMOOTH_RATE_NORMAL))
      }
    }
    const measuredVelocity = (smoothOffsetRef.current - smoothBefore) / dt
    smoothVelocityRef.current = Math.max(-20000, Math.min(20000, measuredVelocity))
    if (Math.abs(smoothOffsetRef.current - lastWrittenOffsetRef.current) < 0.5) return
    try {
      flatListRef.current.scrollToOffset({ offset: smoothOffsetRef.current, animated: false })
      lastWrittenOffsetRef.current = smoothOffsetRef.current
    } catch { }
  }

  // 跳转/歌词页中途打开时，当前行之前的大量行还没被测量，首跳落点必然有偏差；
  // 等新一批行测量完成（防抖 150ms）后静默回正一次，保证高亮行最终严格居中。
  const scheduleRecentre = useCallback(() => {
    if (recentreTimerRef.current) clearTimeout(recentreTimerRef.current)
    recentreTimerRef.current = setTimeout(() => {
      recentreTimerRef.current = null
      if (!active || isPauseScrollRef.current) return
      // 非 force：测量修正交给连续滚动循环平滑收敛，避免 force 硬跳在长句测量后产生可见顿挫。
      handleScrollToActive(lineRef.current.line)
    }, 150)
  }, [active, handleScrollToActive])
  const handleScrollBeginDrag = () => {
    isPauseScrollRef.current = true
    isMomentumRef.current = false
    // 先记账、先不显示：等列表真的动了再显示浮层（见 OVERLAY_SHOW_MOVE）。
    // 用 scrollYRef（handleScroll 持续记录的真实偏移）而不是另存一份滚动信息快照：
    // 大歌词的自动跟随每帧都在写偏移，ref 里的值就是用户手指按下那一刻的位置。
    dragStartOffsetRef.current = scrollYRef.current
    isOverlayShownRef.current = false
    // 每次进入手动定位态都重算一次浮层几何：行高会随字号设置、翻译行出现而变化，
    // 只有拖动开始这一刻的快照才与用户眼前看到的列表一致。
    pushPlayLineLayout()
    // 节流基准一并重置：本次快照就是「刚刚推过」，不用在紧接着的第一帧再推一遍。
    lastPlayLineLayoutTsRef.current = Date.now()
    if (delayScrollTimeout.current) {
      clearTimeout(delayScrollTimeout.current)
      delayScrollTimeout.current = null
    }
    if (scrollTimoutRef.current) {
      clearTimeout(scrollTimoutRef.current)
      scrollTimoutRef.current = null
    }
    if (scrollCancelRef.current) {
      scrollCancelRef.current()
      scrollCancelRef.current = null
    }
    armPauseWatchdog()
  }

  // 停手回位的统一入口（松手 + 惯性结束都走这里），每次都重新计时。
  const armIdleReturn = () => {
    if (scrollTimoutRef.current) clearTimeout(scrollTimoutRef.current)
    scrollTimoutRef.current = setTimeout(() => {
      scrollTimoutRef.current = null
      // 【第 253 轮】正常回位到点：看门狗不再重复触发。
      clearPauseWatchdog()
      isPauseScrollRef.current = false
      // 回位的同时收起浮层：浮层虚线是按滚动偏移实时算的，回位动画期间不收，
      // 虚线会从用户停手的位置一路扫回当前行，像一条乱窜的线。
      // dragStartOffsetRef 必须一并清空：handleScroll 以它非空作为「用户在拖」的判据，
      // 下面 handleScrollToActive() 的回位滚动会触发一串 onScroll，
      // 留着过期的起点会让浮层在回位过程中被重新弹出来（虚线乱扫的另一个来源）。
      dragStartOffsetRef.current = null
      isOverlayShownRef.current = false
      playLineRef.current?.setVisible(false)
      // 到时即回位，与是否在播放无关：暂停时把大歌词滑离当前行，停手 IDLE_RETURN_MS
      // 后同样要平滑回到高亮行（Bug 5）。同屏小歌词 MiniLyric 的停手回位本来就
      // 不判断 isPlay，这里与它对齐。注意：参考工程此回调带「暂停即 return」守卫，
      // 本行属对参考行为的有意分歧，不是移植遗漏——不要以参考工程为「正确行为」依据。
      // 播放中这一句只会「排一个滑动任务」给连续滚动循环（单写者不变式，见
      // isScrollLoopRunningRef 注释），回位轨迹与换行滑动完全一致。
      handleScrollToActive()
    }, IDLE_RETURN_MS)
  }

  const hasDragMoved = () => {
    const start = dragStartOffsetRef.current
    return start != null && Math.abs(scrollYRef.current - start) > 0.5
  }
  const releasePauseWithoutMotion = () => {
    isPauseScrollRef.current = false
    dragStartOffsetRef.current = null
    isOverlayShownRef.current = false
    playLineRef.current?.setVisible(false)
  }
  const onScrollEndDrag = () => {
    if (!isPauseScrollRef.current) return
    // 即使位移不足浮层阈值（短距离拖动），只要列表确实动过也必须回位。
    if (!hasDragMoved()) {
      releasePauseWithoutMotion()
      return
    }
    armIdleReturn()
  }

  const onMomentumScrollBegin = () => {
    isMomentumRef.current = true
    // 惯性还在跑时不能开始回位倒计时，否则回位和惯性会抢同一个偏移（上下抖动）。
    if (scrollTimoutRef.current) {
      clearTimeout(scrollTimoutRef.current)
      scrollTimoutRef.current = null
    }
  }

  // 惯性滚动结束才算真正「停手」：重新计时，避免惯性还没停就触发回位。
  const onMomentumScrollEnd = () => {
    isMomentumRef.current = false
    if (!isPauseScrollRef.current) return
    if (!hasDragMoved()) {
      releasePauseWithoutMotion()
      return
    }
    armIdleReturn()
  }

  // 点浮层的播放三角：从虚线指向的那一行开始播。
  // 与小歌词 MiniLyric 的 handlePlayLine 同构（含「收口到总长之前」的防误跳歌）。
  const handlePlayLine = useCallback((time: number) => {
    if (scrollTimoutRef.current) {
      clearTimeout(scrollTimoutRef.current)
      scrollTimoutRef.current = null
    }
    isPauseScrollRef.current = false
    dragStartOffsetRef.current = null
    // 【第 243 轮】点击三角只 seek，浮层保持可见；1.5s 后由 armIdleReturn 统一隐藏并回位。
    isOverlayShownRef.current = true
    playLineRef.current?.setVisible(true)
    armIdleReturn()
    // 目标时间若等于/超过歌曲总时长，会被当作「已播放到结尾」而直接切下一首，
    // 这里收回到总长之前一小段（与参考工程同源，防误跳歌）
    const maxTime = playerState.progress.maxPlayTime
    if (maxTime > 0 && time >= maxTime) time = Math.max(maxTime - 0.5, 0)
    // 只 seek：歌词行跟引擎事件走，落点出声后由换行跟随把该行滑到正中。
    // 这里**不**提前把列表滚到目标行，避免「先滚回旧行、再滑向新行」的二次动画。
    // setProgress 事件本身会触发 setForceScroll(true)，无需在这里重复。
    global.app_event.setProgress(time)
  }, [])

  useEffect(() => {
    return () => {
      if (delayScrollTimeout.current) {
        clearTimeout(delayScrollTimeout.current)
        delayScrollTimeout.current = null
      }
      if (scrollTimoutRef.current) {
        clearTimeout(scrollTimoutRef.current)
        scrollTimoutRef.current = null
      }
      if (recentreTimerRef.current) {
        clearTimeout(recentreTimerRef.current)
        recentreTimerRef.current = null
      }
      if (pendingInitialScrollTimerRef.current) {
        clearTimeout(pendingInitialScrollTimerRef.current)
        pendingInitialScrollTimerRef.current = null
      }
      if (scrollCancelRef.current) {
        scrollCancelRef.current()
        scrollCancelRef.current = null
      }
    }
  }, [])

  // 拖动进度条 / 跳转 / 恢复播放等用户动作期间强制让歌词列表立即滚动到高亮行，
  // 保证高亮行与进度条（及音频）绝对同步，不出现“高亮行滞后 / 错位的 15% 舒适区跳过重滚动”。
  useEffect(() => {
    const handleDragState = (dragging: boolean) => {
      if (dragging) {
        // 拖动进度条期间持续强制同步：让 force 一直为 true，不被 500ms 定时器复位，
        // 否则长拖动中途被复位后“舒适区”节流会让高亮行跟不上进度条。
        setForceScroll(true, true)
      } else {
        // 拖动结束：保持一小段时间让最后一段定位动画落位，再复位。
        if (forceScrollTimer.current) clearTimeout(forceScrollTimer.current)
        forceScrollTimer.current = setTimeout(() => {
          forceScrollRef.current = false
          forceScrollTimer.current = null
        }, 500)
      }
    }
    const handleSetProgress = () => {
      bgResumePendingRef.current = false
      resumeAutoReturnRef.current = false
      bgReturningUntilRef.current = 0
      setForceScroll(true)
    }
    // 后台回前台/自动续播的播放事件不强制瞬跳（交给自动回位同速的平滑返回）
    const handlePlay = () => {
      if (bgResumePendingRef.current || resumeAutoReturnRef.current || Date.now() < bgReturningUntilRef.current) return
      setForceScroll(true)
    }
    global.app_event.on('progressDragState', handleDragState)
    global.app_event.on('setProgress', handleSetProgress)
    global.app_event.on('play', handlePlay)
    return () => {
      global.app_event.off('progressDragState', handleDragState)
      global.app_event.off('setProgress', handleSetProgress)
      global.app_event.off('play', handlePlay)
    }
  }, [setForceScroll])

  // 「引擎当前行号」的镜像：重置 effect 不能再把 line 放进依赖（原因见下），
  // 但首跳又必须用最新行号，故用 ref 镜像替代依赖项。
  const latestLineRef = useRef(line)
  latestLineRef.current = line
  // 首跳等待标记：切歌 / 异步歌词到达后会换 key 重新挂载 FlatList，
  // 必须等新列表内容布局完成（onContentSizeChange）再定位，
  // 否则会在“马上要被卸载的旧列表”上定位，位置随后丢失。
  const pendingInitialScrollRef = useRef(false)
  // 首跳兜底定时器：万一 onContentSizeChange 未触发，也要解除暂停并定位，
  // 避免列表永久卡在暂停态（不跟随播放滚动）。
  const pendingInitialScrollTimerRef = useRef<NodeJS.Timeout | null>(null)
  // handleScrollToActive 的稳定引用：重置 effect 不把它放进依赖项（否则其引用变化会连带触发重置）。
  const handleScrollToActiveRef = useRef(handleScrollToActive)
  useEffect(() => {
    handleScrollToActiveRef.current = handleScrollToActive
  }, [handleScrollToActive])
  // 歌词内容版本号：内容变化时给 FlatList 换 key 强制重新挂载。
  // 重新挂载的首次渲染会按 initialNumToRender（= 整首歌行数）把每一行都渲染一次并完成
  // onLayout 实测 —— 只在“已挂载列表”上换 data 时 FlatList 只渲染当前窗口，
  // 首播位置之前/之后的大量行永远不被渲染、行高只能估算，累计偏移因此持续偏差
  // （高亮行越走越偏的直接原因之一）。
  const [lyricKey, setLyricKey] = useState(0)
  // 首次挂载不必换 key（首挂本身就会按 initialNumToRender 渲染整首），只在后续内容变化时换。
  const isFirstLyricKeyRef = useRef(true)
  useEffect(() => {
    if (isFirstLyricKeyRef.current) {
      isFirstLyricKeyRef.current = false
      return
    }
    setLyricKey(key => key + 1)
  }, [lyricLines])

  // 仅歌词内容真正变化（切歌 / 异步歌词到达）时才重置行高缓存并重新挂载列表。
  // ⚠️ 依赖项里【绝不能】放 line / active：
  // 修复前依赖了 line，导致【每切一行】都执行一次 reset() —— 清空全部实测行高、把列表
  // 拽回顶部、并把平滑跟随基准归零。清空之后累计偏移只能用 defaultHeight（54pt）等
  // 估算值累加，而两行及以上的歌词行真实高度约 71pt，每行少算约 17pt，于是偏移随播放
  // 逐行偏小、高亮行越来越靠下（用户录屏中的现象：高亮行从居中一路漂到屏幕下方）。
  // active 同理：切页只应重新定位，不该清空缓存（下面的 [active] effect 负责定位）。
  useEffect(() => {
    // 切歌时取消仍在跑的固定时长回位（不取消会跟下面的归零抢偏移）。
    if (scrollCancelRef.current) {
      scrollCancelRef.current()
      scrollCancelRef.current = null
    }
    // 新歌词 = 新列表：重新收起首帧，等这一份歌词定位落地后再显形。
    resetInitialPositioned()
    lyricScrollLayoutRef.current.reset()
    lastScrolledLineRef.current = -1
    lineRef.current.prevLine = 0
    lineRef.current.line = 0
    // 标记等待首跳：等新列表 onContentSizeChange 里再定位；
    // 期间暂停连续滚动循环，避免它按刚归零的行号把旧列表拽回顶部造成闪动。
    pendingInitialScrollRef.current = true
    isPauseScrollRef.current = true
    // 切歌 / 歌词内容变化时一并收起手动定位浮层：浮层的行高与歌词行都是按下那一刻的快照，
    // 换歌后这份快照已经属于上一首，留着会看到虚线停在新歌的列表上（浮层本身不会自动消失）。
    dragStartOffsetRef.current = null
    isOverlayShownRef.current = false
    playLineRef.current?.setVisible(false)
    if (!flatListRef.current) return
    flatListRef.current.scrollToOffset({ offset: 0, animated: false })
    scrollYRef.current = 0
    // 平滑跟随基准同步归零，避免切歌后循环把列表从旧位置拽回顶部。
    smoothOffsetRef.current = 0
    smoothVelocityRef.current = 0
    lastWrittenOffsetRef.current = -1
    lastFrameTsRef.current = 0
    glideStartTsRef.current = -1
    lineChangeTsRef.current = -1
    glideStartedRef.current = true
    lastContinuousIndexRef.current = -1
    // 上一首歌排队中的非强制滑动请求随之作废：它的落点是按**旧歌词表**算出来的偏移，
    // 留着会在新歌里滑到一个毫无关系的行位置。
    pendingGlideRef.current = null
    if (!lyricLines.length) {
      pendingInitialScrollRef.current = false
      isPauseScrollRef.current = false
      // 没有歌词就没有「开头」可闪，直接放行（避免整页永久隐藏）。
      markInitialPositioned()
      return
    }

    // 切歌/异步歌词到达后，必须强制下一次 line 更新时立即定位到当前高亮行。
    // 否则 play/setProgress 事件可能晚于 line 更新，forceScrollRef 仍为 false，
    // 导致高亮行无法居中。
    setForceScroll(true)

    // 兜底：onContentSizeChange 未触发时也要解除暂停并定位（见 pendingInitialScrollTimerRef 注释）
    if (pendingInitialScrollTimerRef.current) clearTimeout(pendingInitialScrollTimerRef.current)
    pendingInitialScrollTimerRef.current = setTimeout(() => {
      pendingInitialScrollTimerRef.current = null
      if (!pendingInitialScrollRef.current) return
      pendingInitialScrollRef.current = false
      isPauseScrollRef.current = false
      let target = Math.max(0, latestLineRef.current)
      const hint = getPausedLineHint()
      if (hint >= 0 && hint !== target) {
        target = hint
        lineRef.current.prevLine = lineRef.current.line
        lineRef.current.line = hint
        try { lrcAnchorToTime(playerState.progress.nowPlayTime * 1000, false) } catch {}
      }
      handleScrollToActiveRef.current(target, true)
      markInitialPositioned()
    }, 800)
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [lyricLines])

  useEffect(() => {
    if (line < 0) return
    lineRef.current.prevLine = lineRef.current.line
    lineRef.current.line = line
    if (!flatListRef.current || isPauseScrollRef.current) {
      activeRef.current = active
      return
    }

    // 非歌词页（封面页）时，歌词时钟仍在推进，但不在后台逐帧驱动 FlatList 滚动，
    // 避免 PagerView 横向滑页时与歌词的逐秒 scrollToIndex 抢帧导致卡顿。
    // 但换行时仍做一次**无动画**落位：这样切到歌词页的第一帧就已经在当前行，
    // 不会先露顶部（0:00 附近）再跳 —— 也就不需要遮罩/隐藏列表。
    if (!active) {
      activeRef.current = active
      // 引擎行可能滞后（冷启动停在 0）：暂停态按进度条的行先滚过去，封面页的小歌词切页时
      // 歌词页已经在正确位置，不会再从开头滑一下。
      const hint = getPausedLineHint()
      handleScrollToActive(Math.max(lineRef.current.line, hint), true)
      return
    }

    // 从封面页切回歌词页的“上升沿”这一次强制立刻定位（force=true）：
    // 否则本 effect 比 [active] effect 先执行，会先发一个 animated:true 的舒适区动画滚动，
    // 高亮行就“慢慢滚”到目标，而非立即到位。
    const force = (forceScrollRef.current || !activeRef.current) && !bgResumePendingRef.current && !resumeAutoReturnRef.current && Date.now() >= bgReturningUntilRef.current
    activeRef.current = active
    // 拖动进度条 / 跳转 / 恢复播放等用户动作（force）期间立即无动画定位；
    // 普通播放推进交给每帧连续滚动循环（scrollToActiveContinuous），实现平滑上移而非逐行跳变。
    if (force) {
      handleScrollToActive(lineRef.current.line, true)
    }
  }, [line, active, handleScrollToActive, getPausedLineHint])

  // 【第 198 轮】暂停态进度事件（常见于冷启动恢复）：歌词页在屏幕外也要把列表滚到
  // 进度对应的行。否则引擎行还停在 0 时列表一直留在开头，切页首帧就会闪一下再拉回来。
  useEffect(() => {
    if (active || isPlay || isPauseScrollRef.current) return
    if (!(pausedPosition > 0) || !lyricLines.length) return
    const target = getPausedLineHint()
    if (target < 0 || target === positionedLineRef.current) return
    positionedLineRef.current = target
    lineRef.current.prevLine = lineRef.current.line
    lineRef.current.line = target
    handleScrollToActive(target, true)
  }, [active, isPlay, pausedPosition, lyricLines, getPausedLineHint, handleScrollToActive])

  // 每帧连续平滑滚动循环：歌词页激活【且正在播放】且非用户手动滚动时，基于外推时钟精确时间驱动歌词连续上移。
  // iOS 后台 / 锁屏时 rAF 暂停（歌词停滚无妨）；前台播放每帧（~16ms）定位，消除原来的行级跳变。
  // 暂停即取消 rAF（cancel，而不是把滚动速度改 0 / 让循环空转）：暂停时时钟冻结，
  // 循环体每帧都算不出位移只会早退，但帧请求照样被逐帧唤醒——停帧才真正省下 JS 线程与
  // 渲染树的这份常驻开销。恢复播放时 effect 重跑、重新起帧。
  useEffect(() => {
    if (!active) return
    // 双门控：播放态 × 歌词页可见性，任一不满足即取消 rAF（cancel，不是把速度改 0 / 让循环空转）。
    // 暂停期间用户可能手动滚动歌词/拖动进度条：恢复播放的首帧必须像「手动滚动恢复」一样
    // 以列表真实位置为平滑基准（见下面 wasPauseRef 分支），否则会被暂停前的旧基准拽回去。
    // 被压栈页盖住（panelVisible=false）时同样停帧 —— 屏幕不可见却仍在逐帧 scrollToOffset，
    // 是纯粹的耗电/发热（120Hz 解锁后成本翻倍），恢复首帧走同一条「重取基准」路径。
    // 退后台也停帧（界面不可见）。单独一条：它只重取基准、不置「瞬时到位」，
    // 回前台按列表真实位置平滑追上当前行即可。
    if (!appActive) {
      wasPauseRef.current = true
      bgResumePendingRef.current = true
      return
    }
    if (!isPlay || !panelVisible) {
      wasPauseRef.current = true
      // 循环被整段停掉 = 用户「切走」了（暂停 / 被压栈页盖住），恢复首帧要瞬时到位
      if (!bgResumePendingRef.current) resumeInstantRef.current = true
      return
    }
    let rafId = 0
    // 循环存活标记：handleScrollToActive 的非强制分支据此决定「自己滚」还是「排给循环」
    // （单写者不变式，见 isScrollLoopRunningRef 声明处）。门控比循环体自身还严一档：
    // 只有真的起了 rAF 才算「在跑」。
    isScrollLoopRunningRef.current = true
    const loop = (ts: number) => {
      if (isPauseScrollRef.current) {
        wasPauseRef.current = true
      } else if (flatListRef.current && lyricLines.length) {
        // 从暂停（用户手动滚动/拖动歌词）恢复的首帧：把平滑基准重置为列表真实位置，
        // 避免沿用暂停前的旧基准把列表瞬间拽回去。
        if (wasPauseRef.current) {
          wasPauseRef.current = false
          smoothOffsetRef.current = scrollYRef.current
          smoothVelocityRef.current = 0
          lastWrittenOffsetRef.current = scrollYRef.current
          lastFrameTsRef.current = ts
          // 恢复首帧不承接暂停前的切行滑动/停留窗口：lastContinuousIndexRef 置 -1 后，
          // 下一帧按「跳变」处理立即起滑，不会先干等 600ms。
          glideStartTsRef.current = -1
          lineChangeTsRef.current = -1
          glideStartedRef.current = true
          lastContinuousIndexRef.current = -1
          // 切回来（被盖住 / 暂停后恢复）的首帧：直接把高亮行瞬时定位到正中，不再从
          // 切走前的旧位置滑 600ms 追上来（用户第 12 轮第 1 条「要实时显示歌词加载位置」）。
          // 走既有的 force 通道：scrollToOffset({animated:false}) + 把平滑基准与切行滑动
          // 状态（pendingGlide/glide/hold/lastContinuousIndex）全部对齐到目标；随后本帧的
          // scrollToActiveContinuous 因目标已一致而无事可做，不会再把列表拽回去。
          // 用 ref 取最新的 handleScrollToActive（本 effect 的依赖里只有 lyricLines，
          // 闭包里的那份可能落后于 pagerHeight 变化）。
          if (resumeInstantRef.current) {
            resumeInstantRef.current = false
            bgResumePendingRef.current = false
            handleScrollToActiveRef.current(lineRef.current.line, true)
          } else if (bgResumePendingRef.current) {
            // 后台回前台：不瞬跳，交给下面的滑行分支按「自动回位」同速滑回当前行
            bgResumePendingRef.current = false
            resumeAutoReturnRef.current = true
          }
        }
        scrollToActiveContinuous(ts)
      }
      rafId = requestAnimationFrame(loop)
    }
    rafId = requestAnimationFrame(loop)
    return () => {
      isScrollLoopRunningRef.current = false
      cancelAnimationFrame(rafId)
    }
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [active, isPlay, panelVisible, appActive, lyricLines])

  // 从封面页切回歌词页时，立即把歌词时钟重锚到真实音频位置，并强制把当前行定位到【正中】
  // （viewPosition 0.5，不再是历史上的 42%——42% 与「高亮行居中」的要求冲突），
  // 避免“长暂停后再播放 / 重开后”高亮行姗姗来迟、与音频不同步。
  // 【第 195 轮】改 useLayoutEffect：切页这一拍先把列表滚到当前行，再让这一帧上屏，
  // 配合首帧遮罩，彻底消掉「先露开头再被拉回」的可见帧。
  useLayoutEffect(() => {
    if (!active) return

    // 先用同步的播放进度做一次立即重锚（播放中重启 ticker 从该位置推进），
    // 再按歌词引擎当前行定位；不等待原生 getPosition Promise，保证切页首个
    // 布局帧就显示接近真实位置的高亮行。
    // 切回本页时，上一屏残留的手动定位态/浮层/倒计时一律作废。
    isPauseScrollRef.current = false
    dragStartOffsetRef.current = null
    isOverlayShownRef.current = false
    playLineRef.current?.setVisible(false)
    if (scrollTimoutRef.current) {
      clearTimeout(scrollTimoutRef.current)
      scrollTimoutRef.current = null
    }
    const cachedPosition = playerState.progress.nowPlayTime
    let immediateLine = lineRef.current.line
    // 播放中引擎就是实时行：绝不用 1Hz 轮询的进度条重锚（可能落后引擎一行，
    // 会把行往回翻并重播当前行缩放动画）。只有暂停/恢复态才以进度条为准。
    if (!playerState.isPlay && Number.isFinite(cachedPosition) && cachedPosition >= 0) {
      immediateLine = getLineIndexForTime(cachedPosition * 1000)
      if (immediateLine >= 0 && immediateLine !== lineRef.current.line) {
        lineRef.current.prevLine = lineRef.current.line
        lineRef.current.line = immediateLine
        try { lrcAnchorToTime(cachedPosition * 1000, false) } catch {}
      }
    }
    // 列表当前停的行和这次激活要显示的行不一致（冷启动引擎行滞后）：先把首帧收起来，
    // 等本次强制定位落地后再显形 —— 彻底消掉「先露开头一帧」。
    if (immediateLine >= 0 && positionedLineRef.current !== immediateLine) resetInitialPositioned()
    setForceScroll(true)
    handleScrollToActive(immediateLine, true)
    positionedLineRef.current = immediateLine
    requestAnimationFrame(() => {
      handleScrollToActive(lineRef.current.line, true)
      positionedLineRef.current = lineRef.current.line
      markInitialPositioned()
    })

    // 再用音频引擎真实位置校正一次，纠正切歌/恢复播放时 store 进度尚未更新的情况。
    void getPosition().then((p) => {
      if (p == null || !playerState.musicInfo.id) return
      const pLine = getLineIndexForTime(p * 1000)
      if (pLine >= 0 && pLine !== lineRef.current.line) {
        try { lrcAnchorToTime(p * 1000, playerState.isPlay) } catch {}
      }
      requestAnimationFrame(() => {
        setForceScroll(true)
        handleScrollToActive(lineRef.current.line, true)
        markInitialPositioned()
      })
    })

    // 【用户第 61 轮】大歌词首帧未对齐的兜底：行高是动态测量、页面高度也来自 onLayout，
    // 激活后的头几百毫秒内列表可能还没排完，第一次强制定位会被钳住。这里按进度条时间
    // 再补几次强制定位（同一行，无动画），确保大歌词与进度条落在同一行。
    const retryTimers = [80, 200, 450, 800].map(ms => setTimeout(() => {
      // 播放中只校正布局，不改行（行由歌词引擎实时推进）；进度条轮询可能落后一行，
      // 用它重锚会触发当前行缩放动画重播。
      if (playerState.isPlay) {
        setForceScroll(true)
        handleScrollToActiveRef.current(Math.max(0, lineRef.current.line), true)
        return
      }
      const position = playerState.progress.nowPlayTime
      if (!Number.isFinite(position) || position < 0) return
      const target = getLineIndexForTime(position * 1000)
      if (target < 0) return
      if (target !== lineRef.current.line) {
        try { lrcAnchorToTime(position * 1000, false) } catch {}
        lineRef.current.prevLine = lineRef.current.line
        lineRef.current.line = target
      }
      setForceScroll(true)
      handleScrollToActiveRef.current(target, true)
    }, ms))
    return () => {
      retryTimers.forEach(timer => clearTimeout(timer))
    }
  }, [active, getLineIndexForTime, handleScrollToActive, setForceScroll, markInitialPositioned, resetInitialPositioned])

  // 页面真实高度（onLayout）到来后用精确高度把高亮行重新定位到中央，
  // 修正首次用估算高度（winHeight-180）计算偏移、导致切到歌词页时高亮行偶发不居中的问题。
  useEffect(() => {
    if (!active || pageHeight <= 0 || isPauseScrollRef.current) return
    handleScrollToActive(lineRef.current.line, true)
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [pageHeight, active])

  // 记录当前滚动偏移（供“舒适区感知滚动”判断）＋手动定位期间喂浮层。
  // 偏移那一支只写 ref，不触发重渲染；浮层那一支只会让浮层自身重渲染（列表与歌名块不动）。
  const handleScroll = useCallback((e: NativeSyntheticEvent<NativeScrollEvent>) => {
    const nativeEvent = e.nativeEvent
    scrollYRef.current = nativeEvent.contentOffset.y
    scrollInfoRef.current = nativeEvent
    // 仅手动定位期间喂浮层：自动跟随期间每帧都有一次 scrollToOffset → onScroll，
    // 此时浮层是隐藏的，喂它只会白白让一个看不见的组件每帧重渲染。
    // dragStartOffsetRef 只在 handleScrollBeginDrag 里赋值、在收起浮层的每条路径上都清空，
    // 因此它非空就等价于「用户正按着歌词」——比用 isPauseScrollRef 更准：
    // 后者在「进入歌词页 / 切歌后等布局就位」的窗口里也是 true，
    // 那期间的程序化滚动（scrollToOffset）不该把浮层弹出来。
    if (dragStartOffsetRef.current == null) return
    if (!isOverlayShownRef.current) {
      if (Math.abs(nativeEvent.contentOffset.y - dragStartOffsetRef.current) < OVERLAY_SHOW_MOVE) return
      isOverlayShownRef.current = true
      playLineRef.current?.setVisible(true)
    }
    playLineRef.current?.updateScrollInfo(nativeEvent)
    // 拖动期间按节流重推浮层的几何快照（2026-10-13 第 73 轮）。
    // 此前 pushPlayLineLayout 只在 handleScrollBeginDrag 里跑一次 = 「按下那一刻的行高快照」。
    // 行高在首屏全渲染完成后本已稳定（removeClippedSubviews=false + initialNumToRender
    // = 整首行数），但 LyricScrollLayout.updateLineHeight 有两条**改写行高**的分支
    //（译文行异步到达、横屏已播放行 bold 化），它们会同时清空累计偏移缓存 ——
    // 快照一旦与缓存脱钩，浮层下面那段线性扫描就会按旧行高选中错误的行：时间标签与虚线
    // 压着的行对不上，用户看到的就是「辅助线卡着（内容不再跟着手指走）」。
    // 现在拖动期间持续刷新，浮层与列表始终同源。用节流而非每帧：getLineHeights 是
    // O(行数) 的数组构造 + 一次 setState，而浮层本来就在每个滚动帧重渲染，10Hz 的增量可忽略。
    const now = Date.now()
    if (now - lastPlayLineLayoutTsRef.current >= PLAY_LINE_LAYOUT_REFRESH_MS) {
      lastPlayLineLayoutTsRef.current = now
      pushPlayLineLayoutRef.current()
    }
  }, [])

  const handleLineLayout = useCallback<LineProps['onLayout']>((lineNum, height, _width, isActive) => {
    const layout = lyricScrollLayoutRef.current
    const wasMeasured = layout.isMeasured(lineNum)
    // 把该行是否有翻译传给布局，使其未测量行估算能区分「无翻译/有翻译」两类真实平均高度，
    // 避免快进/快退到中后段时高亮行偏高/偏低一行。
    // isActive：激活态高度只用于该行自身定位，不计入累计偏移（见 LyricScrollLayout 说明）。
    layout.updateLineHeight(lineNum, height, !!(lyricLines[lineNum]?.extendedLyrics?.length), isActive)
    if (!active || isPauseScrollRef.current) return
    const current = lineRef.current.line
    // 当前行首次测量（切歌/跳转后激活行真实高度就位），或非激活行首次测量导致累计偏移变化时，
    // 防抖回正：避免跳到中段后估算误差让高亮行一直停在非居中位置。
    if (lineNum === current || (!wasMeasured && lineNum < current)) {
      scheduleRecentre()
    }
  }, [active, scheduleRecentre, lyricLines])

  // 小屏/大屏切换时同步估算行高，保证滚动定位偏移计算准确。
  useEffect(() => {
    lyricScrollLayoutRef.current.setDefaultHeight(isSmallWindow ? 40 : 54)
  }, [isSmallWindow])

  // 【第 55 轮第 1 条】单击歌词**不再**跳转播放（用户报「点一下歌词就跳走」，是误触来源）。
  // 改为双击跳转：两次点击落在**同一行**、间隔 < LYRIC_DOUBLE_TAP_MS 才算一次双击。
  // 状态放 ref 不放 state：单击时只写这个 ref，不触发任何重渲染（点一下歌词不应该让
  // 整个歌词列表重算）；index 一起记，相邻两下点在不同行时按「新的第一次」重新计时，
  // 不会把「点 A 行、紧接着点 B 行」误判成双击 B。
  // 想从某一行开始播的另一条路是拖动歌词后点浮层右侧的播放三角（handlePlayLine），
  // 那条通道本轮一字未动。
  const lastLineTapRef = useRef<{ index: number, at: number }>({ index: -1, at: 0 })
  const handleLinePress = useCallback((index: number) => {
    // 【第 249 轮】暂停时没有自动跟随循环：单击歌词行如果正处于手动定位/偏离态，
    // 立即回位到当前加载进度（播放时由循环跟随，这里统一兜底）。虚线随之收起。
    if (isPauseScrollRef.current || isOverlayShownRef.current) {
      isPauseScrollRef.current = false
      dragStartOffsetRef.current = null
      isOverlayShownRef.current = false
      playLineRef.current?.setVisible(false)
      if (scrollTimoutRef.current) {
        clearTimeout(scrollTimoutRef.current)
        scrollTimoutRef.current = null
      }
      handleScrollToActive(lineRef.current.line, true)
    }
    const now = Date.now()
    const lastTap = lastLineTapRef.current
    if (lastTap.index !== index || now - lastTap.at > LYRIC_DOUBLE_TAP_MS) {
      // 单击（或换了一行）：只记时间戳，不 seek、不清定位态、不动列表。
      lastLineTapRef.current = { index, at: now }
      return
    }
    // 双击：以下与「单击即跳转」时代的行为完全一致（清定位态 + seek + 强制定位到该行）。
    lastLineTapRef.current = { index: -1, at: 0 }
    if (scrollTimoutRef.current) {
      clearTimeout(scrollTimoutRef.current)
      scrollTimoutRef.current = null
    }
    if (scrollCancelRef.current) {
      scrollCancelRef.current()
      scrollCancelRef.current = null
    }
    isPauseScrollRef.current = false
    // 【第 243 轮】双击 seek 不再立刻收起浮层：点击算一次操作，浮层保持可见，
    // 1.5s 后由 armIdleReturn 统一隐藏并回位（与三角 seek 同一口径）。
    dragStartOffsetRef.current = null
    isOverlayShownRef.current = true
    playLineRef.current?.setVisible(true)
    armIdleReturn()
    const line = lyricLines[index]
    if (line) {
      // 对齐上游：行跳转（双击）只 seek 音频（setProgress），歌词行不立即镜像——歌词跟
      // 引擎事件走（seek 落点出声时 playing 事件重锚到落点行）。此前的
      // lrcSyncToTime 立即镜像会让行提前跳到目标、而音频还在放旧内容/缓冲。
      global.app_event.setProgress(line.time / 1000)
    }
    // 双击歌词行属于主动跳转：强制让歌词列表立即、无动画地定位到被点行，
    // 越过“舒适区 15%”节流与动画延迟，使高亮行与音频（及进度条）绝对同步跟随。
    setForceScroll(true)
    handleScrollToActive(index, true)
  }, [lyricLines, setForceScroll, handleScrollToActive])

  // useCallback 稳定 renderItem：依赖项均为稳定引用或低频变化值（line 每行切换变化一次），
  // 配合 LrcLine 的 memo 比较器，行切换时只有新旧激活两行重渲染。
  const renderItem: FlatListType['renderItem'] = useCallback(({ item, index }: { item: Line, index: number }) => {
    return <LrcLine line={item} lineNum={index} activeLine={line} onLayout={handleLineLayout} onPress={handleLinePress} isSmallWindow={isSmallWindow} wordsByIndex={wordsByIndex} pageActive={active} pageOnTop={lyricTickEnabled} lineWidth={lyricContentWidth} />
  }, [line, handleLineLayout, handleLinePress, isSmallWindow, wordsByIndex, active, lyricTickEnabled, lyricContentWidth])
  const getkey: FlatListType['keyExtractor'] = (_item, index) => `${index}`

  const handlePageLayout = useCallback(({ nativeEvent }: LayoutChangeEvent) => {
    const h = Math.round(nativeEvent.layout.height)
    if (h > 0) {
      pageHeightRef.current = h
      if (h !== pageHeight) setPageHeight(h)
    }
  }, [pageHeight])

  // 列表内容尺寸就绪（切歌换 key 重新挂载后的首批布局完成）：执行等待中的首跳定位。
  // 用最新行号镜像（latestLineRef），而不是 lineRef.current.line（刚被重置为 0 或残留旧歌行号）。
  const handleContentSizeChange = useCallback(() => {
    if (pendingInitialScrollTimerRef.current) {
      clearTimeout(pendingInitialScrollTimerRef.current)
      pendingInitialScrollTimerRef.current = null
    }
    if (!pendingInitialScrollRef.current) return
    pendingInitialScrollRef.current = false
    isPauseScrollRef.current = false
    let target = Math.max(0, latestLineRef.current)
    // 暂停态优先按进度条换算：引擎行可能还停在 0，直接用进度条的行，首帧就不会是开头。
    const hint = getPausedLineHint()
    if (hint >= 0 && hint !== target) {
      target = hint
      lineRef.current.prevLine = lineRef.current.line
      lineRef.current.line = hint
      try { lrcAnchorToTime(playerState.progress.nowPlayTime * 1000, false) } catch {}
    }
    handleScrollToActiveRef.current(target, true)
    positionedLineRef.current = target
    // 首跳已落地：放行首帧（见 initialPositioned 注释）。
    markInitialPositioned()
  }, [markInitialPositioned, getPausedLineHint])

  return (
    <View
      style={{ flex: 1, width: '100%' }}
      onLayout={handlePageLayout}
      onTouchStart={() => { isTouchingRef.current = true }}
      onTouchEnd={() => { isTouchingRef.current = false }}
      onTouchCancel={() => { isTouchingRef.current = false }}
      collapsable={false}
    >
      <FlatList
        // key 随歌词内容变化：强制重新挂载，使 initialNumToRender（整首行数）生效，
        // 首屏把每一行都渲染一次并完成实测（详见上方 lyricKey 注释）。
        key={lyricKey}
        data={lyricLines}
        renderItem={renderItem}
        keyExtractor={getkey}
        onContentSizeChange={handleContentSizeChange}
        // 首帧定位落地前隐藏（页面此时在屏幕外）；定位落地后立即显形，避免切页看到开头一帧。
        style={{ height: pageHeight > 0 ? pageHeight : pagerHeight, width: '100%', opacity: initialPositioned ? 1 : 0 }}
        // 【第 175 轮】量一次列表宽度：缩放锚点补偿按「文本可用宽度」算。
        onLayout={({ nativeEvent }) => {
          const w = Math.round(nativeEvent.layout.width)
          if (w > 0) setLyricBoxWidth(prev => prev === w ? prev : w)
        }}
        // 歌词列表从顶部排布，当前行由 scrollToOffset(viewPosition 0.5) 定位到【中央】；
        // 不再用 justifyContent:'center' 整体垂直居中——那样是把整个列表当成一个块居中，
        // 歌词少时会整页被顶到中间、上下同时露白（即用户反馈的“被空白遮住 / 下面空白”）。
        // 这里改为「首尾各补 50% 视高留白」：内容仍从顶部开始排布，只是让第一行/最后一行
        // 也有足够空间滚到正中，行为与横屏歌词页一致。留白值必须与滚动计算的 paddingV 相等。
        contentContainerStyle={{
          paddingHorizontal: isSmallWindow ? 12 : 20,
          paddingTop: pageHeight > 0 ? pageHeight * 0.5 : 0,
          paddingBottom: pageHeight > 0 ? pageHeight * 0.5 : 0,
        }}
        ref={flatListRef}
        showsVerticalScrollIndicator={false}
        onScroll={handleScroll}
        // 仅记录偏移，不触发重渲染；16ms 让手动滚动轨迹更平滑，同时记录精度更高。
        scrollEventThrottle={16}
        // 上下限不做弹性回弹：越界惯性会把「停手 1.5s 后回位」拖长，也容易和回位动画抢偏移。
        bounces={false}
        alwaysBounceVertical={false}
        overScrollMode="never"
        onScrollBeginDrag={handleScrollBeginDrag}
        onScrollEndDrag={onScrollEndDrag}
        onMomentumScrollBegin={onMomentumScrollBegin}
        // 惯性结束才算真正停手：把回位倒计时重新起算（见 onMomentumScrollEnd 注释）
        onMomentumScrollEnd={onMomentumScrollEnd}
        // 首屏把整首歌的歌词行全部渲染一次（而不是只渲染前 60 行）：
        // 每行高度只能由 onLayout 实测，未渲染过的行只能用「已测量行平均高度」估算。
        // 一旦播放中途拖动进度条跳到中后段，FlatList 只会渲染目标附近的窗口，
        // 开头这批行与窗口之间会留下一段“永远不渲染”的行，它们的行高只能靠估算；
        // 只要这段里出现两行及以上的长句（真实行高约为单行的 2 倍），累计偏移就会持续偏差，
        // 表现为高亮行整段偏低/偏高、怎么都回不到正中。全部渲染一次后所有行高均为实测值，
        // 累计偏移无估算误差，高亮行任何情况下都能精确居中（同时消除“歌词不全载”）。
        // 行高实测值会被 LyricScrollLayout 长期缓存，之后 FlatList 正常回收行也不影响精度。
        initialNumToRender={Math.max(lyricLines.length, 60)}
        windowSize={21}
        maxToRenderPerBatch={30}
        updateCellsBatchingPeriod={10}
        // 不向 FlatList 注册 getItemLayout：改用动态测量，避免“虚拟行 + 变高行 + 估算高度”
        // 在滚动时造成的歌词行定位错乱 / 空白缺失（即用户反馈的“滑动时歌词不全载”）。
        // 滚动目标偏移由 LyricScrollLayout 的缓存累计行高计算（O(1)）。
        extraData={[line, wordsByIndex]}
        // 禁用 removeClippedSubviews：iOS FlatList 在动态行高下回收屏幕外行后，
        // 配合 getItemLayout 估算高度常导致歌词行重绘失败 / 出现空白缺失。
        removeClippedSubviews={false}
        {...panResponder.panHandlers}
      />
      {
        // 歌词手动定位浮层：虚线压在容器正中（= 高亮行被 handleScrollToActive 居中的位置），
        // 拖动时实时跟随。topPercent 必须与定位用的 viewPosition 一致（都是 0.5），
        // 否则虚线会压在高亮行的上一行。
        isShowLyricProgress ? (
          <PlayLine ref={playLineRef} topPercent={0.5} onPlayLine={handlePlayLine} />
        ) : null
      }
    </View>
  )
}

const styles = createStyle({
  line: {
    paddingTop: 12,
    paddingBottom: 12,
  },
  lineText: {
    textAlign: 'center',
    // fontSize: 16,
    // lineHeight: 20,
    // paddingTop: 5,
    // paddingBottom: 5,
    // opacity: 0,
  },
  lineTranslationText: {
    textAlign: 'center',
    // fontSize: 13,
    // lineHeight: 17,
    paddingTop: 5,
    // paddingBottom: 5,
  },
})
