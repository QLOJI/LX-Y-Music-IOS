import { memo, useMemo } from 'react'
import { createStyle } from '@/utils/tools'
import { useTheme } from '@/store/theme/hook'
import Text from './Text'
// const menuItemHeight = 42
// const menuItemWidth = 100

const styles = createStyle({
  text: {
    // paddingLeft: 4,
    // paddingRight: 4,
    // borderRadius: 2,
    // lineHeight: 12,
    // marginTop: 2,
    marginRight: 5,
    fontWeight: '400',
    // marginRight: 5,
    // marginBottom: 2,
    // alignSelf: 'flex-start',
    alignSelf: 'center',
  },
})

export type BadgeType = 'normal' | 'secondary' | 'tertiary' | 'sq' | 'hq' | 'vip'

export const getBadgeTextColor = (type: BadgeType, theme: LX.ActiveTheme): string => {
  switch (type) {
    case 'normal': return theme['c-badge-primary']
    case 'vip': return 'rgb(214, 69, 65)' // A strong red color
    case 'sq': return '#ffa900' // Golden yellow
    case 'hq': return '#007aff' // Blue
    case 'secondary': return '#b22222' // Brownish red / Dark red (24bit)
    case 'tertiary': return theme['c-badge-secondary']
    default: return theme['c-badge-primary']
  }
}

export default memo(({ type = 'normal', size = 9, children }: { type?: BadgeType, size?: number, children: string }) => {
  const theme = useTheme()
  // console.log(visible)
  const colors = useMemo(() => ({
    textColor: getBadgeTextColor(type, theme),
  }), [type, theme])

  return (
    <Text style={styles.text} size={size} color={colors.textColor}>
      {children}
    </Text>
  )
})
