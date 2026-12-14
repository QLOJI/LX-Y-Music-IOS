import { useMemo } from 'react'
import { useWindowSize } from '@/utils/hooks'

/**
 * 各界面统一的「左右留白」比例：屏宽的 4%（百分比，随分辨率缩放）。
 *
 * 之前各页用固定 dp（24 / 32）或 LandscapeCentered 的写死 maxWidth（760 / 1000），
 * 不同分辨率下换算出的左右边距不一样 ⇒ 切页时文字/布局横向错位。
 * 统一改成「屏宽 × 4%」后，任意分辨率下每一页的左右留白比例相同，对齐且不会错位。
 *
 * 用法：在页头 / 内容容器上以行内样式覆盖 `paddingHorizontal: usePageHorizontalInset()`。
 * （createStyle 在模块加载时就固化了，无法读 hook，故必须行内覆盖。）
 */
export const PAGE_H_INSET_RATIO = 0.04

/** 屏宽 6% 的左右留白（pt，取整）。带一个最小值兜底，窄屏也不至于贴边。 */
export const usePageHorizontalInset = (): number => {
  const { width } = useWindowSize()
  return useMemo(() => Math.max(12, Math.round(width * PAGE_H_INSET_RATIO)), [width])
}

/** iPad / 宽屏判定阈值：iPhone 最宽 ~430pt，iPad 竖屏 744+、横屏 1024+，不会误伤手机。 */
export const PAD_LAYOUT_MIN_WIDTH = 700

/**
 * 【第 264 轮】仅 iPad / 宽屏生效的页面留白：返回屏宽 4% 的左右边距，手机返回 null。
 * 调用方用 `padInset != null ? { paddingHorizontal: padInset } : null` 覆盖静态样式，
 * 这样 iPad 各页左基准线统一到屏宽 4%，手机完全走原来的固定 padding（零改动）。
 */
export const usePadPageInset = (): number | null => {
  const { width } = useWindowSize()
  return useMemo(
    () => width >= PAD_LAYOUT_MIN_WIDTH ? Math.max(12, Math.round(width * PAGE_H_INSET_RATIO)) : null,
    [width],
  )
}
