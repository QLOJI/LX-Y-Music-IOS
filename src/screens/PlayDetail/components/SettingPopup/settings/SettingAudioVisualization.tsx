import { View } from 'react-native'
import { useSettingValue } from '@/store/setting/hook'
import { updateSetting } from '@/core/common'
import { useI18n } from '@/lang'
import CheckBox from '@/components/common/CheckBox'
import styles from './style'

export default () => {
  const t = useI18n()
  const enable = useSettingValue('player.audioVisualization')
  const setEnable = (enable: boolean) => {
    updateSetting({ 'player.audioVisualization': enable })
  }

  return (
    <View style={styles.container}>
      <View style={styles.content}>
        <CheckBox
          check={enable}
          variant="plain"
          label={t('play_detail_setting_audio_visualization')}
          onChange={setEnable}
        />
      </View>
    </View>
  )
}
