import { PixelRatio } from 'react-native'
import { scaleSizeW } from '@/utils/pixelRatio'

export const marginLeftRaw = 15
export const marginLeft = scaleSizeW(marginLeftRaw)

/** 横屏控制按钮行上下内边距（StyleSheet 原值，不随字号缩放） */
export const CONTROL_ROW_PADDING_V = 10

/**
 * 横屏上一首 / 播放暂停 / 下一首按钮的边长（dp）。
 * 严格复刻 lx-music-mobile-1.9.4-master 的算法与结果：
 *   1.9.4 左栏固定占屏宽 45%，Player 用 flexGrow 吃掉封面固定高之后的剩余高度，
 *   ControlBtn 行高即剩余高度；按钮尺寸取
 *   min(行高 × 0.65, (行宽 - marginLeft) × 0.52 × 0.3) × fontSize，
 *   下限 BTN_WIDTH × 1.1。
 * 1.9.4 的像素缩放没有「1.2 × pixelRatio」上限，这里按原口径单独计算，
 * 保证与 1.9.4 在同一屏幕上按钮尺寸完全一致。
 */
export const getHorizontalControlBtnSize = (
  winWidth: number,
  winHeight: number,
  statusBarHeight: number,
) => {
  const pixelRatio = PixelRatio.get()
  const minSide = Math.min(winWidth, winHeight)
  const maxSide = Math.max(winWidth, winHeight)
  // 1.9.4 pixelRatio.ts：scale = min(screenPxW / 375, screenPxH / 667, 3.1)，再 / pixelRatio 得到 dp 倍率
  const legacyScale = Math.min(
    (minSide * pixelRatio) / 375,
    (maxSide * pixelRatio) / 667,
    3.1,
  ) / pixelRatio
  const fontSize = global.lx.fontSize
  const legacySize = (value: number) => Math.floor(value * legacyScale) * fontSize

  const headerHeight = legacySize(42)
  const leftPaddingBottom = legacySize(10)
  // 1.9.4 Horizontal/Pic.tsx：封面容器固定高 contentHeight，占可用高的 66%
  let contentHeight = (winHeight - statusBarHeight - headerHeight) * 0.66
  contentHeight -= contentHeight * (fontSize - 1) * 0.2
  const leftInnerHeight = winHeight - statusBarHeight - leftPaddingBottom
  // Player flexGrow:1 吃掉剩余高度
  const playerHeight = Math.max(0, leftInnerHeight - headerHeight - contentHeight)
  // PlayInfo：容器高 26（缩放）+ marginVertical 5（未参与缩放）× 2
  const playInfoHeight = legacySize(26) + 10
  const controlRowHeight = Math.max(0, playerHeight - playInfoHeight)

  const legacyMarginLeft = legacySize(15)
  const legacyBtnWidth = legacySize(32)
  // 1.9.4 左栏宽度固定 45% 屏宽
  const leftWidth = winWidth * 0.45
  const controlRowWidth = Math.max(0, leftWidth - legacyMarginLeft)
  const widthLimit = (controlRowWidth - legacyMarginLeft) * 0.52 * 0.3
  const minSize = legacyBtnWidth * 1.1
  return Math.max(Math.min(controlRowHeight * 0.65, widthLimit) * fontSize, minSize)
}
