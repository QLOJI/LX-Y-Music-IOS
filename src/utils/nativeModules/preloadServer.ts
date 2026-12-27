import { NativeEventEmitter, NativeModules } from 'react-native'

export interface PreloadDownloadEvent {
  token: string
  type: 'done' | 'error'
  statusCode: number
  bytesWritten: number
  message: string
}

interface NativePreloadServerModule {
  startDownload?: (token: string, url: string, path: string, ext: string) => void
  cancel?: (token: string) => void
  cancelAll?: () => void
  getUrl?: (token: string, ext: string) => Promise<string | null>
  addListener?: (eventName: string) => void
  removeListeners?: (count: number) => void
}

const PreloadServer = NativeModules.LXPreloadServer as NativePreloadServerModule | undefined
const emitter = PreloadServer && typeof PreloadServer.addListener == 'function' && typeof PreloadServer.removeListeners == 'function'
  ? new NativeEventEmitter(PreloadServer as any)
  : null

// 【第 310 轮】原生「整曲预下载 + 本机流式服务」模块（iOS: AppDelegate.mm 的 LXPreloadServerModule；
// Android: cn.toside.music.mobile.preload.LXPreloadServerModule）。模块缺失（旧包 / 测试环境）时全部降级为 no-op。
export const isPreloadServerSupported = () =>
  typeof PreloadServer?.startDownload == 'function' && typeof PreloadServer?.getUrl == 'function'

export const startPreloadDownload = (token: string, url: string, path: string, ext: string) => {
  PreloadServer?.startDownload?.(token, url, path, ext)
}

export const cancelPreloadDownload = (token: string) => {
  PreloadServer?.cancel?.(token)
}

export const cancelAllPreloadDownloads = () => {
  PreloadServer?.cancelAll?.()
}

// 返回 http://127.0.0.1:<port>/preload/<token>.<ext>；token 不在登记表里（已失败/已取消）时返回 null
export const getPreloadServerUrl = async(token: string, ext: string): Promise<string | null> => {
  if (typeof PreloadServer?.getUrl != 'function') return null
  return (await PreloadServer.getUrl(token, ext).catch(() => null)) ?? null
}

export const onPreloadDownloadEvent = (listener: (event: PreloadDownloadEvent) => void) => {
  if (!emitter) return () => {}
  const subscription = emitter.addListener('LXPreloadDownload', listener)
  return () => {
    subscription.remove()
  }
}
