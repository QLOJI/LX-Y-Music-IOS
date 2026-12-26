import { useEffect, useRef, useState, useMemo, useCallback } from 'react'
import { View, BackHandler, TouchableOpacity, ScrollView, AppState } from 'react-native'
import MusicList, { type MusicListType } from './MusicList'
import { type ListInfoItem } from '@/store/songlist/state'
import { ListInfoContext } from './state'
import ActionBar from './ActionBar'
import Image from '@/components/common/Image'
import Text from '@/components/common/Text'
import { NAV_SHEAR_NATIVE_IDS, COMPONENT_IDS } from '@/config/constant'
import { createStyle, toast } from '@/utils/tools'
import { scaleSizeW } from '@/utils/pixelRatio'
import { useTheme } from '@/store/theme/hook'
import { useSettingValue } from '@/store/setting/hook'
import { applyOpacity } from '@/utils/colorOpacity'
import { useButtonRadius } from '@/utils/buttonRadius'
import { formatPlayCountText } from '@/utils'
import { designRadius, designSpacing, designTypography } from '@/theme/DesignTokens'

import commonState from '@/store/common/state'
import { pop } from '@/navigation'
import { Icon } from '@/components/common/Icon'
import { SvgIcon } from '@/components/common/SvgIcon'
import Input from '@/components/common/Input'
import { useIsWyPlaylistSubscribed, useWySubscribedPlaylists, useWyUid, useKgSubscribedPlaylists, useTxSubscribedPlaylists, useTxCollectedPlaylists } from '@/store/user/hook'
import wyApi from '@/utils/musicSdk/wy/user'
import txUserApi from '@/utils/musicSdk/tx/user'
import { getUserPlaylists as getKgUserPlaylists, subscribePlaylist as kgSubscribePlaylist, unsubscribePlaylist as kgUnsubscribePlaylist } from '@/utils/musicSdk/kg/utils/api'
import userState from '@/store/user/state'
import { addWySubscribedPlaylist, removeWySubscribedPlaylist, addTxCollectedPlaylist, removeTxCollectedPlaylist, setWySubscribedPlaylists, setTxCollectedPlaylists, setKgSubscribedPlaylists } from '@/store/user/action'

import { type DetailInfo } from '@/screens/SonglistDetail/Header.tsx'
import LandscapeDetailLayout from '@/components/LandscapeDetailLayout'
import PageContent from '@/components/PageContent'
import SwipeBackArea from '@/components/common/SwipeBackArea'
import { usePlayerMusicInfo } from '@/store/player/hook.ts'
import { useStatusbarHeight } from '@/store/common/hook'
import { useI18n } from '@/lang'
import MusicInfoOnline = LX.Music.MusicInfoOnline

const IMAGE_WIDTH = scaleSizeW(104)

/**
 * 【第 30 轮·图十】歌单简介的可视区高度＝原来的 3 行（`designTypography.caption` × 全局行高比
 * × 3，与 common/Text 内部算默认行高的口径一致）：内容超出就上下滑，不再截断成「...」。
 */
const SONG_LIST_DESC_MAX_HEIGHT = Math.round(designTypography.caption * designTypography.lineHeightRatio * 3)

// 【第 290 轮】收藏爱心（手绘 SVG 心形）视觉尺寸对齐 20pt 的搜索图标（IcoMoon 字形铺满 em 框）：
// 心形只占约 0.7em（含描边外扩，见 SvgIcon 的 HEART_STROKE_WIDTH 注释：相邻 21pt 图标配 30pt 爱心），
// 20 × 30/21 ≈ 28.6 → 取 29。
const HEART_ICON_SIZE = 29

// 【第 294 轮】歌单 id 归一（去掉各平台前缀）用于跨来源比对收藏态 / 是否本人歌单。
const normalizePlaylistId = (id: string | number | undefined | null) =>
  String(id ?? '').replace(/^tx__/, '').replace(/^kg__/, '').replace(/^id_/, '').replace(/^collection_/, '')
// 【第 296 轮】酷狗 global_collection_id（collection_{type}_{uid}_{listid}_{suffix}）拆出收藏所需创建者与 listid。
const parseKgGlobalCollectionId = (gcid: string): { userId: number, listid: number } | null => {
  const match = /^collection_\d+_(\d+)_(\d+)(?:_\d+)?$/.exec(String(gcid ?? '').trim())
  if (!match) return null
  return { userId: Number(match[1]) || 0, listid: Number(match[2]) || 0 }
}

const ListHeader = ({ detailInfo, info, onBack, showSearchBar, searchText, isFuzzySearch, onToggleSearch, onSearchTextChanged, onToggleSearchMode }: { detailInfo: DetailInfo, info: ListInfoItem, onBack?: () => void, showSearchBar: boolean, searchText: string, isFuzzySearch: boolean, onToggleSearch: () => void, onSearchTextChanged: (text: string) => void, onToggleSearchMode: () => void }) => {
  const theme = useTheme()
  const t = useI18n()
  const buttonOpacity = useSettingValue('theme.buttonOpacity')
  const buttonRadius = useButtonRadius()
  const statusBarHeight = useStatusbarHeight()
  const playCountText = formatPlayCountText(detailInfo.playCount)
  const loggedInUserId = useWyUid()
  const isWySubscribed = useIsWyPlaylistSubscribed(info.id)
  // 【第 294 轮】酷狗 / QQ 歌单也支持收藏（爱心）：登录态 + 已加载的收藏/自建歌单集合。
  const wyCookie = useSettingValue('common.wy_cookie')
  const kgCookie = useSettingValue('common.kg_cookie')
  const txCookie = useSettingValue('common.tx_cookie')
  const kgPlaylists = useKgSubscribedPlaylists()
  const txCreatedPlaylists = useTxSubscribedPlaylists()
  const txCollectedPlaylists = useTxCollectedPlaylists()

  const isWyCreator = useMemo(() => {
    return info.source === 'wy' &&
      detailInfo.userId &&
      String(detailInfo.userId) === String(loggedInUserId)
  }, [info.source, detailInfo.userId, loggedInUserId])

  const kgIdCandidates = useMemo(() => {
    const raw = [info.id, detailInfo.listid, detailInfo.globalCollectionId].filter(v => v != null && v !== '')
    return Array.from(new Set(raw.map(v => normalizePlaylistId(v as any))))
  }, [info.id, detailInfo.listid, detailInfo.globalCollectionId])

  const isKgSubscribed = useMemo(() => {
    if (info.source !== 'kg') return false
    return kgPlaylists.some(p => {
      if (!p.isCollected) return false
      if (kgIdCandidates.includes(normalizePlaylistId(p.id))) return true
      return p.listid != null && kgIdCandidates.includes(normalizePlaylistId(p.listid))
    })
  }, [info.source, kgPlaylists, kgIdCandidates])

  const isTxSubscribed = useMemo(() => {
    if (info.source !== 'tx') return false
    const target = normalizePlaylistId(info.id)
    return txCollectedPlaylists.some(p =>
      normalizePlaylistId(p.id) === target || normalizePlaylistId(p.tid) === target)
  }, [info.source, info.id, txCollectedPlaylists])

  const isCreator = useMemo(() => {
    if (info.source === 'wy') return !!isWyCreator
    if (info.source === 'tx') {
      const target = normalizePlaylistId(info.id)
      return txCreatedPlaylists.some(p => !p.isCollected && normalizePlaylistId(p.id) === target)
    }
    if (info.source === 'kg') {
      return kgPlaylists.some(p => !p.isCollected && (
        kgIdCandidates.includes(normalizePlaylistId(p.id)) ||
        (p.listid != null && kgIdCandidates.includes(normalizePlaylistId(p.listid)))
      ))
    }
    return false
  }, [info.source, info.id, isWyCreator, txCreatedPlaylists, kgPlaylists, kgIdCandidates])

  const storeSubscribed = info.source === 'wy' ? isWySubscribed : info.source === 'tx' ? isTxSubscribed : isKgSubscribed
  // 【第 299 轮】点击爱心即时反馈：先本地乐观翻转（不等网络往返），成功由 store 追上、失败回滚到
  // store 真实状态；请求进行中忽略连点。换歌单时清掉覆盖值。
  const [subOverride, setSubOverride] = useState<boolean | null>(null)
  const subBusyRef = useRef(false)
  const isSubscribed = subOverride ?? storeSubscribed
  useEffect(() => {
    if (subOverride !== null && subOverride === storeSubscribed) setSubOverride(null)
  }, [subOverride, storeSubscribed])
  useEffect(() => {
    setSubOverride(null)
    subBusyRef.current = false
  }, [info.id, info.source])
  // 【第 301 轮】进入歌单详情 / App 回到前台时向平台拉一次「收藏歌单」真实列表，让其它设备上
  // 收藏 / 取消的结果也能同步成实心红心 / 空心（此前只有启动与本机操作会更新本地缓存）。
  // 拉到后清掉乐观覆盖，以平台结果为准；失败静默保留现有状态。
  useEffect(() => {
    if (!info.id || !info.source) return
    let cancelled = false
    const refreshCollected = () => {
      if (info.source === 'wy') {
        if (!wyCookie || !loggedInUserId) return
        wyApi.getUserPlaylists(loggedInUserId, wyCookie).then((playlists: any[]) => {
          if (cancelled) return
          setWySubscribedPlaylists(playlists)
          setSubOverride(null)
        }).catch(() => {})
      } else if (info.source === 'tx') {
        if (!txCookie) return
        txUserApi.getFavPlaylists(1, 100).then((result: any) => {
          if (cancelled) return
          setTxCollectedPlaylists((result?.list || []).map((p: any) => ({
            id: String(p.id),
            tid: p.tid,
            dirid: p.dirid ?? 0,
            name: p.name,
            cover: p.cover || '',
            songCount: p.songCount || 0,
            desc: p.desc || '',
            isFavorites: false,
            isCollected: true,
          })))
          setSubOverride(null)
        }).catch(() => {})
      } else if (info.source === 'kg') {
        if (!kgCookie) return
        getKgUserPlaylists(kgCookie).then((result: any) => {
          if (cancelled || !result?.success || !result.data) return
          const all = [...(result.data.createdList || []), ...(result.data.collectedList || [])]
          setKgSubscribedPlaylists(all.map((p: any) => ({
            id: p.id || `kg_${p.listid}`,
            listid: p.listid,
            name: p.name,
            cover: p.cover,
            songCount: p.songCount,
            desc: p.desc,
            isCollected: p.isCollected || false,
          })))
          setSubOverride(null)
        }).catch(() => {})
      }
    }
    refreshCollected()
    const subscription = AppState.addEventListener('change', (state) => {
      if (state === 'active') refreshCollected()
    })
    return () => {
      cancelled = true
      subscription.remove()
    }
  }, [info.id, info.source, wyCookie, txCookie, kgCookie, loggedInUserId])

  const showSubscribeButton = useMemo(() => {
    if (info.source === 'wy') return !isWyCreator
    if (info.source === 'tx') return !!txCookie && !isCreator
    if (info.source === 'kg') return !!kgCookie && !isCreator
    return false
  }, [info.source, isWyCreator, isCreator, txCookie, kgCookie])

  const toggleSubscribe = useCallback(async() => {
    if (subBusyRef.current) return
    if (info.source === 'kg' && !kgCookie) return
    const newSubState = !(subOverride ?? storeSubscribed)
    subBusyRef.current = true
    setSubOverride(newSubState)
    if (info.source === 'wy') {
      try {
        await wyApi.subPlaylist(String(info.id), newSubState)
        if (newSubState) {
          addWySubscribedPlaylist({
            id: info.id,
            userId: detailInfo.userId as number,
            name: detailInfo.name,
            coverImgUrl: detailInfo.imgUrl || '',
            trackCount: (info.total || 0) as number,
          })
        } else {
          removeWySubscribedPlaylist(info.id)
        }
        toast(newSubState ? '收藏成功' : '取消收藏成功')
      } catch (err: any) {
        setSubOverride(null)
        toast(`操作失败: ${err.message}，可能是Cookie已失效，请重新登录`)
      } finally {
        subBusyRef.current = false
      }
      return
    }
    if (info.source === 'tx') {
      try {
        const tid = normalizePlaylistId(info.id)
        await txUserApi.favPlaylist(tid, newSubState)
        if (newSubState) {
          addTxCollectedPlaylist({
            id: tid,
            tid: Number(tid) || 0,
            dirid: 0,
            name: detailInfo.name || info.name,
            cover: detailInfo.imgUrl || info.img || '',
            songCount: Number(detailInfo.total ?? info.total ?? 0),
            desc: detailInfo.desc || '',
            isFavorites: false,
            isCollected: true,
          })
        } else {
          removeTxCollectedPlaylist(tid)
        }
        toast(newSubState ? '收藏成功' : '取消收藏成功')
      } catch (err: any) {
        setSubOverride(null)
        toast(`操作失败: ${err?.message ?? err}`)
      } finally {
        subBusyRef.current = false
      }
      return
    }
    if (info.source === 'kg') {
      try {
        if (newSubState) {
          const gcid = String(detailInfo.globalCollectionId ?? '').trim()
          const gcidInfo = parseKgGlobalCollectionId(gcid)
          const ownerId = gcidInfo?.userId || Number(String(detailInfo.userId ?? '').replace(/\D/g, '')) || 0
          const listCreateListid = gcidInfo?.listid || Number(normalizePlaylistId(detailInfo.listid ?? info.id)) || 0
          if (!ownerId || !gcid) throw new Error('该歌单缺少收藏所需信息')
          const res = await kgSubscribePlaylist(kgCookie, {
            name: detailInfo.name || info.name,
            list_create_userid: ownerId,
            list_create_listid: listCreateListid,
            // 【第 296 轮】list_create_gid 要传完整 collection_... 串，不能去掉 collection_ 前缀
            list_create_gid: gcid,
            type: 1,
          })
          if (!res.success) throw new Error(res.message || '收藏失败')
        } else {
          const entry = userState.kg_subscribed_playlists.find(p => {
            if (!p.isCollected) return false
            if (kgIdCandidates.includes(normalizePlaylistId(p.id))) return true
            return p.listid != null && kgIdCandidates.includes(normalizePlaylistId(p.listid))
          })
          const listid = entry?.listid
          if (listid == null) throw new Error('未找到已收藏的歌单记录，请先到「酷狗歌单」页刷新后重试')
          const res = await kgUnsubscribePlaylist(kgCookie, Number(listid))
          if (!res.success) throw new Error(res.message || '取消收藏失败')
        }
        // 收藏状态以平台为准：重新拉一次用户歌单（自建 + 收藏）写回 store
        const result = await getKgUserPlaylists(kgCookie)
        if (result.success && result.data) {
          const all = [...(result.data.createdList || []), ...(result.data.collectedList || [])]
          setKgSubscribedPlaylists(all.map((p: any) => ({
            id: p.id || `kg_${p.listid}`,
            listid: p.listid,
            name: p.name,
            cover: p.cover,
            songCount: p.songCount,
            desc: p.desc,
            isCollected: p.isCollected || false,
          })))
        }
        toast(newSubState ? '收藏成功' : '取消收藏成功')
      } catch (err: any) {
        setSubOverride(null)
        toast(`操作失败: ${err?.message ?? err}`)
      } finally {
        subBusyRef.current = false
      }
    }
  }, [info, detailInfo, kgCookie, kgIdCandidates, subOverride, storeSubscribed])

  return (
    <>
      {/* 内嵌在歌单/搜索等 Home 子页面时没有共享页头兜底状态栏，需自行让出状态栏高度；
          独立 push 模式由 RNN safeAreaInsets 负责顶部安全区，再叠加会出现大段空白 */}
      <View style={{ ...styles.listHeaderContainer, paddingTop: onBack ? statusBarHeight : 0 }}>
        <View style={styles.headerContent}>
          <View style={{ ...styles.listItemImg, width: IMAGE_WIDTH, height: IMAGE_WIDTH }}>
            {info.isFavorites ? (
              <View
                style={{
                  ...styles.favoritesPlaceholder,
                  // 收藏歌单占位封面与封面同尺寸：设计边长 104（IMAGE_WIDTH）
                  borderRadius: buttonRadius(104),
                  backgroundColor: theme['c-primary-background'],
                }}
              >
                <Icon name="love-filled" color="#FF4D6A" size={36} />
              </View>
            ) : (
              <Image
                nativeID={`${NAV_SHEAR_NATIVE_IDS.songlistDetail_pic}_to_${info.id}`}
                url={detailInfo.imgUrl}
                style={[
                  styles.cover,
                  // 歌单封面：设计边长 104（IMAGE_WIDTH = scaleSizeW(104)，传未缩放设计值），行内覆盖「按钮圆角」
                  { borderRadius: buttonRadius(104) },
                ]}
              />
            )}
            {playCountText ? (
              <View style={styles.playCount}>
                <Text style={styles.playCountText} size={11} color="#FFFFFF" numberOfLines={1}>
                  {playCountText}
                </Text>
              </View>
            ) : null}
          </View>
          <View
            style={styles.titleContent}
            nativeID={NAV_SHEAR_NATIVE_IDS.songlistDetail_title}
          >
            {/* 【第 290 轮】搜索图标并入标题行、收藏爱心并入简介行：两行右边距同源（marginLeft sm
                + 40 宽按钮）→ 两图标同一竖轴，且歌单名 / 简介左右边界仍完全一致。 */}
            <View style={styles.titleRow}>
              <Text size={designTypography.title} style={{ ...styles.name, color: theme['c-font'] }} numberOfLines={2}>
                {detailInfo.name}
              </Text>
              <TouchableOpacity
                style={{
                  ...styles.searchIcon,
                  // 按钮按「按钮透明度」消费：只对底色 alpha 做乘算，图标不受影响
                  backgroundColor: applyOpacity(theme['c-primary-background'], buttonOpacity),
                  // 图标按钮静态高 40（styles.searchIcon.height），行内覆盖「按钮圆角」
                  borderRadius: buttonRadius(40),
                }}
                onPress={onToggleSearch}
              >
                <Icon name="search-2" size={20} color={theme['c-font-label']} />
              </TouchableOpacity>
            </View>
            <View style={styles.descContainer}>
              {/* 【第 30 轮·图十】歌单简介不再截断成 3 行「...」：整段放进定高的 ScrollView
                  （高度=3 行，见 SONG_LIST_DESC_MAX_HEIGHT），想看全就上下滑（带滚动条提示）。
                  歌手简介同款，见 ArtistDetail/Header.tsx。
                  【第 289 轮】收藏爱心已移出本行 → 简介左右边界与歌单名完全一致。
                  【第 290 轮】爱心放回简介行：本行 alignItems center + 简介自身纵向居中于本行
                  （flexGrow），爱心自动落在简介上下边界正中。 */}
              <View style={{ flexGrow: 1, flexShrink: 1 }}>
                <ScrollView
                  nestedScrollEnabled={true}
                  showsVerticalScrollIndicator={true}
                  style={{ maxHeight: SONG_LIST_DESC_MAX_HEIGHT }}
                >
                  <Text size={designTypography.caption} color={theme['c-font-label']}>
                    {detailInfo.desc}
                  </Text>
                </ScrollView>
              </View>
              {showSubscribeButton && (
                <TouchableOpacity
                  style={[
                    styles.subscribeButton,
                    // 与搜索图标同尺寸（40×40），按钮圆角按自身高度折算半高
                    { borderRadius: buttonRadius(40) },
                  ]}
                  onPress={toggleSubscribe}
                >
                  <Icon name={isSubscribed ? 'love-filled' : 'love'} color={isSubscribed ? theme['c-liked'] : theme['c-font-label']} size={HEART_ICON_SIZE} />
                </TouchableOpacity>
              )}
            </View>
          </View>
        </View>
        {showSearchBar && (
          <View style={styles.searchBarContainer}>
            <Input
              placeholder={t('search_song_singer_placeholder')}
              value={searchText}
              onChangeText={onSearchTextChanged}
              autoFocus
              style={{
                ...styles.searchInput,
                backgroundColor: theme['c-primary-input-background'],
                // 输入框静态高 32（styles.searchInput.height），行内覆盖「按钮圆角」
                borderRadius: buttonRadius(32),
              }}
            />
            <TouchableOpacity
              style={[
                styles.searchModeButton,
                // 无固定高度：以内容最大高度 24（SvgIcon size=24）作可见高度
                { borderRadius: buttonRadius(24) },
              ]}
              onPress={onToggleSearchMode}
            >
              {isFuzzySearch ? (
                <Icon name="search-2" size={20} color={theme['c-font-label']} />
              ) : (
                <SvgIcon name="fuzzy-search" size={24} color={theme['c-font-label']} />
              )}
            </TouchableOpacity>
          </View>
        )}
        <ActionBar onBack={onBack} />
      </View>
    </>
  )
}

export default ({ info, onBack, componentId, initialScrollToInfo }: { info: ListInfoItem, onBack?: () => void, componentId?: string, initialScrollToInfo: MusicInfoOnline | null }) => {
  const musicListRef = useRef<MusicListType>(null)
  const [detailInfo, setDetailInfo] = useState<DetailInfo>({
    name: info.name,
    desc: info.desc || '',
    playCount: info.play_count || '',
    imgUrl: info.img,
    userId: info.userId,
    total: Number(info.total) || 0,
  })
  const [showSearchBar, setShowSearchBar] = useState(false)
  const [searchText, setSearchText] = useState('')
  const [isFuzzySearch, setIsFuzzySearch] = useState(true)
  const playlists = useWySubscribedPlaylists()
  const isInitialMount = useRef(true)
  const playerMusicInfo = usePlayerMusicInfo()
  const initialScrollDoneRef = useRef(false)

  // 内嵌模式由宿主页面传入 onBack；独立 push 模式没有 onBack，用 componentId pop 自己，
  // 否则返回按钮是个空操作
  const handleBack = useMemo(() => onBack ?? (componentId
    ? () => { void pop(componentId) }
    : undefined), [onBack, componentId])

  const refreshList = useCallback((isRefresh = false) => {
    if (global.lx.isEnableLog) console.log('[SonglistDetail] refreshList', { source: info.source, id: info.id, isRefresh })
    musicListRef.current?.loadList(info.source, info.id, isRefresh).then(setDetailInfo)
  }, [info.source, info.id])

  useEffect(() => {
    refreshList(true)
  }, [refreshList])

  useEffect(() => {
    // Normalize ID for event matching: strip all known prefixes so different ID formats match
    const normalizeId = (id: string) =>
      id.toString().replace('kg__', '').replace('collection_', '').replace('id_', '')

    const handlePlaylistUpdate = ({ source, listId, addedSong }: { source: string, listId: string, addedSong?: any }) => {
      if (info.source === source && normalizeId(info.id) === normalizeId(listId)) {
        if (addedSong) {
          musicListRef.current?.addSongToList(addedSong)
        } else {
          setTimeout(() => {
            refreshList(true)
          }, 100)
        }
      }
    }
    global.app_event.on('playlist_updated', handlePlaylistUpdate)
    return () => {
      global.app_event.off('playlist_updated', handlePlaylistUpdate)
    }
  }, [info.id, info.source, refreshList])

  useEffect(() => {
    const onBackPress = () => {
      const lastScreen = commonState.componentIds[commonState.componentIds.length - 1]

      if (lastScreen && lastScreen.name !== COMPONENT_IDS.home) {
        return false
      }

      handleBack?.()
      return true
    }
    const subscription = BackHandler.addEventListener('hardwareBackPress', onBackPress)
    return () => { subscription.remove() }
  }, [handleBack])

  useEffect(() => {
    if (isInitialMount.current) {
      isInitialMount.current = false
      return
    }
    const updatedPlaylist = playlists.find(p => String(p.id) === String(info.id))
    if (!updatedPlaylist) {
      return
    }
    if (updatedPlaylist.name !== detailInfo.name || (updatedPlaylist.description !== detailInfo.desc && updatedPlaylist.description != null)) {
      setDetailInfo(prev => ({
        ...prev,
        name: updatedPlaylist.name,
        desc: updatedPlaylist.description || '',
      }))
    }
  }, [playlists, handleBack, info.id, detailInfo.name, detailInfo.desc])

  useEffect(() => {
    if (initialScrollToInfo && (detailInfo.total ?? 0) > 0 && !initialScrollDoneRef.current) {
      initialScrollDoneRef.current = true
      setTimeout(() => {
        musicListRef.current?.scrollToInfo(initialScrollToInfo)
      }, 300)
    }
  }, [detailInfo.total, initialScrollToInfo])

  const handleToggleSearch = useCallback(() => {
    setShowSearchBar(prev => {
      if (prev) {
        setSearchText('')
        setIsFuzzySearch(true)
      }
      return !prev
    })
  }, [])

  const handleSearchTextChanged = useCallback((text: string) => {
    setSearchText(text)
  }, [])

  const handleToggleSearchMode = useCallback(() => {
    setIsFuzzySearch(prev => {
      toast(prev ? '精确搜索' : '模糊搜索')
      return !prev
    })
  }, [])

  const ListHeaderComponent = useMemo(() => (
    <ListHeader detailInfo={detailInfo} info={info} onBack={handleBack as () => void} showSearchBar={showSearchBar} searchText={searchText} isFuzzySearch={isFuzzySearch} onToggleSearch={handleToggleSearch} onSearchTextChanged={handleSearchTextChanged} onToggleSearchMode={handleToggleSearchMode} />
  ), [detailInfo, info, handleBack, showSearchBar, searchText, isFuzzySearch, handleToggleSearch, handleSearchTextChanged, handleToggleSearchMode])

  const handleListUpdate = useCallback((newList: LX.Music.MusicInfoOnline[]) => {
    setDetailInfo(prev => ({
      ...prev,
      total: newList.length,
    }))
  }, [])

  // 歌单信息 context 必须包住【页头 + 歌曲列表】：
  // 页头里的操作栏（播放全部 / 收藏歌单）是用 useListInfo() 取歌单 id/source 的，
  // 之前 Provider 只包了 body（MusicList），页头落在 Provider 之外，拿到的是
  // createContext 的默认值（id=''、source='kw'），于是：
  //   「播放全部」→ 用空 id 写临时列表（只有页面已加载的那部分歌）+ 用空 id 去拉完整歌单
  //   （必然失败，且失败被静默吞掉）→ 临时播放列表永远缺歌；
  //   「收藏歌单」→ 同理用空 id，会收藏出一个空歌单。
  const detailContent = (
    <ListInfoContext.Provider value={info}>
      <LandscapeDetailLayout
        header={ListHeaderComponent}
        // 歌单详情内嵌在 Home 右栏（左侧已让出导航栏/标签栏宽度），
        // 横屏若再左右分栏，列表会被挤到 ~400pt 还要拆两列，歌曲名/来源显示不全。
        // 改为上下堆叠：header（封面/简介/收藏歌单·播放全部·返回）全宽在上，
        // 歌曲列表占满下方整行宽度并延伸到最右侧，两列各自获得充足宽度。
        stackOnLandscape
        body={
          <MusicList ref={musicListRef} playingId={playerMusicInfo.id} componentId={commonState.componentIds[commonState.componentIds.length - 1]?.id} isCreator={true} searchText={searchText} isFuzzySearch={isFuzzySearch} onListUpdate={handleListUpdate} />
        }
        footer={handleBack ? <SwipeBackArea onBack={handleBack} /> : undefined}
      />
    </ListInfoContext.Provider>
  )

  // 作为独立页面 push 时（无 onBack）需要 PageContent 提供全局背景与窗口尺寸测量；
  // 内嵌在 SongList/Search/TxPlaylist 等 Home 子页面时，外部已由 Home 的 PageContent 兜底，
  // 若再包一层 PageContent，其 SizeView 会按右侧面板尺寸覆写 windowSizeTools，
  // 导致 useHorizontalMode 误判为竖屏，iPad 横屏下详情页布局异常/跳动。
  return onBack ? detailContent : <PageContent>{detailContent}</PageContent>
}

const styles = createStyle({
  listHeaderContainer: {
    flexDirection: 'column',
    flexWrap: 'nowrap',
  },
  headerContent: {
    flexDirection: 'row',
    flexGrow: 0,
    flexShrink: 0,
    paddingHorizontal: designSpacing.md,
    paddingTop: designSpacing.md,
  },
  listItemImg: {
    flexGrow: 0,
    flexShrink: 0,
    overflow: 'hidden',
  },
  cover: {
    flex: 1,
    borderRadius: designRadius.md,
  },
  titleContent: {
    flexDirection: 'column',
    flexGrow: 1,
    flexShrink: 1,
    paddingLeft: designSpacing.md,
  },
  // 【第 290 轮】标题行：歌单名 + 搜索图标（搜索图标贴右，纵向保持贴顶）
  titleRow: {
    flexDirection: 'row',
    alignItems: 'flex-start',
  },
  name: {
    flexGrow: 1,
    flexShrink: 1,
    fontWeight: '800',
  },
  playCount: {
    position: 'absolute',
    // 角标统一约定（与 PlaylistCard.tsx、SongList/ListItem.tsx 逐字一致）：
    // 从原先的「右下角 bottom:8/right:8 + paddingH 8（小于半高，圆弧有削字隐患）」改为右上角
    // 贴角 top/right 2（2026-10-01 需求「数字位置再往右上角靠近一点」，4 → 2）、
    // 固定高 20、水平内边距 10 ≥ 半高；居中交给 View 的居中三件套。
    top: 2,
    right: 2,
    height: 20,
    paddingHorizontal: 10,
    borderRadius: designRadius.pill,
    backgroundColor: 'rgba(0,0,0,0.55)',
    alignItems: 'center',
    justifyContent: 'center',
  },
  playCountText: {
    textAlign: 'center',
  },
  descContainer: {
    flexDirection: 'row',
    alignItems: 'center',
    flexGrow: 1,
    flexShrink: 1,
  },
  searchIcon: {
    width: 40,
    height: 40,
    borderRadius: designRadius.pill,
    marginLeft: designSpacing.sm,
    justifyContent: 'center',
    alignItems: 'center',
  },
  searchBarContainer: {
    flexDirection: 'row',
    alignItems: 'center',
    paddingHorizontal: 5,
    paddingVertical: 5,
    // 【第 292 轮】搜索框左缘与歌单封面左缘对齐：取与 headerContent.paddingHorizontal 同源
    // 的 designSpacing.md（同一 createStyle 缩放）；右侧 paddingRight(5) 保持不变。
    paddingLeft: designSpacing.md,
  },
  searchInput: {
    flex: 1,
    height: 32,
    borderWidth: 0,
    // 4 已低于最小圆角档 designRadius.sm(6)：按「就近向下取档」没有更小的档位，
    // 保持 REF 量级的小圆角（改 sm 反而会把圆角放大回 6，与「倒角减小」相反）
    borderRadius: 4,
    paddingHorizontal: 10,
    fontSize: 14,
    justifyContent: 'center',
  },
  searchModeButton: {
    width: 40,
    justifyContent: 'center',
    alignItems: 'center',
  },
  subscribeButton: {
    width: 40,
    height: 40,
    marginLeft: designSpacing.sm,
    justifyContent: 'center',
    alignItems: 'center',
  },
  favoritesPlaceholder: {
    flex: 1,
    justifyContent: 'center',
    alignItems: 'center',
    // 同 searchInput：4 低于最小档 sm(6)，保持 REF 量级的小圆角
    borderRadius: 4,
  },
})
