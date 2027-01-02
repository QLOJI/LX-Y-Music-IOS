import { AppState, BackHandler, Dimensions, NativeEventEmitter, NativeModules, Platform } from 'react-native'

const { UtilsModule } = NativeModules
const isIOS = Platform.OS === 'ios'

// UtilsModule 在 iOS/Android 均有原生实现（见 ios/AppDelegate.mm）。
// 以下导出对 iOS 上不存在/不适用的方法做平台守卫，统一降级以避免调用 undefined。

// iOS 无 UtilsModule 原生实现，所有导出在 iOS 上安全降级，避免调用 undefined 崩溃。

export const exitApp = (): void => {
  // iOS 退出应用须走 RN 标准出口（BackHandler.exitApp 在 iOS 为 no-op，符合 App Store 规范）
  BackHandler.exitApp()
}

export const getSupportedAbis = isIOS
  ? async(): Promise<string[]> => []
  : (UtilsModule.getSupportedAbis as () => Promise<string[]>)

export const installApk = isIOS
  ? (_filePath: string, _fileProviderAuthority: string): void => {}
  : (filePath: string, fileProviderAuthority: string) =>
      UtilsModule.installApk(filePath, fileProviderAuthority)

export const screenkeepAwake = () => {
  if (global.lx.isScreenKeepAwake) return
  global.lx.isScreenKeepAwake = true
  // iOS/Android 均有 UtilsModule.screenkeepAwake 原生实现（iOS 用 idleTimerDisabled 保持常亮）
  UtilsModule.screenkeepAwake?.()
}
export const screenUnkeepAwake = () => {
  if (!global.lx.isScreenKeepAwake) return
  global.lx.isScreenKeepAwake = false
  UtilsModule.screenUnkeepAwake?.()
}

// Android 启动界面（Android 专有；iOS 由 LaunchScreen.storyboard 承担，调用为 no-op）
export const hideSplash = () => {
  if (isIOS || !UtilsModule?.hideSplash) return
  UtilsModule.hideSplash()
}

// 【第 225 轮】点击切页前立即清 PagerView 的 animating / 交互闩锁，避免第一发 setPage
// 被原生 Manager 丢弃后干等 350ms 重发（用户感知为「卡一下才跳」）。
export const healPagerViews = () => {
  if (!isIOS) return
  UtilsModule.healPagerViews?.()
}

// 【第 232 轮】小歌词区域的隐形按钮：原生 tap 手势只识别点击，滑动不拦（见 AppDelegate）。
export const attachPagerTap = (reactTag: number) => {
  if (!isIOS) return
  UtilsModule.attachPagerTap?.(reactTag)
}

export const detachPagerTap = (reactTag: number) => {
  if (!isIOS) return
  UtilsModule.detachPagerTap?.(reactTag)
}

export const addPagerTapListener = (callback: (event: any) => void) => {
  if (!isIOS) return { remove: () => {} }
  return new NativeEventEmitter(UtilsModule).addListener('pagerTap', callback)
}

// 【第 227 轮】点击切页直达原生 goTo（同一主线程先清闩锁再动画），绕开 JS 命令队列竞争。
export const setPagerPage = (
  reactTag: number,
  index: number,
  animated = true,
  onDone?: (ok: boolean) => void,
): boolean => {
  if (!isIOS) {
    onDone?.(false)
    return false
  }
  const fn = UtilsModule.setPagerPage
  if (typeof fn !== 'function') {
    onDone?.(false)
    return false
  }
  fn(reactTag, index, animated, (result: unknown[]) => {
    onDone?.(result?.[0] === true)
  })
  return true
}

// 【第 227 轮】真挖洞：给视图层加 even-odd 遮罩，中心孔透明，透出下层页面背景。
export const setViewHole = (reactTag: number, radius: number) => {
  if (!isIOS) return
  UtilsModule.setViewHole?.(reactTag, radius)
}

export const clearViewHole = (reactTag: number) => {
  if (!isIOS) return
  UtilsModule.clearViewHole?.(reactTag)
}

/**
 * 【第 124 轮】返回转场开始：刷新仍处于暂停态的液态玻璃冻结帧（不解除暂停）。
 *
 * 为什么必须走原生直通而不是 paused prop：玻璃的账本覆盖门（componentIds）要等 RNN
 * screenPopped 才翻，返回命令派发时它还是「被覆盖」；JS 那 50ms 的放行一拍在它面前
 * 根本不生效，返回整段展示的都是推页前的冻结帧，动画收尾才刷新。
 * 原生侧对每块暂停玻璃做一次恢复路径的完整复位（重采 + 同步 present），isPaused 不变。
 */
export const refreshLiquidGlassFrames = () => {
  if (!isIOS) return
  UtilsModule.refreshLiquidGlassFrames?.()
}

/**
 * 【第 160 轮】转场窗口硬闸：窗口内原生死死按住采景（不采任何新帧）。
 *
 * 返回收尾「透过画面整体平移一段再回来」= 转场中间采到的一帧。UIKit 外观回调的时机
 * 与动画是否可见都不可靠（快照式/自定义转场时，真实视图可能一动不动），只有 JS 的
 * beginNavTransitionWindow 知道整段窗口的起止。
 */
export const setLiquidGlassNavTransition = (active: boolean): void => {
  if (!isIOS) return
  if (typeof UtilsModule?.setLiquidGlassNavTransition != 'function') return
  UtilsModule.setLiquidGlassNavTransition(active)
}

/**
 * 【第 268 轮】背景内容变了（动态背景切换 / 主题切换）：放开玻璃「返回后保持冻结帧」，
 * 让底栏/迷你播放器玻璃立刻按新背景重采，不再等用户轻滑一下才更新。
 */
export const notifyLiquidGlassContentChanged = (): void => {
  if (!isIOS) return
  UtilsModule.notifyLiquidGlassContentChanged?.()
}

/**
 * 把 RNN 的 Toast 浮层窗口提到 App 主窗口之上（2026-10-02 用户第 6 条）。
 *
 * 背景：RNN 的 overlay 不是普通视图，而是独立 UIWindow（RNNOverlayManager →
 * RNNOverlayWindow），windowLevel 与 App 主窗口**同为 UIWindowLevelNormal**。
 * 同级窗口按「后建者在上」排序，因此只要主窗口被 makeKeyAndVisible（例如原生文件面板
 * 关闭后的 LXEnsureKeyWindow），或出现后建的原生面板窗口，浮层就被压到下面 ——
 * 现象是「播放详情页等位置的下载按钮点了没有任何反馈（浮层其实已创建，只是看不见）」。
 *
 * 原生侧 LXRaiseOverlayWindows 把浮层统一提到 UIWindowLevelAlert + 1。
 * 旧构建里没有这个方法：这里用 typeof 判定安全降级，调用方无需 try/catch，
 * 也不会在未更新的包上抛错（注意：该方法必须用包含本次原生改动的新构建才生效）。
 */
export const raiseOverlayWindows = (): void => {
  if (!isIOS) return
  if (typeof UtilsModule?.raiseOverlayWindows != 'function') return
  UtilsModule.raiseOverlayWindows()
}

/**
 * 【第 39 轮第 1 条】与 raiseToastOverlay 是**同一个原生调用**，这里给「除 Toast 之外
 * 还需要浮层在最上层」的场景一个说得通的名字 —— 当前唯一使用者是同步方式选择框
 * （navigation/components/SyncModeModal.tsx）：它挂在 RNN overlay 窗口里，和主窗口同层，
 * 一旦被 makeKeyAndVisible 的主窗口 / 后建的原生面板压到下面，用户看到的就是
 * 「数据同步界面状态永远停在『等待选择同步方式...』」—— 选择框其实已经挂载并画好了
 * （JS 侧的 visible 标记为 true，握手看门狗的让行条件因此永远成立），只是窗口被压在底下。
 * 幂等：原生侧只在 windowLevel 不等于目标值时才写，重复调用无副作用。
 *
 * 兼容性：旧构建里没有 raiseOverlayWindows 原生方法，这里安全降级为 no-op（不抛错）。
 */
export const raiseSyncModeOverlay = raiseOverlayWindows

/** Toast 浮层提层：与 raiseOverlayWindows 同一实现（保留既有调用点与契约字面量）。 */
export const raiseToastOverlay = raiseOverlayWindows

/**
 * 把本地图片文件写进系统相册（iOS 相册，用户照片 App 里直接可见）。
 *
 * 【第 21 轮·优化 2（2026-10-03）】用户报「长按封面点『下载封面』无效」：旧实现把封面
 * 写进应用沙盒的 Pictures 目录，用户在任何系统相册里都看不到那个文件，等于没保存。
 * 现在走 PHPhotoLibrary 写入相册（原生实现见 AppDelegate.mm 的 UtilsModule
 * saveImageToPhotosLibrary）。调用方必须先把图片落成真实文件。
 *
 * 返回值三态，调用方据此分流：
 *   true  —— 已写入相册（用户的照片 App 里能看到）
 *   false —— 用户在权限弹窗拒绝 / 写入失败（原生 reject 已统一折算成 false）
 *   null  —— 原生方法不可用（旧构建未包含该实现），调用方回退到沙盒落盘
 * 不向外抛异常：权限被拒是常规路径，按返回值处理即可。
 */
export const saveImageToPhotosLibrary = async(filePath: string): Promise<boolean | null> => {
  if (!isIOS) return null
  if (typeof UtilsModule?.saveImageToPhotosLibrary != 'function') return null
  try {
    const result = await (UtilsModule.saveImageToPhotosLibrary as (path: string) => Promise<boolean>)(filePath)
    return result === true
  } catch {
    return false
  }
}

export const getWIFIIPV4Address = isIOS
  ? async(): Promise<string> => ''
  : (UtilsModule.getWIFIIPV4Address as () => Promise<string>)

export const getDeviceName = async(): Promise<string> => {
  if (isIOS) return 'iPhone'
  return UtilsModule.getDeviceName().then((deviceName: string) => deviceName || 'Unknown')
}

/**
 * 当前安装包的版本号（iOS 取 CFBundleShortVersionString，CI 构建时按日期注入，如 20260926）。
 * package.json 里的 version 只是打包时的快照，可能与实际安装的包不一致，
 * 所以「关于」页展示版本号必须走这里从运行中的主包读取；原生不可用时返回空串，由调用方回退。
 */
export const getVersionInfo = async(): Promise<string> => {
  try {
    if (isIOS && typeof UtilsModule.getVersionInfo == 'function') {
      const version = await (UtilsModule.getVersionInfo() as Promise<string>)
      return version || ''
    }
  } catch {}
  return ''
}

export const isNotificationsEnabled = isIOS
  ? async(): Promise<boolean> => true
  : (UtilsModule.isNotificationsEnabled as () => Promise<boolean>)

export const requestNotificationPermission = async() =>
  new Promise<boolean>((resolve) => {
    if (isIOS) {
      // iOS 走系统标准通知授权，此处视为已授权（具体授权由系统弹窗处理）
      resolve(true)
      return
    }
    let subscription = AppState.addEventListener('change', (state) => {
      if (state != 'active') return
      subscription.remove()
      setTimeout(() => {
        void isNotificationsEnabled().then(resolve)
      }, 1000)
    })
    UtilsModule.openNotificationPermissionActivity().then((result: boolean) => {
      if (result) return
      subscription.remove()
      resolve(false)
    })
  })

export const shareText = async(shareTitle: string, title: string, text: string): Promise<void> => {
  if (isIOS) {
    // iOS 使用系统分享面板由调用方兜底（Alert），此处不调用不存在的原生模块
    return
  }
  UtilsModule.shareText(shareTitle, title, text)
}

export const getSystemLocales = async(): Promise<string> => {
  if (isIOS) {
    try {
      // RN 0.7x 提供 SettingsManager；旧版本回退到本地化
      const SettingsManager = (NativeModules as any).SettingsManager
      if (SettingsManager?.settings?.AppleLocale) return SettingsManager.settings.AppleLocale as string
      if (SettingsManager?.settings?.AppleLanguages?.[0]) return SettingsManager.settings.AppleLanguages[0] as string
    } catch {}
    return 'zh-CN'
  }
  return UtilsModule.getSystemLocales()
}

export const onScreenStateChange = (handler: (state: 'ON' | 'OFF') => void): (() => void) => {
  if (isIOS) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('screen-state', (event) => {
    handler(event.state as 'ON' | 'OFF')
  })

  return () => {
    eventListener.remove()
  }
}

export const getWindowSize = async(): Promise<{ width: number, height: number }> => {
  // iOS 未实现 UtilsModule.getWindowSize，回退到 Dimensions（返回逻辑像素的物理像素当量）
  if (Platform.OS !== 'android' || !UtilsModule?.getWindowSize) {
    const { width, height, scale } = Dimensions.get('window')
    return { width: width * scale, height: height * scale }
  }
  return UtilsModule.getWindowSize()
}

export const getCutoutLeftPx = async(): Promise<number> => {
  // 仅安卓有刘海（挖孔屏）偏移概念；iOS 使用安全区，无需额外偏移
  if (Platform.OS !== 'android' || !UtilsModule?.getCutoutLeftPx) return 0
  return UtilsModule.getCutoutLeftPx()
}

export const onWindowSizeChange = (
  handler: (size: { width: number, height: number }) => void,
): (() => void) => {
  if (isIOS) return () => {}
  UtilsModule.listenWindowSizeChanged()

  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('screen-size-changed', (event) => {
    handler(event as { width: number, height: number })
  })

  return () => {
    eventListener.remove()
  }
}

export const onRemoteCommand = (
  handler: (event: { command: string, position?: number }) => void,
): (() => void) => {
  if (!isIOS) return () => {}
  // iOS：原生 UtilsModule 会监听 MPRemoteCommandCenter 并把命令通过 remote-command 事件转发给 JS
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('remote-command', (event) => {
    handler(event as { command: string, position?: number })
  })
  return () => {
    eventListener.remove()
  }
}

// Android：App 快捷方式（长按图标 / App Shortcuts）带来的 播放/暂停/上一首/下一首
export const onShortcutCommand = (
  handler: (command: string) => void,
): (() => void) => {
  if (isIOS || !UtilsModule) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('shortcut-command', (event) => {
    const command = event?.command
    if (typeof command == 'string' && command) handler(command)
  })
  return () => {
    eventListener.remove()
  }
}

// 【第 31 轮·条六】蓝牙音频设备接入 / 移除（原生比对路由变化前后两条路由有没有蓝牙输出：
// A2DP / HFP / BLE，从「没有」翻成「有」或反过来才发 —— 只比有无不比端口明细，
// 通话时的 A2DP↔HFP 换挡不算设备变化）。用户要求：连接或断开都暂停播放。
// 只看蓝牙 —— 有线耳机插拔仍走 headphones-disconnected。
export const onBluetoothDeviceChanged = (handler: () => void): (() => void) => {
  if (!UtilsModule) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('bluetooth-device-changed', () => {
    handler()
  })
  return () => {
    eventListener.remove()
  }
}

export const onHeadphonesDisconnected = (handler: () => void): (() => void) => {
  // iOS：原生 AppDelegate 监听 AVAudioSessionRouteChange，耳机拔出时转发
  // headphones-disconnected 事件。参考 Q-1515/lx-music-mobile ios-adaptation，
  // 播放器侧据此自动暂停。原生未就绪时安全降级为空订阅。
  if (!UtilsModule) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('headphones-disconnected', () => {
    handler()
  })
  return () => {
    eventListener.remove()
  }
}

// Tab 栏收起状态（iOS 26 风格）：原生滚动跟踪器维护，状态变化时才发事件
export const onTabBarCollapseChanged = (handler: (collapsed: boolean) => void): (() => void) => {
  if (!isIOS || !UtilsModule) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('tabBarCollapseChanged', (event: boolean | { collapsed: boolean }) => {
    handler(typeof event == 'boolean' ? event : !!event?.collapsed)
  })
  return () => {
    eventListener.remove()
  }
}

// 播放位置（原生歌词时钟 4Hz 外推位置，仅前台播放时发布）：替代 JS 侧桥接轮询
export const onPlayerPosition = (handler: (position: number, rate: number) => void): (() => void) => {
  if (!isIOS || !UtilsModule) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('player-position', (event: { position: number, rate: number }) => {
    if (typeof event?.position != 'number') return
    handler(event.position, typeof event.rate == 'number' ? event.rate : 1)
  })
  return () => {
    eventListener.remove()
  }
}

// 【第 125 轮】最后 10 秒预取触发（原生歌词时钟跨过门槛时发一次，**与前后台无关**）。
// JS 的 playProgressChanged 只在 App active 时发布，锁屏 / 灵动岛 / 后台没有进度拍，
// 预取在那些场景整条失联；这条事件补上唯一的触发源。
export const onPreloadNext = (handler: (position: number) => void): (() => void) => {
  if (!isIOS || !UtilsModule) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('preload-next', (event: { position?: number }) => {
    if (typeof event?.position != 'number') return
    handler(event.position)
  })
  return () => {
    eventListener.remove()
  }
}

// ≈ 上游 `seeked`（AVPlayer seek completion，源级无条件触发）：引擎真正到达落点时
// 原生转发（仅 AVPlayer 路径；nativeFlac 由其 playing 状态事件承担同一职责）
export const onPlayerSeeked = (handler: (position: number) => void): (() => void) => {
  if (!isIOS || !UtilsModule) return () => {}
  const eventEmitter = new NativeEventEmitter(UtilsModule)
  const eventListener = eventEmitter.addListener('player-seeked', (event: { position: number }) => {
    if (typeof event?.position != 'number') return
    handler(event.position)
  })
  return () => {
    eventListener.remove()
  }
}

// 点击收起按钮手动展开：保持展开直到下一次列表滚动离开顶部
export const setTabBarExpanded = (): void => {
  if (!isIOS || !UtilsModule?.setTabBarExpanded) return
  UtilsModule.setTabBarExpanded()
}

export const isIgnoringBatteryOptimization = async(): Promise<boolean> => {
  if (isIOS) return true
  return UtilsModule.isIgnoringBatteryOptimization()
}

export const requestIgnoreBatteryOptimization = async() =>
  new Promise<boolean>((resolve) => {
    if (isIOS) {
      resolve(true)
      return
    }
    let subscription = AppState.addEventListener('change', (state) => {
      if (state != 'active') return
      subscription.remove()
      setTimeout(() => {
        void isIgnoringBatteryOptimization().then(resolve)
      }, 1000)
    })
    UtilsModule.requestIgnoreBatteryOptimization().then((result: boolean) => {
      if (result) return
      subscription.remove()
      resolve(false)
    })
  })

// UI_MODE_TYPE_NORMAL = 1；iOS 无车机模式概念，直接返回普通模式
export const getUiMode = isIOS
  ? async(): Promise<number> => 1
  : (UtilsModule.getUiMode as () => Promise<number>)

export const adjustSystemMediaVolume = async(direction: 'up' | 'down'): Promise<void> => {
  if (isIOS) return Promise.resolve() // iOS 音量由系统侧键控制，无原生接口
  return UtilsModule.adjustSystemMediaVolume(direction)
}

export const setScreenOrientation = (orientation: 'landscape' | 'portrait' | 'auto'): void => {
  // iOS 无 UtilsModule.setScreenOrientation，横屏锁定由 RNN 的 layout.orientation 配置处理
  if (isIOS) return
  UtilsModule.setScreenOrientation(orientation)
}

// 锁屏/后台切歌：iOS 在音频停止后会很快挂起 App（Info.plist 的 UIBackgroundModes 仅 audio），
// 「获取下一首播放链接」的网络请求会被冻结，播放器就卡在暂停态不再跳歌。
// 切歌期间申请 UIApplication 的后台任务，为 JS 争取一段额外的后台执行时间。
// 同时只允许持有一个任务：连续切歌时复用，避免重复申请把系统给的预算耗光。
let backgroundTaskId: number | null = null

/** 【第 101 轮】原生记录的最后播放进度（与锁屏进度条同源、后台也一直更新）。
 *  返回 null = 没有可用记录（还没播过 / 字段不合法 / 老包没有这个方法）。 */
export const getSavedPlaybackProgress = async(): Promise<{ time: number, duration: number, savedAt: number } | null> => {
  if (!isIOS || !UtilsModule?.getSavedPlaybackProgress) return null
  try {
    const info = await (UtilsModule.getSavedPlaybackProgress as () => Promise<{ time: number, duration: number, savedAt: number }>)()
    if (!info || !(info.time >= 0) || !(info.duration > 0)) return null
    return info
  } catch {
    return null
  }
}

export const beginBackgroundTask = async(): Promise<void> => {
  if (!isIOS || !UtilsModule?.beginBackgroundTask) return
  if (backgroundTaskId != null) return
  try {
    const taskId = await (UtilsModule.beginBackgroundTask as () => Promise<number>)()
    // UIBackgroundTaskInvalid == 0，表示系统本次未分配后台时间
    if (typeof taskId == 'number' && taskId > 0) backgroundTaskId = taskId
  } catch {}
}

export const endBackgroundTask = (): void => {
  if (!isIOS || !UtilsModule?.endBackgroundTask) return
  if (backgroundTaskId == null) return
  const taskId = backgroundTaskId
  backgroundTaskId = null
  try {
    UtilsModule.endBackgroundTask(taskId)
  } catch {}
}

const blurredPicCacheKey = (uri: string, blurRadius: number) => `${uri}|${blurRadius}`

interface BlurredPicCacheEntry {
  /** 已模糊背景图本地地址；空串表示“平均色已到、地址还没到” */
  path: string
  /** 背景图平均色（#RRGGBB）；null 表示尚未取到 */
  color: string | null
}

// 已解析的模糊图地址 / 平均色，按「地址 + 半径」记在内存里。
// 原生落盘缓存只解决“不用重复模糊”，但页面每次挂载都要等一次异步桥调用才拿到地址，
// 这 1~2 帧里页面画不出背景（浅色主题是纯白）= 进页面「闪一下白色」。
// 记在内存后，同一张背景图（Home 与详情页共用同一个动态背景）第二次挂载即可【同步】拿到地址：
// 首帧直接画本地图，push 转场也能用平均色作容器背景色（见 navigation 的 getPushBackgroundColor）。
// 缓存文件被「清理缓存」删除时由图片 onError → invalidate 作废，不会留下空白底。
// 背景图随歌曲变化，这里只保留最近若干条（原生侧留 6 张，JS 侧留多一些覆盖最近听过的歌），
// 避免长时间播放让缓存无上限增长；被淘汰的条目最多让下次挂载多一次桥调用。
const MAX_BLURRED_PIC_CACHE = 16
const blurredPicCache = new Map<string, BlurredPicCacheEntry>()
const blurredPicPending = new Map<string, Promise<string | null>>()
const blurredPicColorPending = new Map<string, Promise<string | null>>()

const rememberBlurredPic = (cacheKey: string, patch: { path?: string, color?: string }) => {
  const entry = blurredPicCache.get(cacheKey)
  // 先删再插：让它成为“最新”的一条（Map 按插入顺序迭代，淘汰时取最旧的 key）
  if (entry) blurredPicCache.delete(cacheKey)
  blurredPicCache.set(cacheKey, entry
    ? { path: patch.path ?? entry.path, color: patch.color ?? entry.color }
    : { path: patch.path ?? '', color: patch.color ?? null })
  while (blurredPicCache.size > MAX_BLURRED_PIC_CACHE) {
    const oldest = blurredPicCache.keys().next()
    if (oldest.done) break
    blurredPicCache.delete(oldest.value)
  }
}

/** 同步读取已知的「已模糊背景图」本地地址；尚未解析过 / 不可用时返回 null。 */
export const getCachedBlurredPic = (uri: string | null | undefined, blurRadius: number): string | null => {
  if (!uri) return null
  const key = blurredPicCacheKey(uri, blurRadius)
  const cached = blurredPicCache.get(key)?.path
  if (cached) return cached
  // 【第 268 轮】JS 内存未命中时同步问一次原生落盘缓存（仅 stat）：跨会话 / 被淘汰后也能在
  // 首帧与 push 转场色里同步拿到本地图；模糊度 0 同样走这条链路（见原生 getBlurredPic）。
  if (isIOS && typeof UtilsModule?.getCachedBlurredPicSync == 'function') {
    try {
      const path = UtilsModule.getCachedBlurredPicSync(uri, blurRadius) as string | null
      if (typeof path == 'string' && path.length > 0) {
        rememberBlurredPic(key, { path })
        return path
      }
    } catch {}
  }
  return null
}

/**
 * 同步读取已知的「已模糊背景图平均色」（#RRGGBB）；尚未解析过 / 不可用时返回 null。
 * 用途：push 转场背景色与页面首帧底色——转场期间页面内容还没画出来，容器只有一块纯色，
 * 纯白（浅色主题）与整屏模糊封面的实际背景色差明显就是「转场闪白」，用平均色代替即可消除。
 */
export const getCachedBgPicColor = (uri: string | null | undefined, blurRadius: number): string | null => {
  if (!isIOS || !uri) return null
  const key = blurredPicCacheKey(uri, blurRadius)
  const cached = blurredPicCache.get(key)?.color
  if (cached) return cached
  // 【第 268 轮】同步读原生落盘的平均色文件（几十字节）：push 派发那一刻就能用上背景色。
  if (typeof UtilsModule?.getCachedBgPicColorSync == 'function') {
    try {
      const color = UtilsModule.getCachedBgPicColorSync(uri, blurRadius) as string | null
      if (typeof color == 'string' && color.length > 0) {
        rememberBlurredPic(key, { color })
        return color
      }
    } catch {}
  }
  return null
}

/** 作废某张背景图的本地记录（缓存文件被删除、图片加载失败时调用），下次挂载会重新向原生索取。 */
export const invalidateBlurredPic = (uri: string | null | undefined, blurRadius: number): void => {
  if (!uri) return
  blurredPicCache.delete(blurredPicCacheKey(uri, blurRadius))
}

/**
 * 取「已模糊的背景图」本地地址（file://...）。
 * 背景（动态背景 = 整屏封面 / 自定义背景图）原先由 Image 的 blurRadius 在每次挂载时重算，
 * 整屏图解码 + 模糊要几十毫秒，这段时间页面只有底色（浅色主题是纯白）= 进入页面「闪一下白色」。
 * 原生按 地址 + 半径 把模糊结果缓存到 Caches/lx_bg_blur（模糊算法与 RN 的 blurRadius 完全一致，
 * 观感不变），页面改用本地文件后首帧即可绘制。
 * 失败 / 原生未就绪 / 超时一律返回 null，调用方回退到 Image 的 blurRadius，不影响可用性。
 */
export const getBlurredPic = async(uri: string, blurRadius: number): Promise<string | null> => {
  if (!isIOS || !UtilsModule?.getBlurredPic || !uri || blurRadius < 0) return null
  const cacheKey = blurredPicCacheKey(uri, blurRadius)
  const cached = blurredPicCache.get(cacheKey)?.path
  if (cached) return cached
  // 同一张背景图可能被多个页面同时请求（Home + 详情页…），这里按 地址 + 半径 复用同一个
  // 在途 Promise，避免原生侧重复做整屏解码/模糊（内存与耗时的双重浪费）。
  const pending = blurredPicPending.get(cacheKey)
  if (pending) return pending
  const task = (async(): Promise<string | null> => {
    try {
      const result = await Promise.race([
        UtilsModule.getBlurredPic(uri, blurRadius) as Promise<string | null>,
        // 原生兜底超时：即使原生侧意外没有回调，也不让调用方一直等（超时后原生仍会继续写完缓存）
        new Promise<null>((resolve) => { setTimeout(() => { resolve(null) }, 8000) }),
      ])
      const path = typeof result == 'string' && result.length > 0 ? result : null
      if (path) rememberBlurredPic(cacheKey, { path })
      return path
    } catch {
      return null
    }
  })()
  blurredPicPending.set(cacheKey, task)
  // 在途记录只用于合并“同时挂载”的多次请求；已拿到的地址会长期留在内存缓存里，
  // 供后续页面挂载时同步取用（首帧即可绘制，不再有等待桥调用的空白帧）。
  void task.finally(() => { blurredPicPending.delete(cacheKey) })
  return task
}

/**
 * 取「已模糊背景图」的平均色（#RRGGBB），用于 push 转场背景色与页面首帧底色。
 * 调用时机有要求：必须在 getBlurredPic 已返回地址之后调用——原生侧模糊图（及同名色值文件）
 * 生成后才有色值可取，顺序反了会拿到 null 且不会自动重试。
 * 取不到（原生未就绪 / 计算失败）返回 null，调用方退回主题纯色，不影响可用性。
 */
export const getBgPicColor = async(uri: string, blurRadius: number): Promise<string | null> => {
  if (!isIOS || !UtilsModule?.getBgPicColor || !uri || blurRadius < 0) return null
  const cacheKey = blurredPicCacheKey(uri, blurRadius)
  const cached = blurredPicCache.get(cacheKey)?.color
  if (cached) return cached
  const pending = blurredPicColorPending.get(cacheKey)
  if (pending) return pending
  const task = (async(): Promise<string | null> => {
    try {
      const result = await Promise.race([
        UtilsModule.getBgPicColor(uri, blurRadius) as Promise<string | null>,
        new Promise<null>((resolve) => { setTimeout(() => { resolve(null) }, 8000) }),
      ])
      const color = typeof result == 'string' && result.length > 0 ? result : null
      // 只记成功结果：null 表示“暂时取不到”（如模糊图还没生成），下次调用应当重试。
      if (color) rememberBlurredPic(cacheKey, { color })
      return color
    } catch {
      return null
    }
  })()
  blurredPicColorPending.set(cacheKey, task)
  void task.finally(() => { blurredPicColorPending.delete(cacheKey) })
  return task
}

export interface SafeAreaInsets {
  top: number
  bottom: number
  left: number
  right: number
}

const ZERO_INSETS: SafeAreaInsets = { top: 0, bottom: 0, left: 0, right: 0 }

/**
 * 获取系统安全区 insets（单位 pt）。
 * 底部弹层/列表据此补 paddingBottom，避免最后一行被 Home 指示器
 * （刘海/灵动岛机型底部约 34pt，横屏约 21pt，iPad 约 20pt）遮挡。
 * iOS 原生实现见 AppDelegate.mm 的 UtilsModule.getSafeAreaInsets。
 * 仅在 iOS 有实现，其他平台安全降级为全 0。
 */
export const getSafeAreaInsets = async(): Promise<SafeAreaInsets> => {
  // 每次返回新对象，避免调用方误改共享常量影响后续调用
  if (!isIOS || !UtilsModule?.getSafeAreaInsets) return { ...ZERO_INSETS }
  try {
    const insets = await (UtilsModule.getSafeAreaInsets as () => Promise<SafeAreaInsets>)()
    return {
      top: Number(insets?.top) || 0,
      bottom: Number(insets?.bottom) || 0,
      left: Number(insets?.left) || 0,
      right: Number(insets?.right) || 0,
    }
  } catch {
    // 原生未就绪（如首帧 window 尚未创建）时降级为 0，避免面板首帧抖动
    return { ...ZERO_INSETS }
  }
}
