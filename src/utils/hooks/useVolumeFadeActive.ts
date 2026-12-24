import { useEffect, useState } from 'react'
import { getVolumeFadeActive, subscribeVolumeFadeActive } from '@/plugins/player/volumeFade'

/** 【第 278 轮】音量渐入/渐出（含预约与斜坡）是否在途：可视化据此在暂停后继续绘制随音量淡出 */
export const useVolumeFadeActive = () => {
  const [active, setActive] = useState(getVolumeFadeActive)
  useEffect(() => {
    setActive(getVolumeFadeActive())
    return subscribeVolumeFadeActive(setActive)
  }, [])
  return active
}
