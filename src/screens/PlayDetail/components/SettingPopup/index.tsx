import { forwardRef, useImperativeHandle, useRef, useState } from 'react'
import { ScrollView, View } from 'react-native'
import Popup, { type PopupType, type PopupProps } from '@/components/common/Popup'
import { useI18n } from '@/lang'

import SettingVolume from './settings/SettingVolume'
import SettingPlaybackRate from './settings/SettingPlaybackRate'
import SettingLrcFontSize from './settings/SettingLrcFontSize'
import SettingLrcZoom from './settings/SettingLrcZoom'
import SettingLrcAlign from './settings/SettingLrcAlign'
import SettingMiniLyricAlign from './settings/SettingMiniLyricAlign'
import SettingMiniLyricKaraoke from './settings/SettingMiniLyricKaraoke'
import SettingLyricProgress from './settings/SettingLyricProgress'
import SettingCoverSpin from '@/screens/PlayDetail/components/SettingPopup/settings/SettingCoverSpin.tsx'
import SettingCoverShape from './settings/SettingCoverShape'
import SettingCoverSize from './settings/SettingCoverSize'
import SettingSoundEffect from './settings/SettingSoundEffect'
import SettingAudioVisualization from './settings/SettingAudioVisualization'

export interface SettingPopupProps extends Omit<PopupProps, 'children'> {
  direction: 'vertical' | 'horizontal'
}

export interface SettingPopupType {
  show: () => void
}

export default forwardRef<SettingPopupType, SettingPopupProps>(({ direction, ...props }, ref) => {
  const [visible, setVisible] = useState(false)
  const popupRef = useRef<PopupType>(null)
  // console.log('render import export')
  const t = useI18n()

  useImperativeHandle(ref, () => ({
    show() {
      if (visible) popupRef.current?.setVisible(true)
      else {
        setVisible(true)
        requestAnimationFrame(() => {
          popupRef.current?.setVisible(true)
        })
      }
    },
  }))

  return visible ? (
    <Popup ref={popupRef} title={t('play_detail_setting_title')} {...props}>
      <ScrollView>
        <View onStartShouldSetResponder={() => true}>
          <SettingVolume />
          <SettingPlaybackRate />
          <SettingSoundEffect />
          <SettingLrcFontSize direction={direction} />
          {/* 【第 171 轮】当前歌词行缩放紧跟字体大小：同属大歌词的字号类设置 */}
          <SettingLrcZoom direction={direction} />
          <SettingCoverSize />
          <SettingLrcAlign />
          <SettingMiniLyricAlign />
          {/* 逐字高亮紧邻小歌词对齐：同属小歌词展示设置 */}
          <SettingMiniLyricKaraoke />
          {/* 歌词拖动定位浮层开关：同属歌词交互设置 */}
          <SettingLyricProgress />
          <SettingCoverSpin />
          {/* 方形封面置于旋转开关之后：两者互斥，紧邻便于用户对照（方形时旋转被忽略） */}
          <SettingCoverShape />
          <SettingAudioVisualization />
        </View>
      </ScrollView>
    </Popup>
  ) : null
})
