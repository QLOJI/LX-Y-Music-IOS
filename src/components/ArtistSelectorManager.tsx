import { useEffect, useRef, useState } from 'react'
import ArtistSelectorModal, { type ArtistSelectorModalType, type Artist } from './ArtistSelectorModal'
import commonState from '@/store/common/state'

export default ({ componentId }: { componentId: string }) => {
  const modalRef = useRef<ArtistSelectorModalType>(null)
  const [visible, setVisible] = useState(false)

  useEffect(() => {
    const handleShow = (artists: Artist[], onSelect: (artist: Artist) => void, targetComponentId?: string) => {
      // 【第 260 轮】只让「发起页」的那一份弹：
      //   · 有 target：必须与自己的 componentId 相同；
      //   · 没有 target（旧调用）：只允许当前栈顶那一页。
      // 否则 Home 与播放详情页各挂一份，弹窗会跑到主界面上，选中后导航栈也是错的。
      if (targetComponentId) {
        if (targetComponentId !== componentId) return
      } else {
        const topId = commonState.componentIds[commonState.componentIds.length - 1]?.id
        if (componentId !== topId) return
      }
      if (visible) {
        modalRef.current?.show(artists, onSelect)
      } else {
        setVisible(true)
        requestAnimationFrame(() => {
          modalRef.current?.show(artists, onSelect)
        })
      }
    }

    global.app_event.on('showArtistSelector', handleShow)

    return () => {
      global.app_event.off('showArtistSelector', handleShow)
    }
  }, [visible, componentId])

  return visible ? <ArtistSelectorModal ref={modalRef} /> : null
}
