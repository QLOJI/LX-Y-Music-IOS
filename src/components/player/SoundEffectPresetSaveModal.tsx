import { forwardRef, useImperativeHandle, useRef, useState } from 'react'
import { View } from 'react-native'

import ConfirmAlert, { type ConfirmAlertType } from '@/components/common/ConfirmAlert'
import Input, { type InputType } from '@/components/common/Input'
import Text from '@/components/common/Text'
import { useTheme } from '@/store/theme/hook'
import { createStyle, toast } from '@/utils/tools'
import { useI18n } from '@/lang'

interface NameInputType {
  getText: () => string
  setText: (text: string) => void
  focus: () => void
}

const NameInput = forwardRef<NameInputType, {}>((props, ref) => {
  const theme = useTheme()
  const [text, setText] = useState('')
  const inputRef = useRef<InputType>(null)

  useImperativeHandle(ref, () => ({
    getText() {
      return text.trim()
    },
    setText(value) {
      setText(value)
    },
    focus() {
      inputRef.current?.focus()
    },
  }))

  return (
    <Input
      ref={inputRef}
      value={text}
      onChangeText={setText}
      style={{ ...styles.input, backgroundColor: theme['c-primary-input-background'] }}
      clearBtn
    />
  )
})

export interface SoundEffectPresetSaveModalType {
  show: (options: { title: string, onSave: (name: string) => Promise<void> | void, defaultName?: string }) => void
}

export default forwardRef<SoundEffectPresetSaveModalType, {}>((props, ref) => {
  const alertRef = useRef<ConfirmAlertType>(null)
  const inputRef = useRef<NameInputType>(null)
  const [visible, setVisible] = useState(false)
  const [title, setTitle] = useState('')
  const saveHandlerRef = useRef<((name: string) => Promise<void> | void) | null>(null)
  const savingRef = useRef(false)
  const t = useI18n() as (key: string, val?: Record<string, string | number | boolean>) => string

  useImperativeHandle(ref, () => ({
    show({ title, onSave, defaultName = '' }) {
      setTitle(title)
      saveHandlerRef.current = onSave
      if (visible) {
        alertRef.current?.setVisible(true)
        requestAnimationFrame(() => {
          inputRef.current?.setText(defaultName)
          inputRef.current?.focus()
        })
      } else {
        setVisible(true)
        requestAnimationFrame(() => {
          alertRef.current?.setVisible(true)
          requestAnimationFrame(() => {
            inputRef.current?.setText(defaultName)
            inputRef.current?.focus()
          })
        })
      }
    },
  }))

  const handleConfirm = async() => {
    if (savingRef.current) return
    const name = (inputRef.current?.getText() ?? '').slice(0, 20)
    if (!name) {
      toast(t('input_error'))
      return
    }
    savingRef.current = true
    try {
      await saveHandlerRef.current?.(name)
      inputRef.current?.setText('')
    } catch (err) {
      console.warn('save sound effect preset failed:', err)
    } finally {
      savingRef.current = false
      // 【第 278 轮】无论保存成败都收掉弹窗（失败也不把用户困在弹窗里）；保存成功时
      // onSave 已把新列表写回 SoundEffectControl 的 state，下方预设行当拍显示新预设
      alertRef.current?.setVisible(false)
    }
  }

  return visible ? (
    <ConfirmAlert
      ref={alertRef}
      title={title}
      onConfirm={() => { void handleConfirm() }}
      onCancel={() => {
        inputRef.current?.setText('')
      }}>
      <View style={styles.content}>
        <Text style={styles.label}>{t('setting_play_sound_effect_preset_name')}</Text>
        <NameInput ref={inputRef} />
      </View>
    </ConfirmAlert>
  ) : null
})

const styles = createStyle({
  content: {
    // 【第 289 轮】不用 gap：确认框内容在 ScrollView 里，gap 不计入内容高度 → 底部输入框
    // 被裁掉一截（下面圆角没了、文字看起来也不居中）。间距改由 label 的 marginBottom 承担，
    // 再留底部余量兜住行高误差。
    paddingBottom: 8,
  },
  label: {
    marginBottom: 10,
  },
  input: {
    flexGrow: 1,
  },
})
