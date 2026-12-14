import { memo } from 'react'
import { View } from 'react-native'

import CheckBoxItem from '../../components/CheckBoxItem'
import { useSettingValue } from '@/store/setting/hook'
import { useI18n } from '@/lang'
import { updateSetting } from '@/core/common'
import { createStyle } from '@/utils/tools'

export default memo(() => {
  const t = useI18n()
  const enable = useSettingValue('player.audioVisualization')
  const setEnable = (value: boolean) => {
    updateSetting({ 'player.audioVisualization': value })
  }

  return (
    <View style={styles.content}>
      <CheckBoxItem
        check={enable}
        onChange={setEnable}
        helpDesc={t('setting_play_audio_visualization_tip')}
        label={t('setting_play_audio_visualization')}
      />
    </View>
  )
})

const styles = createStyle({
  content: {
    marginTop: 5,
  },
})
