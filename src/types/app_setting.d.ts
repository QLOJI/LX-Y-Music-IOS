declare global {
  namespace LX {
    type AddMusicLocationType = 'top' | 'bottom'
    type DownloadFileNameFormat = '歌名 - 歌手' | '歌手 - 歌名' | '歌名'

    interface AppSetting {
      // 索引签名：lx-music 的设置键为点分字符串（如 'common.wy_cookie'），
      // 新增加设置项常未同步声明到该接口，导致调用方用字符串键索引时报 TS7053 /
      // keyof 错误，并级联引发下游（如 Animated style 的 textAlign）类型错误。
      // 允许任意字符串键索引（值为 any），清除历史既有类型错误且不引入新报错；
      // 已显式声明的键仍保留精确类型。
      [key: string]: any
      version: string
      'version.autoCheckUpdate': boolean

      /**
       * 播放详情页-封面大小
       */
      'playDetail.style.coverSize': number

      /**
       * 播放详情页-封面形状。
       * 'circle'：圆形封面，可随「封面旋转效果」开关旋转；
       * 'square'：方形封面，**强制不旋转**（方形旋转后四角会甩出容器，
       * 即使容器裁切也无法观感自洽，故方形与旋转互斥）。
       */
      'playDetail.style.coverShape': 'circle' | 'square'

      /**
       * 歌词水平对齐方式
       */
      'playDetail.style.align': 'left' | 'center' | 'right'
      /**
       * 竖屏歌词字体大小
       */
      'playDetail.vertical.style.lrcFontSize': number

      /**
       * 横屏歌词字体大小
       */
      'playDetail.horizontal.style.lrcFontSize': number

      /**
       * 竖屏当前歌词行缩放（100~150，百分数）
       */
      'playDetail.vertical.style.lrcZoom': number

      /**
       * 横屏当前歌词行缩放（100~150，百分数）
       */
      'playDetail.horizontal.style.lrcZoom': number

      /**
       * 播放详情页-是否允许通过歌词调整播放进度
       */
      'playDetail.isShowLyricProgressSetting': boolean

      /**
       * 显示蓝牙歌词。
       *
       * 开：把当前歌词行推送到系统媒体信息（`MPNowPlayingInfoCenter` 的 artist 字段），
       * 控制中心 / 锁屏 / 车机 / 蓝牙音箱读的都是同一份系统媒体信息，因此一处开关
       * 同时覆盖「车机歌词」与「音箱歌词」。
       * 关：媒体信息只显示「歌名 · 歌手」，不推送歌词行。
       *
       * 生效范围（两处共同门控，缺一不可）：
       * 1) JS 逐行钩子（`core/init/player/lyric.ts` 的 onLyricPlay）不再发布歌词行；
       * 2) 原生歌词时间轴（`setNowPlayingLyrics`）被清空，原生 tick 不会再把歌词写进 artist。
       * 默认开，保持既有行为。
       */
      'player.isShowBluetoothLyric': boolean

      /**
       * 锁屏 / 蓝牙歌词显示位置：false = 歌手处（默认），true = 歌名处（上方歌词下方演唱者）。
       * 部分车机只显示歌名行，歌词放歌手行会看不见。
       */
      'player.isBluetoothLyricInTitle': boolean

      /**
       * 播放详情页是否显示音频可视化（实验性）
       */
      'player.audioVisualization': boolean

      /**
       * 播放渐入时长（**秒**，0~3，0.5 步进，默认 2）。
       * 音乐开始播放时音量从 0 平滑升到设定值的总时长；0 = 关闭渐入（音量直写）。
       * 落点：`src/plugins/player/volumeFade.ts` 的 `fadeInMs()`，只对 iOS 生效。
       * 设置项 UI：播放设置里的「渐入时长（秒）」（`setting_play_fade_in_duration`）。
       */
      'player.fadeInDuration': number

      /**
       * 播放渐出时长（**秒**，0~3，0.5 步进，默认 3）。
       * 暂停 / 停止前音量从当前值平滑降到 0 的总时长；0 = 关闭渐出（音量直写）。
       * 注意：真暂停跟在斜坡之后（锁屏 / 灵动岛 / 界面按钮的暂停态翻转都在那之后），
       * 这个值越大，「按下暂停」的界面落地越晚 —— 上限 3 秒是需求原话给的调节范围。
       */
      'player.fadeOutDuration': number

      /**
       * 渐入渐出的缓动曲线：false = **缓入缓出**（默认），true = 线性（Linear）。
       * 缓入缓出 = `0.5 - 0.5·cos(π·p)`：两端导数为 0（两头慢）、中段最陡，升 / 降共用同一条
       * 单调曲线。第 65 轮第 1 条按用户听感从「等功率」换过来 —— 等功率是「一头平一头陡」，
       * 渐入的头 / 渐出的尾各有一记最猛的斜率，正是用户报的「突然出现 / 突然消失」。
       */
      'player.fadeLinearCurve': boolean

      /**
       * 是否允许拖动播放进度条跳转（关闭后进度条仅展示，不可 seek）
       */
      'common.allowProgressBarSeek': boolean

      /**
       * 各平台 Cookie（默认空字符串 = 未登录）
       */
      'common.wy_cookie': string
      'common.kg_cookie': string
      'common.tx_cookie': string

      /**
       * 推荐页平台按钮顺序（平台 id 数组，空数组表示使用默认顺序）
       */
      'common.discoveryPlatformOrder': string[]

      /**
       * 是否显示热门搜索
       */
      'search.isShowHotSearch': boolean

      /**
       * 是否显示搜索历史
       */
      'search.isShowHistorySearch': boolean

      /**
       * 启用的搜索平台
       */
      'search.enabledSources': Record<string, boolean>

      /**
       * 是否启用双击列表里的歌曲时自动切换到当前列表播放（仅对歌单、排行榜有效）
       */
      'list.isClickPlayList': boolean

      /**
       * 是否显示歌曲来源（仅对我的列表有效）
       */
      'list.isShowSource': boolean

      /**
       * 是否显示歌曲专辑名
       */
      'list.isShowAlbumName': boolean

      /**
       * 是否显示歌曲时长
       */
      'list.isShowInterval': boolean
      'list.isShowCover': boolean

      /**
       * 是否自动恢复列表滚动位置（仅对我的列表有效）
       */
      'list.isSaveScrollLocation': boolean

      /**
       * 添加歌曲到我的列表时的方式
       */
      'list.addMusicLocationType': AddMusicLocationType

      'list.isAutoSaveDailyRec': boolean

      /**
       * “我的”页列表卡片显示状态（未配置的列表默认显示）
       */
      'list.myListVisibility': Record<string, boolean>

      'menu.playLater': boolean
      'menu.addTo': boolean
      'menu.dislike': boolean

      'menu.moveTo': boolean
      'menu.changePosition': boolean
      'menu.changeSource': boolean

      'artistDetail.albumViewMode': 'grid' | 'list'
      /**
       * 是否启用下载
       */
      'download.enable': boolean

      'download.path': string
      /**
       * 文件命名方式
       */
      'download.fileName': '歌名 - 歌手' | '歌手 - 歌名' | '歌名'

      /**
       * 是否写入歌词
       */
      'download.writeLyric': boolean
      /**
         * 是否写入罗马音歌词
       */
      'download.writeRomaLyric': boolean
      /**
       * 是否内嵌歌词到音频文件
       */
      'download.writeEmbedLyric': boolean
      /**
       * 是否写入封面
       */
      'download.writePicture': boolean

      /**
       * 是否写入元数据
       */
      'download.writeMetadata': boolean
      'download.writeAlias': boolean
      'download.quality': LX.Quality

      /**
       * 是否启用同步
       */
      'sync.enable': boolean
      'sync.webdav.enable': boolean
      'sync.webdav.syncLists': boolean
      'sync.webdav.syncPlayHistory': boolean
      'sync.webdav.syncDownloadTasks': boolean
      'sync.webdav.url': string
      'sync.webdav.username': string
      'sync.webdav.password': string
      'webdav.downloadPath': string
      'sync.webdav.path': string
      'sync.webdav.lastSyncTimeLists': number

      /**
       * 液态玻璃（vendored LiquidGlassKit 的 Metal 折射）开关，仅 iOS 14~26.1
       * 生效；关闭走系统磨砂。「玻璃不透明度」设置只对磨砂形态有意义。
       * **iOS 26.2+ 强制磨砂**（2026-09-30 定案）：开关从设置页隐藏、本值在
       * 各消费点与 LiquidGlass 组件内被门控（UIGlassEffect 白底/图底切换闪烁）。
       */
      'theme.liquidGlass': boolean

      /**
       * 音效设置：均衡器 / 环境混响 / 3D 环绕 / 变调。
       * panner.*（3D 环绕）与 pitchShifter.playbackRate（变调）为新增键，
       * 默认值见 config/defaultSetting.ts，读取方见 plugins/player/soundEffect。
       */
      'player.soundEffect.enabled': boolean
      'player.soundEffect.preset': LX.SoundEffectPresetId
      'player.soundEffect.convolution.fileName': string
      'player.soundEffect.convolution.mainGain': number
      'player.soundEffect.convolution.sendGain': number
      'player.soundEffect.eq.31': number
      'player.soundEffect.eq.62': number
      'player.soundEffect.eq.125': number
      'player.soundEffect.eq.250': number
      'player.soundEffect.eq.500': number
      'player.soundEffect.eq.1000': number
      'player.soundEffect.eq.2000': number
      'player.soundEffect.eq.4000': number
      'player.soundEffect.eq.8000': number
      'player.soundEffect.eq.16000': number
      'player.soundEffect.panner.enable': boolean
      'player.soundEffect.panner.soundR': number
      'player.soundEffect.panner.speed': number
      'player.soundEffect.pitchShifter.playbackRate': number
    }
  }
}

// 保持本文件为外部模块（否则 declare global 在全局脚本下非法，LX 命名空间扩充失效）
export {}
