import { getJumpListId, playList } from '@/core/player/player'
import { useMemo, useRef, useState, useEffect, forwardRef, useImperativeHandle, useCallback, type ReactElement } from 'react'
import {
  FlatList,
  type NativeScrollEvent,
  type NativeSyntheticEvent,
  type FlatListProps, Keyboard,
} from 'react-native'

import OnlineListItem from '@/components/OnlineList/ListItem'
import listState from '@/store/list/state'
import playerState from '@/store/player/state'
import { getListPosition, getListPrevSelectId, saveListPosition } from '@/utils/data'
// import { useMusicList } from '@/store/list/hook'
import { getListMusics, setActiveList } from '@/core/list'
import ListItem, { ITEM_HEIGHT } from './ListItem'
import { createStyle, getRowInfo } from '@/utils/tools'
import { useHorizontalMode } from '@/utils/hooks'
import { usePlayInfo, usePlayMusicInfo } from '@/store/player/hook'
import type { Position } from './ListMenu'
import type { SelectMode } from './MultipleModeBar'
import { useActiveListId } from '@/store/list/hook'
import { useSettingValue } from '@/store/setting/hook'
import { useBottomOverlayInset } from '@/store/common/hook'

type FlatListType = FlatListProps<LX.Music.MusicInfo>

export interface ListProps {
  header?: ReactElement
  /** 指定初始载入的列表 id。传入时优先于持久化的「上次选中列表」。 */
  listId?: string
  onShowMenu: (musicInfo: LX.Music.MusicInfo, index: number, position: Position) => void
  onMuiltSelectMode: () => void
  onSelectAll: (isAll: boolean) => void
  showCover: boolean
}
export interface ListType {
  setIsMultiSelectMode: (isMultiSelectMode: boolean) => void
  setSelectMode: (mode: SelectMode) => void
  selectAll: (isAll: boolean) => void
  getSelectedList: () => LX.List.ListMusics
  scrollToInfo: (info: LX.Music.MusicInfo) => void
  scrollToTop: () => void
}

const usePlayIndex = () => {
  const activeListId = useActiveListId()
  const playMusicInfo = usePlayMusicInfo()
  const playInfo = usePlayInfo()

  const playIndex = useMemo(() => {
    return playMusicInfo.listId == activeListId ? playInfo.playIndex : -1
  }, [activeListId, playInfo.playIndex, playMusicInfo.listId])

  return playIndex
}

const List = forwardRef<ListType, ListProps>(
  ({ header, listId, onShowMenu, onMuiltSelectMode, onSelectAll, showCover }, ref) => {
    // const t = useI18n()
    const flatListRef = useRef<FlatList>(null)
    const [currentList, setList] = useState<LX.List.ListMusics>([])
    // 当前列表数据的镜像引用 + 版本号：handleChange / musicInfoUpdate 时原地更新行对象，
    // 保持 data 数组引用不变 → FlatList(VirtualizedList) 不重算渲染窗口，
    // 避免播放中列表被重置回 initialNumToRender 而「加载不全 / 空白」。
    const listDataRef = useRef<LX.List.ListMusics>([])
    const [listVersion, setListVersion] = useState(0)
    const listFirstScrollRef = useRef(false)
    const isMultiSelectModeRef = useRef(false)
    const selectModeRef = useRef<SelectMode>('single')
    const prevSelectIndexRef = useRef(-1)
    const [selectedList, setSelectedList] = useState<LX.List.ListMusics>([])
    const selectedListRef = useRef<LX.List.ListMusics>([])
    const currentListIdRef = useRef('')
    const waitJumpListPositionRef = useRef(false)
    // 列信息必须响应式：iPad 旋转/分屏跨过宽高比阈值时重新计算，
    // 否则 useRef 固化挂载时刻的值，numColumns 永不更新。
    // numColumns 变更时 FlatList 必须重挂载（见下方 key），否则 RN 会报错。
    const isHorizontal = useHorizontalMode()
    const rowInfo = useMemo(() => {
      void isHorizontal
      return getRowInfo()
    }, [isHorizontal])
    const numColumns = rowInfo.rowNum ?? 1
    // [] 依赖的 effect（首次载入定位到当前播放歌曲）内需要读到最新列数，用 ref 镜像
    const rowInfoRef = useRef(rowInfo)
    rowInfoRef.current = rowInfo
    const isShowAlbumName = useSettingValue('list.isShowAlbumName')
    const isShowInterval = useSettingValue('list.isShowInterval')
    const isShowSource = useSettingValue('list.isShowSource')
    // console.log('render music list')

    useImperativeHandle(ref, () => ({
      setIsMultiSelectMode(isMultiSelectMode) {
        isMultiSelectModeRef.current = isMultiSelectMode
        if (!isMultiSelectMode) {
          prevSelectIndexRef.current = -1
          handleUpdateSelectedList([])
        }
      },
      setSelectMode(mode) {
        selectModeRef.current = mode
      },
      selectAll(isAll) {
        let list: LX.List.ListMusics
        if (isAll) {
          list = [...currentList]
        } else {
          list = []
        }
        selectedListRef.current = list
        setSelectedList(list)
      },
      getSelectedList() {
        return selectedListRef.current
      },
      scrollToInfo(info) {
        void getListMusics(listState.activeListId).then((list) => {
          const index = list.findIndex((m) => m.id == info.id)
          if (index < 0) return
          flatListRef.current?.scrollToIndex({
            index: Math.floor(index / numColumns),
            viewPosition: 0.3,
            animated: true,
          })
        })
      },
      scrollToTop() {
        flatListRef.current?.scrollToOffset({
          offset: 0,
          animated: true,
        })
      },
    }))

    useEffect(() => {
      // 卸载护栏：本 effect 里的加载链是「异步取数据 → rAF → 再 rAF」，而用户完全
      // 可能在这条链跑完之前就按「返回」离开歌曲列表（反复进出「我的收藏」时尤其
      // 常见）。没有护栏的话，链尾会在已卸载的组件上 setState，并对已经销毁的
      // FlatList 调 scrollToIndex / scrollToOffset —— 每次进出都留一串迟到回调，
      // 是本页「反复进出后只剩列表能滑、其余点击全失效」的可疑来源之一。
      let cancelled = false
      // 「正在换列表」标志：换列表链是「异步取数据 → rAF → 再 rAF」，数据落地前
      // flatListRef 里还是旧列表。长按封面跳转若在这段窗口里直接 scrollToIndex，
      // 要么滚到错的歌、要么抛越界。置位后由内层 rAF 消费 waitJumpListPositionRef
      // 补做滚动（那里数据已经 setList 完）。
      let isUpdatingList = true
      const rafIds: number[] = []
      const scheduleRaf = (fn: () => void) => {
        rafIds.push(requestAnimationFrame(() => {
          if (cancelled) return
          fn()
        }))
      }
      const updateList = (id: string) => {
        if (cancelled || currentListIdRef.current == id) return
        isUpdatingList = true
        setList([])
        listDataRef.current = []
        currentListIdRef.current = id
        void Promise.all([getListMusics(id), getListPosition(id)])
          .then(([list, position]) => {
            if (cancelled) return
            scheduleRaf(() => {
              if (currentListIdRef.current != id) return
              selectedListRef.current = []
              setSelectedList([])
              listDataRef.current = list
              setList(list)
              setListVersion((v) => v + 1)
              scheduleRaf(() => {
                isUpdatingList = false
                listFirstScrollRef.current = true
                if (waitJumpListPositionRef.current) {
                  waitJumpListPositionRef.current = false
                  // 这里**故意**用严格判定（不是 getJumpListId）：定位到这个下标的前提是
                  // 「正在播的这首歌确实属于本列表」。若是「稍后播放」插播的歌（playMusicInfo
                  // 没有来源列表、playIndex 仍指向上一次正常播放的曲目），按它滚动会停到
                  // 一首不相干的歌上；此时只打开列表、回落到下方的位置恢复。
                  if (playerState.playMusicInfo.listId == id && playerState.playInfo.playIndex > -1) {
                    try {
                      flatListRef.current?.scrollToIndex({
                        index: Math.floor(
                          playerState.playInfo.playIndex / (rowInfoRef.current.rowNum ?? 1),
                        ),
                        viewPosition: 0.3,
                        animated: false,
                      })
                      return
                    } catch {}
                  }
                }
                flatListRef.current?.scrollToOffset({ offset: position, animated: false })
              })
            })
          })
          .catch(() => {
            // getListMusics / getListPosition 任一 reject 时，绝不能把列表永久停在 []，
            // 否则「重新打开歌单直接空白」。
          })
      }
      const handleChange = (ids: string[]) => {
        if (cancelled || !ids.includes(listState.activeListId)) return
        const id = listState.activeListId
        void getListMusics(id).then((list) => {
          if (cancelled || currentListIdRef.current != id) return
          selectedListRef.current = []
          setSelectedList([])
          // 原地同步行对象，保持 data 引用不变，避免整表替换触发渲染窗口重置。
          const current = listDataRef.current
          if (current.length === list.length) {
            for (let i = 0; i < list.length; i++) current[i] = list[i]
            setListVersion((v) => v + 1)
          } else {
            listDataRef.current = list
            setList(list)
            setListVersion((v) => v + 1)
          }
        })
      }

      // 长按迷你播放器封面 → 跳到「正在播放的那条列表 + 正在播放的那一首」（对齐参考工程）。
      // 与挂载时「listId 属性 == 播放列表 id」那条路径互补：这里覆盖的是**列表已经挂载**
      // 的情况（横屏分栏常驻、竖屏覆盖层正开着），此时 props.listId 不会重新触发挂载链，
      // 必须靠这次事件驱动。
      const handleJumpPosition = () => {
        // 延后一帧：同一次长按里 NewListUI 也在处理这个事件（设 openListIdRef、
        // setActiveList、打开覆盖层），本组件可能正好处于「props.listId 变了、挂载链
        // 刚起步」的中间态，此刻 currentListIdRef 还是旧值、FlatList 里还是旧数据，
        // 立即判定会选错分支。等一帧让它先落定。
        // 用 scheduleRaf 而不是裸 requestAnimationFrame，是为了吃到卸载护栏
        // （裸 rAF 会在组件卸载后照样回调，对已销毁的 FlatList 调滚动）。
        scheduleRaf(() => {
          const listId = getJumpListId()
          if (!listId) return
          // 「这首歌是否真的属于这条列表」：正常情况两者相等；「稍后播放」插播的歌
          // 没有来源列表（getJumpListId 回退成了播放器当前列表），此时 playIndex
          // 指的是列表里**上一首**的位置，按它滚动会停到错的歌上 —— 只换列表、不定位。
          const isMusicInList = playerState.playMusicInfo.listId == listId
          // 判据用 currentListIdRef（**实际装着哪条列表**）而不是 listState.activeListId：
          // 长按跳转有两个入口，NewListUI 会先把 activeListId 设成目标列表再打开覆盖层，
          // 若这里仍拿 activeListId 判定，会走进「同一条列表」分支、只对旧数据滚一下，
          // 列表根本不会换。只有「实际装着的列表 ≠ 目标列表」才需要换。
          if (listId != currentListIdRef.current) {
            // 先把等待标志立起来再触发载入：事件中心（Event 基类）的 emit 是
            // setImmediate 异步派发的，setActiveList 会经 state_event.mylistToggled
            // 在下一个宏任务里回到 updateList；顺序反了会漏掉这一轮。
            waitJumpListPositionRef.current = true
            if (listState.activeListId != listId) {
              // 常规路径：经 mylistToggled → updateList 换列表
              setActiveList(listId)
            } else {
              // activeListId 已经是目标列表（NewListUI 先设过），mylistToggled 会被
              // setActiveList 的「id 未变则早退」吞掉，这里直接换。
              updateList(listId)
            }
          } else if (isMusicInList && playerState.playInfo.playIndex > -1) {
            // isMusicInList 守卫（本地增强）：「稍后播放」插播时 listId 是回退值，
            // playIndex 指向的是**正在播的那首之外的歌**，此时只让列表露出来
            // （上面分支已负责换列表），不按下标滚动。
            if (isUpdatingList) {
              // 数据还没落地，交给内层 rAF
              waitJumpListPositionRef.current = true
            } else {
              try {
                flatListRef.current?.scrollToIndex({
                  index: Math.floor(playerState.playInfo.playIndex / (rowInfoRef.current.rowNum ?? 1)),
                  viewPosition: 0.3,
                  animated: true,
                })
              } catch {}
            }
          }
        })
      }

      // 初始载入哪条列表：
      // 1) 优先用父级显式传入的 listId（用户刚点的那一条）——「点开我的收藏 →
      //    返回 → 立刻再点开」时，持久化的「上次选中列表」可能还是返回时写入的
      //    default，只按持久化值载入会进错列表，观感就是「点了但没进去」。
      // 2) 没传时退回持久化值。
      const initialListId = listId
      if (initialListId) {
        // getJumpListId 而非 playMusicInfo.listId（本地增强）：与 handleJumpPosition
        // 同一口径，「稍后播放」插播时也算「这首歌在这个列表里」，打开列表后由
        // 挂载链里的严格判定决定要不要定位（插播歌不定位，见该处注释）。
        waitJumpListPositionRef.current = getJumpListId() === initialListId
        updateList(initialListId)
      } else void getListPrevSelectId().then(updateList)

      global.state_event.on('mylistToggled', updateList)
      global.app_event.on('myListMusicUpdate', handleChange)
      global.app_event.on('jumpListPosition', handleJumpPosition)

      return () => {
        cancelled = true
        for (const id of rafIds) cancelAnimationFrame(id)
        rafIds.length = 0
        global.state_event.off('mylistToggled', updateList)
        global.app_event.off('myListMusicUpdate', handleChange)
        global.app_event.off('jumpListPosition', handleJumpPosition)
      }
      // listId 刻意不进依赖：只在挂载时读一次即可（覆盖层每次打开都是全新挂载），
      // 进了依赖反而会在同一实例内因父级重渲染而重复跑整条加载链。
      // eslint-disable-next-line react-hooks/exhaustive-deps
    }, [])

    const activeIndex = usePlayIndex()
    const handlePlay = (index: number) => {
      void playList(listState.activeListId, index)
    }

    const handleUpdateSelectedList = (newList: LX.List.ListMusics) => {
      if (selectedListRef.current.length && newList.length == currentList.length) onSelectAll(true)
      else if (selectedListRef.current.length == currentList.length) onSelectAll(false)
      selectedListRef.current = newList
      setSelectedList(newList)
    }
    const handleSelect = (item: LX.Music.MusicInfo, pressIndex: number) => {
      let newList: LX.List.ListMusics
      if (selectModeRef.current == 'single') {
        prevSelectIndexRef.current = pressIndex
        const index = selectedListRef.current.indexOf(item)
        if (index < 0) {
          newList = [...selectedListRef.current, item]
        } else {
          newList = [...selectedListRef.current]
          newList.splice(index, 1)
        }
      } else {
        if (selectedListRef.current.length) {
          const prevIndex = prevSelectIndexRef.current
          const currentIndex = pressIndex
          if (prevIndex == currentIndex) {
            newList = []
          } else if (currentIndex > prevIndex) {
            newList = currentList.slice(prevIndex, currentIndex + 1)
          } else {
            newList = currentList.slice(currentIndex, prevIndex + 1)
            newList.reverse()
          }
        } else {
          newList = [item]
          prevSelectIndexRef.current = pressIndex
        }
      }

      handleUpdateSelectedList(newList)
    }

    const handlePress = (item: LX.Music.MusicInfo, index: number) => {
      // 同 OnlineList/List.tsx：去掉 rAF 延迟与 homePagerIdle 守卫（PagerView 已
      // scrollEnabled={false}，守卫已无意义，且历史上会把点击静默吞掉）。
      // 点击直接同步进入播放链路，避免 JS 帧驱动停摆时「列表能滑、点了没反应」。
      if (isMultiSelectModeRef.current) {
        handleSelect(item, index)
      } else {
        handlePlay(index)
      }
    }

    const handleLongPress = (item: LX.Music.MusicInfo, index: number) => {
      if (isMultiSelectModeRef.current) return
      prevSelectIndexRef.current = index
      handleUpdateSelectedList([item])
      onMuiltSelectMode()
    }

    const handleScroll = ({ nativeEvent }: NativeSyntheticEvent<NativeScrollEvent>) => {
      if (listFirstScrollRef.current) {
        listFirstScrollRef.current = false
        return
      }
      void saveListPosition(listState.activeListId, nativeEvent.contentOffset.y)
    }

    // renderItem 引用必须永远不变：每次 List 重新渲染时若 renderItem 是新函数，
    // VirtualizedList 会重置渲染窗口回 initialNumToRender，表现为播放中列表
    // 「只显示前面部分、下方空白/加载不全」。通过 ref 镜像所有依赖，useCallback([])
    // 固定引用；行级刷新由 extraData={listVersion|activeIndex} 驱动。
    const renderDepsRef = useRef({
      activeIndex,
      selectedList,
      handlePress,
      handleLongPress,
      onShowMenu,
      rowInfo,
      isShowAlbumName,
      isShowInterval,
      isShowSource,
      showCover,
      playingId: playerState.playMusicInfo.musicInfo?.id ?? '',
    })
    renderDepsRef.current = {
      activeIndex,
      selectedList,
      handlePress,
      handleLongPress,
      onShowMenu,
      rowInfo,
      isShowAlbumName,
      isShowInterval,
      isShowSource,
      showCover,
      playingId: playerState.playMusicInfo.musicInfo?.id ?? '',
    }
    // 底部悬浮层（迷你播放器 + 底部 Tab + 安全区）统一避让高度
    const bottomInset = useBottomOverlayInset()
    const renderItem = useCallback<NonNullable<FlatListType['renderItem']>>(({ item, index }) => {
      const d = renderDepsRef.current
      if (item.source === 'wy') {
        return (
          <OnlineListItem
            item={item as LX.Music.MusicInfoOnline}
            index={index}
            onPress={d.handlePress}
            onLongPress={d.handleLongPress}
            onShowMenu={d.onShowMenu}
            selectedList={d.selectedList as LX.Music.MusicInfoOnline[]}
            playingId={d.playingId}
            rowInfo={d.rowInfo}
            isShowAlbumName={d.isShowAlbumName}
            isShowInterval={d.isShowInterval}
            listId='dailyrec_wy'
            showSource={d.isShowSource}
            showCover={d.showCover}
            showCoverIndex
          />
        )
      } else {
        return (
          <ListItem
            item={item}
            index={index}
            activeIndex={d.activeIndex}
            onScrollBeginDrag={Keyboard.dismiss}
            onPress={d.handlePress}
            onLongPress={d.handleLongPress}
            onShowMenu={d.onShowMenu}
            selectedList={d.selectedList}
            rowInfo={d.rowInfo}
            isShowAlbumName={d.isShowAlbumName}
            isShowInterval={d.isShowInterval}
            showCover={d.showCover}
          />
        )
      }
    }, [])
    const getkey: FlatListType['keyExtractor'] = (item) => item.id
    const getItemLayout: FlatListType['getItemLayout'] = (data, index) => {
      return { length: ITEM_HEIGHT, offset: ITEM_HEIGHT * index, index }
    }

    return (
      <FlatList
        ref={flatListRef}
        onScroll={handleScroll}
        style={styles.list}
        contentContainerStyle={{ paddingBottom: bottomInset }}
        data={currentList}
        ListHeaderComponent={header}
        maxToRenderPerBatch={20}
        updateCellsBatchingPeriod={50}
        // key：numColumns 变更（旋转/分屏）时强制重挂载 FlatList——
        // RN 不支持运行中变更 numColumns，直接改值会崩溃；重挂载时数据保存在本组件 state 中不丢失
        key={`cols-${numColumns}`}
        numColumns={numColumns}
        horizontal={false}
        windowSize={10}
        removeClippedSubviews={false}
        initialNumToRender={30}
        // iOS 上必须显式设置 scrollEventThrottle，否则滚动事件只在手势结束时
        // 触发一次，VirtualizedList 渲染窗口无法跟随滚动，列表下方一片空白。
        scrollEventThrottle={16}
        renderItem={renderItem}
        keyExtractor={getkey}
        // listVersion 驱动「原地更新行对象」后的行级刷新；activeIndex 驱动播放态高亮行刷新。
        extraData={`${listVersion}|${activeIndex}`}
        getItemLayout={getItemLayout}
      />
    )
  },
)

const styles = createStyle({
  container: {
    flex: 1,
  },
  list: {
    flexGrow: 1,
    flexShrink: 1,
  },
})

export default List
