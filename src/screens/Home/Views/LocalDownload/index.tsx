import { memo, useCallback, useEffect, useMemo, useRef, useState } from 'react'
import { FlatList, StyleSheet, TouchableOpacity, View } from 'react-native'
import LandscapeDetailLayout from '@/components/LandscapeDetailLayout'
import Text from '@/components/common/Text'
import MarqueeText from '@/components/common/MarqueeText'
import Image from '@/components/common/Image'
import Badge, { type BadgeType } from '@/components/common/Badge'
import PlayingIcon from '@/components/common/PlayingIcon'
import { Icon } from '@/components/common/Icon'
import Menu, { type Menus, type MenuType, type Position } from '@/components/common/Menu'
import ListMusicAdd, { type MusicAddModalType as ListMusicAddType } from '@/components/MusicAddModal'
import { useTheme } from '@/store/theme/hook'
import { useHorizontalMode } from '@/utils/hooks'
import { useI18n } from '@/lang'
import { createStyle, toast, openUrl } from '@/utils/tools'
import { useDownloadTasks } from '@/store/download/hook'
import { useSettingValue } from '@/store/setting/hook'
import { applyOpacity } from '@/utils/colorOpacity'
import { useButtonRadius } from '@/utils/buttonRadius'
import { usePlayMusicInfo } from '@/store/player/hook'
import { stageOnlineListToDefault } from '@/core/playListToDefault'
import { getDefaultDownloadPath } from '@/utils/downloadPath'
import downloadActions from '@/store/download/action'
import { mkdir, readDir, unlink, stat, shareFile } from '@/utils/fs'
import { sizeFormate, toOldMusicInfo } from '@/utils'
import { designRadius, designSpacing, designTypography } from '@/theme/DesignTokens'
import { useAppActive, useBottomOverlayInset, useHomeCovered, useNavActiveId } from '@/store/common/hook'
import { useAboveMiniPlayerBottom } from '@/utils/tabBarCollapse'
import PageTopInset from '@/components/common/PageTopInset'
import DetailPageTitle from '@/components/common/DetailPageTitle'
import PillTabs from '@/components/common/PillTabs'
import SwipeBackArea from '@/components/common/SwipeBackArea'
import { setNavActiveId } from '@/core/common'
import { songRowMetrics, songRowStyles as rowStyles, coverIndexBadgeMetrics } from '@/components/common/songRowStyles'
import { scaleSizeH, scaleSizeW, setSpText } from '@/utils/pixelRatio'
import { LIST_ITEM_HEIGHT } from '@/config/constant'
import { usePageHorizontalInset } from '@/utils/pageInset'
import useCoverUrl from '@/utils/hooks/useCoverUrl'
import { useIsWyLiked, useIsTxLiked, useIsKgLiked } from '@/store/user/hook'
import { getTxLikeKeys } from '@/utils/txLikeKey'
import { handleLikeMusic, handleTxLikeMusic, handleKgLikeMusic } from '@/components/OnlineList/listAction'
import { getQualityBadgeByQuality } from '@/utils/musicQualityBadge'
import { addTempPlayList } from '@/core/player/tempPlayList'
import { handleSearchAction } from '@/core/init/deeplink/searchAction'
import musicSdk from '@/utils/musicSdk'

type TabId = 'local' | 'download'

const AUDIO_EXTS = new Set(['mp3', 'flac', 'wav', 'm4a', 'aac', 'ogg', 'oga', 'opus', 'wma', 'ape'])

// 下载路径下的「本地」音乐文件夹
const getLocalDirName = () => '本地'

const getDownloadDir = (settingPath: string) => {
  const path = (settingPath ?? '').trim() || getDefaultDownloadPath()
  return path.endsWith('/') ? path.slice(0, -1) : path
}

const getExt = (name: string) => {
  const ext = name.split('.').pop()
  return ext && ext != name ? ext.toLowerCase() : ''
}

const parseFileName = (fileName: string) => {
  const dotIndex = fileName.lastIndexOf('.')
  const rawName = dotIndex > 0 ? fileName.slice(0, dotIndex) : fileName
  if (!rawName.includes('-')) return { name: rawName.trim(), singer: '' }
  const [left, ...rest] = rawName.split('-')
  return { name: left.trim(), singer: rest.join('-').trim() }
}

interface LocalFileItem {
  id: string
  path: string
  fileName: string
  name: string
  singer: string
  size: number
}

type MenuTarget = { kind: 'download' | 'local', index: number }

const ITEM_HEIGHT = scaleSizeH(LIST_ITEM_HEIGHT)

// 本地文件转播放器可识别结构（走 localPlay 本地播放接口）
const localFileToPlayItem = (item: LocalFileItem): LX.Music.MusicInfo => ({
  id: item.id,
  name: item.name,
  singer: item.singer,
  source: 'local',
  interval: null,
  meta: {
    songId: item.path,
    albumName: '',
    filePath: item.path,
    ext: getExt(item.fileName),
  },
}) as any

// 下载任务转播放器可识别结构（metadata.musicInfo 供歌词/封面/回退使用）
const taskToPlayItem = (task: LX.Download.DownloadTask): any => ({
  id: task.id,
  isComplate: true,
  status: task.status,
  statusText: '',
  downloaded: task.progress?.downloaded ?? 0,
  total: task.progress?.total ?? 0,
  progress: task.progress?.percent ?? 1,
  speed: '',
  metadata: {
    musicInfo: task.musicInfo as LX.Music.MusicInfoOnline,
    url: null,
    quality: task.quality,
    ext: (task.fileName.split('.').pop() as any) ?? 'mp3',
    fileName: task.fileName,
    filePath: task.filePath,
  },
})

// 歌曲行：与「我的列表」同一套行内样式（components/common/songRowStyles.ts）：
// 封面+序号角标、歌名、音源/音质/VIP 小标+歌手、时长、爱心、三点菜单
const SongRow = memo(
  ({
    info,
    index,
    isPlaying,
    selected,
    intervalText,
    qualityBadge,
    onPress,
    onShowMenu,
  }: {
    info: LX.Music.MusicInfo
    index: number
    isPlaying: boolean
    selected: boolean
    intervalText?: string
    qualityBadge?: { type: BadgeType, text: string } | null
    onPress: () => void
    onShowMenu: (position: Position) => void
  }) => {
    const theme = useTheme()
    const buttonOpacity = useSettingValue('theme.buttonOpacity')
    const songHighlightOpacity = useSettingValue('theme.songHighlightOpacity')
    const buttonRadius = useButtonRadius()
    const hInset = usePageHorizontalInset()
    const showCover = useSettingValue('list.isShowCover')
    const isShowAlbumName = useSettingValue('list.isShowAlbumName')
    const isShowInterval = useSettingValue('list.isShowInterval')
    const moreButtonRef = useRef<TouchableOpacity>(null)
    const coverUrl = useCoverUrl(info)
    const meta = (info.meta ?? {}) as any

    const isWyLiked = useIsWyLiked(meta.songId)
    const isTxLiked = useIsTxLiked(getTxLikeKeys({ id: info.id, meta }))
    const isKgLiked = useIsKgLiked(meta.hash || meta.songId)
    const showLikeButton = info.source === 'wy' || info.source === 'tx' || info.source === 'kg'
    const isLiked = info.source === 'wy' ? isWyLiked : info.source === 'tx' ? isTxLiked : info.source === 'kg' ? isKgLiked : false

    const handleLike = () => {
      if (info.source === 'wy') void handleLikeMusic(info as LX.Music.MusicInfoOnline)
      else if (info.source === 'tx') void handleTxLikeMusic(info as LX.Music.MusicInfoOnline)
      else if (info.source === 'kg') void handleKgLikeMusic(info as LX.Music.MusicInfoOnline)
    }

    const handleShowMenu = () => {
      if (moreButtonRef.current?.measure) {
        moreButtonRef.current.measure((fx, fy, width, height, px, py) => {
          onShowMenu({
            x: Math.ceil(px),
            y: Math.ceil(py),
            w: Math.ceil(width),
            h: Math.ceil(height),
          })
        })
      }
    }

    const singer = `${info.singer}${isShowAlbumName && meta.albumName ? `·${meta.albumName}` : ''}`

    return (
      <View
        style={{
          ...rowStyles.listItem,
          height: ITEM_HEIGHT,
          paddingLeft: hInset,
          paddingRight: hInset,
          // 播放中/选中行高亮底色走「歌曲高亮透明度」；普通行走「按钮透明度」（与我的列表同口径）
          backgroundColor: isPlaying || selected
            ? applyOpacity(theme['c-list-item-background-selected'], songHighlightOpacity)
            : applyOpacity(theme['c-primary-background'], buttonOpacity),
        }}
      >
        <TouchableOpacity style={rowStyles.listItemLeft} onPress={onPress}>
          <View style={showCover ? rowStyles.sn : rowStyles.snIndex}>
            {showCover ? (
              <View>
                <Image
                  url={coverUrl}
                  style={[
                    rowStyles.albumArt,
                    // 歌曲封面 54×54：按自身高度折算半高
                    { borderRadius: buttonRadius(54) },
                  ]}
                />
                <View style={rowStyles.coverIndexBadge}>
                  <Text
                    style={rowStyles.coverIndexBadgeText}
                    size={coverIndexBadgeMetrics.textSize}
                    color="#FFFFFF"
                    numberOfLines={1}
                  >
                    {index + 1}
                  </Text>
                </View>
              </View>
            ) : isPlaying ? (
              <PlayingIcon />
            ) : (
              <Text color={theme['c-font']} size={songRowMetrics.indexTextSize} style={rowStyles.indexText}>
                {index + 1}
              </Text>
            )}
          </View>
          <View style={rowStyles.itemInfo}>
            <MarqueeText
              text={info.alias ? `${info.name} (${info.alias})` : info.name}
              color={isPlaying ? theme['c-primary-font'] : theme['c-font']}
              size={designTypography.body}
              style={rowStyles.songName}
            >
              {info.name}
              {info.alias ? <Text color={theme['c-font-label']}> ({info.alias})</Text> : null}
            </MarqueeText>
            <View style={rowStyles.listItemSingle}>
              {info.source ? <Badge>{info.source.toUpperCase()}</Badge> : null}
              {qualityBadge ? <Badge type={qualityBadge.type}>{qualityBadge.text}</Badge> : null}
              {info.source !== 'local' && meta.fee === 1 ? <Badge type="vip">VIP</Badge> : null}
              {info.source === 'wy' && meta.originCoverType === 2 ? <Badge type="normal">cover</Badge> : null}
              <Text
                style={rowStyles.listItemSingleText}
                size={songRowMetrics.metaTextSize}
                color={isPlaying ? theme['c-primary-alpha-200'] : theme['c-500']}
                numberOfLines={1}
              >
                {singer}
              </Text>
            </View>
          </View>
          {isShowInterval ? (
            <Text
              size={songRowMetrics.metaTextSize}
              style={rowStyles.interval}
              color={isPlaying ? theme['c-primary-alpha-400'] : theme['c-500']}
              numberOfLines={1}
            >
              {intervalText ?? info.interval ?? ''}
            </Text>
          ) : null}
        </TouchableOpacity>
        {/* 爱心位恒占位：无收藏能力的音源渲染等宽空 View，保证时长与 ⋮ 对齐 */}
        {showLikeButton ? (
          <TouchableOpacity
            onPress={handleLike}
            style={[
              rowStyles.likeButton,
              { borderRadius: buttonRadius(songRowMetrics.iconButtonSize) },
            ]}
          >
            <Icon
              name={isLiked ? 'love-filled' : 'love'}
              size={songRowMetrics.iconSize}
              color={isLiked ? theme['c-liked'] : theme['c-350']}
            />
          </TouchableOpacity>
        ) : <View style={rowStyles.likeButton} />}
        <TouchableOpacity
          onPress={handleShowMenu}
          ref={moreButtonRef}
          style={[
            rowStyles.moreButton,
            { borderRadius: buttonRadius(songRowMetrics.iconButtonSize) },
          ]}
        >
          <Icon name="dots-vertical" style={{ color: theme['c-350'] }} size={songRowMetrics.iconSize} />
        </TouchableOpacity>
      </View>
    )
  },
)

export default memo(() => {
  const t = useI18n()
  const theme = useTheme()
  const buttonOpacity = useSettingValue('theme.buttonOpacity')
  const buttonRadius = useButtonRadius()
  const isHorizontal = useHorizontalMode()
  // 【第 31 轮·图二】批量管理浮动条的落点：直接取迷你播放器顶边（见 useAboveMiniPlayerBottom
  // 的完整说明）。此前这里是 `160 + safeAreaBottom` 的写死算式，改「Tab栏距离」就出现间距。
  const aboveMiniPlayerBottom = useAboveMiniPlayerBottom()
  // 底部悬浮层（迷你播放器 + 底部 Tab + 安全区）统一避让高度
  const bottomInset = useBottomOverlayInset()
  const downloadPathSetting = useSettingValue('download.path')
  // 【第 177 轮】不可见就不跟 250ms 的下载进度重渲染：本页是常驻挂载的 Home 子页，
  // 切到别的 tab / 被播放详情等压栈页盖住 / 退后台时列表根本看不见。
  // 重新可见时 hook 会补一拍快照（见 store/download/hook.ts），不会停在旧数据。
  const navActiveId = useNavActiveId()
  const homeCovered = useHomeCovered()
  const appActive = useAppActive()
  const tasks = useDownloadTasks(navActiveId === 'nav_local_download' && !homeCovered && appActive)
  const playMusicInfo = usePlayMusicInfo()

  const [tab, setTab] = useState<TabId>('download')
  const [localFiles, setLocalFiles] = useState<LocalFileItem[]>([])
  const [loading, setLoading] = useState(false)
  const [taskSizes, setTaskSizes] = useState<Record<string, number>>({})

  const downloadDir = useMemo(() => getDownloadDir(downloadPathSetting), [downloadPathSetting])
  const localDir = useMemo(() => `${downloadDir}/${getLocalDirName()}`, [downloadDir])

  const completedTasks = useMemo(
    () => tasks.filter(task => task.status === 'completed' && task.filePath),
    [tasks],
  )
  const localPlayItems = useMemo(
    () => localFiles.map(localFileToPlayItem),
    [localFiles],
  )

  // 读取已完成下载文件的真实大小（progress.total 在某些场景为 0，导致页面上不显示大小）
  // 依赖只用这份 key（含 filePath）：以前把 completedTasks 也放进去，而它随每次
  // 下载进度更新都是新数组 ⇒ 250ms 重建一次依赖，对全部已完成文件重跑 stat。
  const completedKey = useMemo(
    () => completedTasks.map(task => `${task.id}:${task.filePath}`).join(','),
    [completedTasks],
  )
  useEffect(() => {
    let active = true
    if (completedTasks.length === 0) {
      setTaskSizes({})
      return
    }
    void Promise.all(
      completedTasks.map(async task => {
        if (!task.filePath) return null
        try {
          const info = await stat(task.filePath)
          return { id: task.id, size: info.size }
        } catch {
          return null
        }
      }),
    ).then(results => {
      if (!active) return
      const next: Record<string, number> = {}
      for (const r of results) {
        if (r) next[r.id] = r.size
      }
      setTaskSizes(next)
    })
    return () => {
      active = false
    }
  }, [completedKey])

  // 扫描下载路径下的「本地」文件夹
  const scanLocalDir = useCallback(async() => {
    setLoading(true)
    try {
      await mkdir(localDir).catch(() => {})
      const files = await readDir(localDir).catch(() => [])
      const items: LocalFileItem[] = []
      for (const file of files) {
        if (!file.isFile) continue
        if (!AUDIO_EXTS.has(getExt(file.name))) continue
        const parsed = parseFileName(file.name)
        items.push({
          id: `localdl_${file.path}`,
          path: file.path,
          fileName: file.name,
          name: parsed.name,
          singer: parsed.singer,
          size: file.size,
        })
      }
      items.sort((a, b) => a.name.localeCompare(b.name))
      setLocalFiles(items)
    } finally {
      setLoading(false)
    }
  }, [localDir])

  useEffect(() => {
    void scanLocalDir()
  }, [scanLocalDir])

  const handleRefresh = useCallback(() => {
    if (loading) return
    void scanLocalDir().then(() => {
      toast('已刷新', 'short')
    })
  }, [loading, scanLocalDir])

  const handlePlayLocal = useCallback(
    (item: LocalFileItem, index: number) => {
      // 本地文件整份写入试听列表(DEFAULT)，不再走临时列表（见 core/list.ts playOnlineList 的说明）。
      // 注意：试听列表是持久化 + 参与同步的列表，本地文件条目会随它一起被保存/备份。
      void stageOnlineListToDefault('local_files', localPlayItems, index)
    },
    [localPlayItems],
  )

  const handlePlayTask = useCallback(
    (task: LX.Download.DownloadTask, index: number) => {
      const playListData = completedTasks.map(taskToPlayItem)
      // 已下载任务整份写入试听列表(DEFAULT)，与本地文件走的是两份不同的源列表
      void stageOnlineListToDefault('download_tasks', playListData, index)
    },
    [completedTasks],
  )

  // 行菜单（对齐全端下载管理右键菜单，本地端把「定位文件」替换为「分享文件」）
  const [menuVisible, setMenuVisible] = useState(false)
  const menuRef = useRef<MenuType>(null)
  const [menuTarget, setMenuTarget] = useState<MenuTarget | null>(null)
  const listMusicAddRef = useRef<ListMusicAddType>(null)

  const handleShowMenu = useCallback((kind: MenuTarget['kind'], index: number, position: Position) => {
    setMenuTarget({ kind, index })
    if (menuVisible) {
      menuRef.current?.show(position)
    } else {
      setMenuVisible(true)
      requestAnimationFrame(() => {
        menuRef.current?.show(position)
      })
    }
  }, [menuVisible])

  const menuInfo = useMemo(() => {
    if (!menuTarget) return null
    if (menuTarget.kind === 'download') {
      const task = completedTasks[menuTarget.index]
      if (!task) return null
      return { musicInfo: task.musicInfo, filePath: task.filePath, kind: menuTarget.kind, index: menuTarget.index }
    }
    const item = localFiles[menuTarget.index]
    const musicInfo = localPlayItems[menuTarget.index]
    if (!item || !musicInfo) return null
    return { musicInfo, filePath: item.path, kind: menuTarget.kind, index: menuTarget.index }
  }, [menuTarget, completedTasks, localFiles, localPlayItems])

  const menuItems = useMemo<Menus>(() => {
    if (!menuInfo) return []
    const info = menuInfo.musicInfo
    const hasDetailPage = typeof (musicSdk[info.source as LX.OnlineSource] as any)?.getMusicDetailPageUrl === 'function'
    return [
      { action: 'play', label: t('play') },
      { action: 'playLater', label: t('play_later') },
      { action: 'shareFile', label: t('share_file') },
      { action: 'addTo', label: t('add_to') },
      { action: 'sourceDetail', label: t('music_detail_page'), disabled: !hasDetailPage },
      { action: 'search', label: t('nav_search') },
      { action: 'remove', label: t('delete') },
    ]
  }, [menuInfo, t])

  // 菜单宽度按最长选项自适应：默认 100 会把「歌曲详情页」这类 5 字选项截成「歌曲详...」
  const menuItemWidth = useMemo(() => {
    const fontSize = setSpText(15)
    let maxWidth = 0
    for (const item of menuItems) {
      if (typeof item.label !== 'string') continue
      let width = 0
      for (const ch of item.label) width += ch.charCodeAt(0) > 0xff ? fontSize : fontSize * 0.6
      if (width > maxWidth) maxWidth = width
    }
    return Math.max(scaleSizeW(100), Math.ceil(maxWidth) + 28)
  }, [menuItems])

  const handleMenuPress = useCallback(({ action }: Menus[number]) => {
    const target = menuTarget
    const info = menuInfo
    if (!target || !info) return
    switch (action) {
      case 'play':
        if (target.kind === 'download') {
          const task = completedTasks[target.index]
          if (task) handlePlayTask(task, target.index)
        } else {
          const item = localFiles[target.index]
          if (item) handlePlayLocal(item, target.index)
        }
        break
      case 'playLater':
        addTempPlayList([{ listId: '', musicInfo: info.musicInfo }])
        break
      case 'shareFile':
        if (!info.filePath) {
          toast('找不到可分享的音频文件', 'short')
          break
        }
        void shareFile(info.filePath).catch((err: any) => {
          toast(`分享失败: ${err?.message ?? err}`, 'short')
        })
        break
      case 'addTo':
        listMusicAddRef.current?.show({ musicInfo: info.musicInfo, listId: '', isMove: false })
        break
      case 'sourceDetail': {
        if (info.musicInfo.source === 'local') break
        const url = musicSdk[info.musicInfo.source as LX.OnlineSource]?.getMusicDetailPageUrl(toOldMusicInfo(info.musicInfo as LX.Music.MusicInfoOnline))
        if (url) void openUrl(url)
        break
      }
      case 'search': {
        const keyword = `${info.musicInfo.name ?? ''} ${info.musicInfo.singer ?? ''}`.trim()
        if (keyword) void handleSearchAction('search', { keyword })
        break
      }
      case 'remove':
        if (target.kind === 'download') {
          const task = completedTasks[target.index]
          if (!task) break
          const removeFile = task.filePath ? unlink(task.filePath).catch(() => {}) : Promise.resolve()
          void removeFile.then(() => { downloadActions.removeTask(task.id) })
        } else {
          const item = localFiles[target.index]
          if (!item) break
          void unlink(item.path).catch(() => {}).then(() => scanLocalDir())
        }
        toast('已删除', 'short')
        break
      default:
        break
    }
  }, [menuTarget, menuInfo, completedTasks, localFiles, handlePlayTask, handlePlayLocal, scanLocalDir])

  // 批量管理模式：点击行改为切换选中，底部出现 全选 / 已选 / 删除 操作栏
  const [selecting, setSelecting] = useState(false)
  const [selectedIds, setSelectedIds] = useState<Set<string>>(new Set())

  const enterSelecting = useCallback(() => {
    setSelecting(true)
    setSelectedIds(new Set())
  }, [])

  const exitSelecting = useCallback(() => {
    setSelecting(false)
    setSelectedIds(new Set())
  }, [])

  const toggleSelect = useCallback((id: string) => {
    setSelectedIds(prev => {
      const next = new Set(prev)
      if (next.has(id)) next.delete(id)
      else next.add(id)
      return next
    })
  }, [])

  const toggleSelectAll = useCallback(() => {
    const current = tab === 'download' ? completedTasks : localFiles
    const allIds = current.map(i => i.id)
    const allSelected = allIds.length > 0 && allIds.every(id => selectedIds.has(id))
    setSelectedIds(allSelected ? new Set() : new Set(allIds))
  }, [tab, completedTasks, localFiles, selectedIds])

  const handleDeleteSelected = useCallback(() => {
    if (selectedIds.size === 0) return
    if (tab === 'download') {
      for (const id of selectedIds) {
        const task = completedTasks.find(t => t.id === id)
        if (!task) continue
        const removeFile = task.filePath ? unlink(task.filePath).catch(() => {}) : Promise.resolve()
        void removeFile.then(() => { downloadActions.removeTask(id) })
      }
    } else {
      for (const id of selectedIds) {
        const item = localFiles.find(f => f.id === id)
        if (!item) continue
        void unlink(item.path).catch(() => {})
      }
    }
    toast('已删除', 'short')
    exitSelecting()
    void scanLocalDir()
  }, [selectedIds, tab, completedTasks, localFiles, exitSelecting, scanLocalDir])

  const isPlayingId = playMusicInfo.musicInfo?.id

  // 渲染项提取为稳定 useCallback：避免父组件因加载更多/选择状态变化重渲时，
  // 内联 renderItem 每次重建函数引用导致所有可见 cell 跟着重渲（低端机卡顿）
  const renderDownloadItem = useCallback(
    ({ item, index }: { item: LX.Download.DownloadTask, index: number }) => {
      const fileSize = taskSizes[item.id] ?? item.progress?.total ?? 0
      const qualityInfo = getQualityBadgeByQuality(item.quality)
      return (
        <View style={isHorizontal ? styles.itemWrapper : null}>
          <SongRow
            info={item.musicInfo}
            index={index}
            isPlaying={isPlayingId == item.id}
            selected={selectedIds.has(item.id)}
            intervalText={item.musicInfo.interval || (fileSize ? sizeFormate(fileSize) : '')}
            qualityBadge={{ type: qualityInfo.type, text: t(qualityInfo.key) }}
            onPress={() => { selecting ? toggleSelect(item.id) : handlePlayTask(item, index) }}
            onShowMenu={(position) => { handleShowMenu('download', index, position) }}
          />
        </View>
      )
    },
    [isHorizontal, isPlayingId, selectedIds, selecting, toggleSelect, handlePlayTask, taskSizes, t, handleShowMenu],
  )

  const renderLocalItem = useCallback(
    ({ item, index }: { item: LocalFileItem, index: number }) => (
      <View style={isHorizontal ? styles.itemWrapper : null}>
        <SongRow
          info={localPlayItems[index]}
          index={index}
          isPlaying={isPlayingId == item.id}
          selected={selectedIds.has(item.id)}
          intervalText={item.size ? sizeFormate(item.size) : ''}
          qualityBadge={null}
          onPress={() => { selecting ? toggleSelect(item.id) : handlePlayLocal(item, index) }}
          onShowMenu={(position) => { handleShowMenu('local', index, position) }}
        />
      </View>
    ),
    [isHorizontal, isPlayingId, selectedIds, selecting, toggleSelect, handlePlayLocal, localPlayItems, handleShowMenu],
  )

  // 【第 21 轮·图七】右滑返回「我的」主界面：与排行榜页（Leaderboard/Vertical）同一条
  // 右缘手势带，onBack 只做一件事 —— 把首页切回「我的」（setNavActiveId('nav_love')）。
  const handleBackToLove = useCallback(() => {
    setNavActiveId('nav_love')
  }, [])

  // 下载 / 本地切换的 key 只可能是这两个（tabs 数组就在下面 JSX 里），原样回传即可。
  const handleTabChange = useCallback((key: string) => {
    setTab(key as TabId)
  }, [])

  // 页头（状态栏占位 + 标题行 + 标题下面那行按钮 + 下载/本地切换 + 说明）。
  // 【第 21 轮·图七】竖屏时它固定在列表**外面**（见 return 里的 {!isHorizontal && pageHeader}）：
  // 此前竖屏它是 FlatList 的 ListHeaderComponent —— 页头落在可滚动内容里，iOS 会对贴着安全区
  // 顶边的滚动视图自动加顶部 contentInset（本机 = 62pt），用户截图里「标题文字消失、标题栏
  // 位置和大小不统一」就是这层 inset 在推页头；列表一滚页头还会跟着走。移成列表兄弟节点后，
  // 与「我的」/ WebDAV 同构、位置固定。横屏仍走 LandscapeDetailLayout 的左栏（header 槽）。
  // 另把「下载 / 本地」原来那条整宽分段条换成共享 PillTabs —— 胶囊几何与 WebDAV / 酷狗歌单 /
  // QQ歌单逐字同源（用户点名「间距都参考 WebDAV」）。
  const pageHeader = (
    <>
      {/* 本页已接管页头（PAGE_OWNED_HEADER_IDS：nav_local_download），共享页头不再渲染，
          所以横竖屏都要自己铺状态栏占位（此前只在横屏铺，竖屏靠共享页头，见下条注释）。
          —— 用户第 14 轮第 1 条：本页标题按「我的」标题位置固定且显示完全。 */}
      <PageTopInset />
      <DetailPageTitle title={t('nav_local_download')} />
      <View style={styles.header}>
        <View style={styles.headerActions}>
          <TouchableOpacity
            // 按钮底面随「按钮透明度」淡出
            style={{ ...styles.headerBtn, backgroundColor: applyOpacity(theme['c-primary-background'], buttonOpacity), borderRadius: buttonRadius(32) /* 批量管理按钮高 32：按自身高度 32 折算半高，行内覆盖「按钮圆角」 */ }}
            onPress={selecting ? exitSelecting : enterSelecting}
          >
            <Text size={designTypography.caption} color={theme['c-primary-font']}>
              {selecting ? '取消' : '批量管理'}
            </Text>
          </TouchableOpacity>
          <TouchableOpacity
            // 按钮底面随「按钮透明度」淡出
            style={{ ...styles.refreshBtn, backgroundColor: applyOpacity(theme['c-primary-background'], buttonOpacity), borderRadius: buttonRadius(32) /* 刷新按钮高 32：按自身高度 32 折算半高，行内覆盖「按钮圆角」 */ }}
            onPress={handleRefresh}
          >
            <Text size={designTypography.caption} color={theme['c-primary-font']}>
              刷新
            </Text>
          </TouchableOpacity>
        </View>
      </View>

      {/* 下载 / 本地切换：共享 PillTabs（选中态淡染底 + 主色文字，几何见组件注释） */}
      <PillTabs
        tabs={[
          { key: 'download', label: '下载' },
          { key: 'local', label: '本地' },
        ]}
        activeKey={tab}
        onChange={handleTabChange}
      />

      <Text size={11} color={theme['c-500']} style={styles.tip}>
        {tab === 'download'
          ? '软件内下载的音乐，离线可播放'
          : `下载目录下的「${getLocalDirName()}」文件夹，把音频放进来即可离线播放，支持同名 .lrc 歌词`}
      </Text>
    </>
  )

  return (
    // 根 View 给 SwipeBackArea 一个铺满的定位父级（与排行榜页/歌单页同构）
    <View style={{ flex: 1 }}>
      <LandscapeDetailLayout
        header={isHorizontal ? pageHeader : null}
        body={
          <View style={styles.listArea}>
            {/* 【第 21 轮·图七】竖屏：页头固定在列表**外面**（列表的兄弟节点），列表只占
                页头下面那块 —— WebDAV 布局「标题 → 按钮 → 列表」，也避开 iOS 给贴安全区
                滚动视图自动加的顶部 contentInset（本机 62pt，此前标题被这层 inset 推走/
                吞掉）。横屏仍走 LandscapeDetailLayout 左栏（header 槽）。 */}
            {!isHorizontal && pageHeader}
            {tab === 'download' ? (
              <FlatList
                style={styles.list}
                data={completedTasks}
                contentContainerStyle={{ paddingBottom: bottomInset }}
                key={isHorizontal ? 'horizontal' : 'vertical'}
                numColumns={isHorizontal ? 2 : 1}
                columnWrapperStyle={isHorizontal ? styles.columnWrapper : undefined}
                keyExtractor={item => item.id}
                // 限制渲染窗口减负；removeClippedSubviews 必须关闭：iOS 上新增行（下载刚完成
                // 的歌曲进场）的离屏视图复用会让整行渲染成空白/白底，直到下一次重渲（点一下）
                // 才恢复（用户第 11 轮第 12 条）。仓库内同类列表均已按此口径关闭。
                initialNumToRender={20}
                windowSize={5}
                maxToRenderPerBatch={10}
                removeClippedSubviews={false}
                updateCellsBatchingPeriod={50}
                renderItem={renderDownloadItem}
                ListEmptyComponent={
                  <View style={styles.empty}>
                    <Text color={theme['c-500']}>{loading ? '加载中...' : t('no_item')}</Text>
                  </View>
                }
              />
            ) : (
              <FlatList
                style={styles.list}
                data={localFiles}
                contentContainerStyle={{ paddingBottom: bottomInset }}
                key={isHorizontal ? 'horizontal' : 'vertical'}
                numColumns={isHorizontal ? 2 : 1}
                columnWrapperStyle={isHorizontal ? styles.columnWrapper : undefined}
                keyExtractor={item => item.id}
                initialNumToRender={20}
                windowSize={5}
                maxToRenderPerBatch={10}
                // 同上：iOS 上开启离屏摘除会让新扫描/新下载进场的行整行变白，关闭
                removeClippedSubviews={false}
                updateCellsBatchingPeriod={50}
                renderItem={renderLocalItem}
                ListEmptyComponent={
                  <View style={styles.empty}>
                    <Text color={theme['c-500']}>{loading ? '正在扫描...' : `「${getLocalDirName()}」文件夹为空`}</Text>
                  </View>
                }
              />
            )}

            {selecting && (
              <View
                style={[
                  styles.selectBar,
                  {
                    borderWidth: StyleSheet.hairlineWidth,
                    borderColor: theme['c-border-background'],
                    // 【第 23 轮】批量选择浮动条纳入「和其他按钮一样（按钮透明度）」范围：
                    // 与页头按钮 / 列表行同 token 同函数，改「按钮透明度」即跟随。
                    backgroundColor: applyOpacity(theme['c-primary-background'], buttonOpacity),
                    // 悬浮在迷你播放器胶囊上方：底边 = 播放器**顶边**（紧贴，零缝）。
                    // 【第 31 轮·图二】此前是 `160 + safeAreaBottom` 的写死值（按标准字体、
                    // 滑块满程凑出来的「胶囊 + tab 栏最高处」），用户在主题设置里改小
                    // 「Tab栏距离」后播放器整体下移，这里不动 ⇒ 裂出间距。现在改取
                    // useAboveMiniPlayerBottom()（与 PlayerBar 落点同式，含滑块/字体/横屏/收起态）。
                    bottom: aboveMiniPlayerBottom,
                  },
                ]}
              >
                <TouchableOpacity style={[styles.selectBarBtn, { borderRadius: buttonRadius(22) /* 小按钮可见高 ≈ 文字 + 上下 padding 4×2 ≈ 22 */ }]} onPress={toggleSelectAll}>
                  <Text size={designTypography.caption} color={theme['c-primary-font']}>
                    {tab === 'download'
                      ? completedTasks.length > 0 && completedTasks.every(t => selectedIds.has(t.id))
                        ? '取消全选'
                        : '全选'
                      : localFiles.length > 0 && localFiles.every(f => selectedIds.has(f.id))
                        ? '取消全选'
                        : '全选'}
                  </Text>
                </TouchableOpacity>
                <Text size={designTypography.caption} color={theme['c-font-label']} style={{ marginLeft: 'auto' }}>
                  已选 {selectedIds.size} 项
                </Text>
                <TouchableOpacity
                  style={[styles.selectBarBtn, selectedIds.size === 0 && styles.selectBarBtnDisabled, { borderRadius: buttonRadius(22) /* 同「全选」按钮：可见高 ≈ 22 */ }]}
                  onPress={handleDeleteSelected}
                >
                  <Text
                    size={designTypography.caption}
                    color={selectedIds.size === 0 ? theme['c-500'] : theme['c-primary-font']}
                  >
                    删除
                  </Text>
                </TouchableOpacity>
              </View>
            )}
          </View>
        }
      />
      {/* 【第 21 轮·图七】右滑返回「我的」主界面：铺满整页的右缘手势带（与排行榜页同一条）。
          本页没有二级浮层，直接常开。 */}
      <SwipeBackArea onBack={handleBackToLove} />
      <ListMusicAdd ref={listMusicAddRef} />
      {menuVisible ? <Menu ref={menuRef} menus={menuItems} onPress={handleMenuPress} width={menuItemWidth} /> : null}
    </View>
  )
})

const styles = createStyle({
  header: {
    flexDirection: 'row',
    alignItems: 'center',
    paddingTop: designSpacing.sm,
    paddingBottom: designSpacing.xs,
    paddingLeft: designSpacing.md,
    paddingRight: designSpacing.md,
  },
  headerActions: {
    marginLeft: 'auto',
    flexDirection: 'row',
    alignItems: 'center',
  },
  headerBtn: {
    height: 32,
    paddingHorizontal: designSpacing.sm,
    borderRadius: designRadius.pill,
    justifyContent: 'center',
  },
  refreshBtn: {
    height: 32,
    paddingHorizontal: designSpacing.sm,
    borderRadius: designRadius.pill,
    justifyContent: 'center',
  },
  // 【第 21 轮·图七】原 tabs / tabItem / tabItemActive（整宽分段条：h38 + 发丝边框 +
  // overflow hidden + 每项 flex:1）已删除：下载/本地切换改用共享 PillTabs（几何来自 WebDAV，
  // 见组件注释），与酷狗歌单 / QQ歌单 / WebDAV 同一份胶囊几何。
  tip: {
    paddingLeft: designSpacing.md,
    paddingRight: designSpacing.md,
    paddingBottom: designSpacing.sm,
  },
  columnWrapper: {
    paddingHorizontal: 8,
  },
  itemWrapper: {
    flex: 1,
    maxWidth: '50%',
  },
  empty: {
    paddingTop: 60,
    alignItems: 'center',
  },
  listArea: {
    flex: 1,
    // selectBar 绝对定位的参照容器
    position: 'relative',
  },
  list: {
    flex: 1,
  },
  selectBar: {
    position: 'absolute',
    left: designSpacing.md,
    right: designSpacing.md,
    flexDirection: 'row',
    alignItems: 'center',
    paddingVertical: designSpacing.sm,
    paddingHorizontal: designSpacing.sm,
    borderRadius: designRadius.lg,
  },
  selectBarBtn: {
    paddingVertical: 4,
    paddingHorizontal: 10,
  },
  selectBarBtnDisabled: {
    opacity: 0.5,
  },
})
