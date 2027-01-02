import { updateSetting } from '@/core/common'
import { useI18n } from '@/lang'
import { createStyle } from '@/utils/tools'
import { memo } from 'react'
import { View } from 'react-native'
import { useSettingValue } from '@/store/setting/hook'

import CheckBoxItem from '../../components/CheckBoxItem'
import { applyBluetoothLyricSetting } from '@/core/init/player/lyric'

export default memo(() => {
  const t = useI18n()
  const isBluetoothLyricInTitle = useSettingValue('player.isBluetoothLyricInTitle')
  const setBluetoothLyricInTitle = (isBluetoothLyricInTitle: boolean) => {
    updateSetting({ 'player.isBluetoothLyricInTitle': isBluetoothLyricInTitle })
    applyBluetoothLyricSetting()
  }

  return (
    <View style={styles.content}>
      <CheckBoxItem
        check={isBluetoothLyricInTitle}
        onChange={setBluetoothLyricInTitle}
        label={t('setting_play_bluetooth_lyric_in_title')}
        helpDesc={t('setting_play_bluetooth_lyric_in_title_desc')}
      />
    </View>
  )
})

const styles = createStyle({
  content: {
    marginTop: 5,
  },
})
