import { forwardRef, useImperativeHandle, useRef, useState } from 'react'
import { TouchableOpacity, ScrollView } from 'react-native'
import Dialog, { type DialogType } from '@/components/common/Dialog'
import Text from '@/components/common/Text'
import { createStyle } from '@/utils/tools'
import { useI18n } from '@/lang'

export interface Artist {
  id: string | number
  name: string
}

export interface ArtistSelectorModalType {
  show: (artists: Artist[], onSelect: (artist: Artist) => void) => void
}

export default forwardRef<ArtistSelectorModalType, {}>((props, ref) => {
  const dialogRef = useRef<DialogType>(null)
  const t = useI18n()
  const [visible, setVisible] = useState(false)
  const [artists, setArtists] = useState<Artist[]>([])
  const onSelectRef = useRef<(artist: Artist) => void>(() => {})

  useImperativeHandle(ref, () => ({
    show(artists, onSelect) {
      setArtists(artists)
      onSelectRef.current = onSelect
      if (visible) dialogRef.current?.setVisible(true)
      else {
        setVisible(true)
        requestAnimationFrame(() => dialogRef.current?.setVisible(true))
      }
    },
  }))

  const handleSelect = (artist: Artist) => {
    dialogRef.current?.setVisible(false)
    // 【第 260 轮】等 RN Modal 真正卸载（Modal.tsx 里淡出 250ms + 300ms 卸载冗余）再导航。
    // 以前是隐藏的同一拍就 push 原生页：Modal 还没撤、栈已经开始动，
    // iOS 上会留下不可见宿主吞触摸 / 导航栈错乱（用户看到「选完艺人后底部 tab 点不动」）。
    setTimeout(() => {
      onSelectRef.current(artist)
    }, 350)
  }

  return visible ? (
    <Dialog ref={dialogRef} title={t('select_artist')}>
      <ScrollView>
        {artists.map(artist => (
          <TouchableOpacity key={artist.id} style={styles.item} onPress={() => { handleSelect(artist) }}>
            <Text>{artist.name}</Text>
          </TouchableOpacity>
        ))}
      </ScrollView>
    </Dialog>
  ) : null
})

const styles = createStyle({
  item: {
    paddingVertical: 15,
    paddingHorizontal: 20,
    borderBottomWidth: 1,
    borderBottomColor: 'rgba(0,0,0,0.05)',
  },
})
