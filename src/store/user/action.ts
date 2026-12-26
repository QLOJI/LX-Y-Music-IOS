import state, { type FollowedArtistInfo, type SubscribedAlbumInfo, type SubscribedPlaylistInfo, type TxPlaylistInfo, type KgPlaylistInfo } from './state'

export const setWyUid = (uid: string) => {
  state.wy_uid = uid
  global.state_event.wyUidChanged()
}
export const setWyVipType = (type: number) => {
  state.wy_vip_type = type
}
export const setWyLikedSongs = (ids: Array<string | number>) => {
  state.wy_liked_song_ids = new Set(ids.map(String))
  global.state_event.wyLikedListChanged()
}
/** 批量并入网易云喜欢集合（自建歌单曲目），只广播一次；不覆盖已有集合。 */
export const addWyLikedSongs = (ids: Array<string | number>) => {
  let changed = false
  for (const raw of ids) {
    const id = String(raw)
    if (!id || state.wy_liked_song_ids.has(id)) continue
    state.wy_liked_song_ids.add(id)
    changed = true
  }
  if (changed) global.state_event.wyLikedListChanged()
}
export const addWyLikedSong = (id: string | number) => {
  const strId = String(id)
  if (state.wy_liked_song_ids.has(strId)) return
  state.wy_liked_song_ids.add(strId)
  global.state_event.wyLikedListChanged()
}
export const removeWyLikedSong = (id: string | number) => {
  const strId = String(id)
  if (!state.wy_liked_song_ids.has(strId)) return
  state.wy_liked_song_ids.delete(strId)
  global.state_event.wyLikedListChanged()
}

export const setWyFollowedArtists = (artists: FollowedArtistInfo[]) => {
  state.wy_followed_artists = artists
  state.wy_followed_artist_ids = new Set(artists.map(a => String(a.id)))
  global.state_event.wyFollowedListChanged()
}

export const addWyFollowedArtist = (artist: FollowedArtistInfo) => {
  const strId = String(artist.id)
  if (state.wy_followed_artist_ids.has(strId)) return
  state.wy_followed_artists = [artist, ...state.wy_followed_artists]
  state.wy_followed_artist_ids.add(strId)
  global.state_event.wyFollowedListChanged()
}

export const removeWyFollowedArtist = (id: string | number) => {
  const strId = String(id)
  if (!state.wy_followed_artist_ids.has(strId)) return
  state.wy_followed_artists = state.wy_followed_artists.filter(a => String(a.id) !== strId)
  state.wy_followed_artist_ids.delete(strId)
  global.state_event.wyFollowedListChanged()
}

export const setWySubscribedAlbums = (albums: SubscribedAlbumInfo[]) => {
  state.wy_subscribed_albums = albums
  global.state_event.wySubscribedAlbumsChanged()
}

export const addWySubscribedAlbum = (album: SubscribedAlbumInfo) => {
  if (state.wy_subscribed_albums.some(a => String(a.id) === String(album.id))) return
  state.wy_subscribed_albums = [album, ...state.wy_subscribed_albums]
  global.state_event.wySubscribedAlbumsChanged()
}

export const removeWySubscribedAlbum = (id: string | number) => {
  const strId = String(id)
  const index = state.wy_subscribed_albums.findIndex(a => String(a.id) === strId)
  if (index < 0) return
  const newList = [...state.wy_subscribed_albums]
  newList.splice(index, 1)
  state.wy_subscribed_albums = newList
  global.state_event.wySubscribedAlbumsChanged()
}

export const setWySubscribedPlaylists = (playlists: SubscribedPlaylistInfo[]) => {
  state.wy_subscribed_playlists = playlists
  global.state_event.wySubscribedPlaylistsChanged()
}

export const addWySubscribedPlaylist = (playlist: SubscribedPlaylistInfo) => {
  if (state.wy_subscribed_playlists.some(p => String(p.id) === String(playlist.id))) return
  state.wy_subscribed_playlists = [playlist, ...state.wy_subscribed_playlists]
  global.state_event.wySubscribedPlaylistsChanged()
}

export const removeWySubscribedPlaylist = (id: string | number) => {
  const strId = String(id)
  const index = state.wy_subscribed_playlists.findIndex(p => String(p.id) === strId)
  if (index < 0) return
  const newList = [...state.wy_subscribed_playlists]
  newList.splice(index, 1)
  state.wy_subscribed_playlists = newList
  global.state_event.wySubscribedPlaylistsChanged()
}

export const updateWySubscribedPlaylist = (id: string | number, details: Partial<SubscribedPlaylistInfo>) => {
  const strId = String(id)
  const index = state.wy_subscribed_playlists.findIndex(p => String(p.id) === strId)
  if (index > -1) {
    const updatedPlaylist = { ...state.wy_subscribed_playlists[index], ...details }
    const newList = [...state.wy_subscribed_playlists]
    newList.splice(index, 1, updatedPlaylist)
    state.wy_subscribed_playlists = newList
    global.state_event.wySubscribedPlaylistsChanged()
  }
}
export const updateWySubscribedPlaylistTrackCount = (id: string | number, change: number) => {
  const strId = String(id)
  const index = state.wy_subscribed_playlists.findIndex(p => String(p.id) === strId)

  if (index > -1) {
    const updatedPlaylist = {
      ...state.wy_subscribed_playlists[index],
      trackCount: state.wy_subscribed_playlists[index].trackCount + change,
    }
    const newList = [...state.wy_subscribed_playlists]
    newList.splice(index, 1, updatedPlaylist)

    state.wy_subscribed_playlists = newList
    global.state_event.wySubscribedPlaylistsChanged()
  }
}

// 本次会话里用户手动改过的喜欢状态（true=喜欢 / false=取消）。启动时拉「我喜欢」
// 是异步的：请求发出后用户立刻点红心，等整份列表回来时会用旧快照覆盖本地集合，
// 界面就是「变红后马上恢复原样」。这份覆盖表在 setTxLikedSongs 落到集合上，
// 让旧快照盖不掉用户在当前会话里的明确操作；重启 App 自动清空。
const txLikedOverrides = new Map<string, boolean>()

export const setTxLikedSongs = (ids: Array<string | number>) => {
  const next = new Set(ids.map(String))
  for (const [id, liked] of txLikedOverrides) {
    if (liked) next.add(id)
    else next.delete(id)
  }
  state.tx_liked_song_ids = next
  global.state_event.txLikedListChanged()
}
export const clearTxLikedSongs = () => {
  txLikedOverrides.clear()
  state.tx_liked_song_ids = new Set()
  global.state_event.txLikedListChanged()
}
export const addTxLikedSong = (id: string | number) => {
  const strId = String(id)
  txLikedOverrides.set(strId, true)
  if (state.tx_liked_song_ids.has(strId)) return
  state.tx_liked_song_ids.add(strId)
  global.state_event.txLikedListChanged()
}
export const removeTxLikedSong = (id: string | number) => {
  const strId = String(id)
  txLikedOverrides.set(strId, false)
  if (!state.tx_liked_song_ids.has(strId)) return
  state.tx_liked_song_ids.delete(strId)
  global.state_event.txLikedListChanged()
}
/**
 * 一次写入同一首歌的全部候选键（songId / songmid / strMediaMid…），只广播一次。
 * 行内红心可能拿其中任意一个键来查，全部写入后不管用哪个都不会漏。
 */
export const addTxLikedSongs = (ids: Array<string | number>) => {
  let changed = false
  for (const raw of ids) {
    const id = String(raw)
    if (!id) continue
    txLikedOverrides.set(id, true)
    if (state.tx_liked_song_ids.has(id)) continue
    state.tx_liked_song_ids.add(id)
    changed = true
  }
  if (changed) global.state_event.txLikedListChanged()
}
export const removeTxLikedSongs = (ids: Array<string | number>) => {
  let changed = false
  for (const raw of ids) {
    const id = String(raw)
    if (!id) continue
    txLikedOverrides.set(id, false)
    if (!state.tx_liked_song_ids.has(id)) continue
    state.tx_liked_song_ids.delete(id)
    changed = true
  }
  if (changed) global.state_event.txLikedListChanged()
}

export const setTxSubscribedPlaylists = (playlists: TxPlaylistInfo[]) => {
  state.tx_subscribed_playlists = playlists
  global.state_event.txSubscribedPlaylistsChanged()
}
export const addTxSubscribedPlaylist = (playlist: TxPlaylistInfo) => {
  if (state.tx_subscribed_playlists.some(p => String(p.id) === String(playlist.id))) return
  state.tx_subscribed_playlists = [playlist, ...state.tx_subscribed_playlists]
  global.state_event.txSubscribedPlaylistsChanged()
}
export const removeTxSubscribedPlaylist = (id: string | number) => {
  const strId = String(id)
  const index = state.tx_subscribed_playlists.findIndex(p => String(p.id) === strId)
  if (index < 0) return
  const newList = [...state.tx_subscribed_playlists]
  newList.splice(index, 1)
  state.tx_subscribed_playlists = newList
  global.state_event.txSubscribedPlaylistsChanged()
}

// 【第 294 轮】QQ 收藏歌单（收藏的他人歌单）：与自建歌单列表分开存，爱心状态 / 取消收藏按它判定。
export const setTxCollectedPlaylists = (playlists: TxPlaylistInfo[]) => {
  state.tx_collected_playlists = playlists
  global.state_event.txCollectedPlaylistsChanged()
}
export const addTxCollectedPlaylist = (playlist: TxPlaylistInfo) => {
  const id = String(playlist.id).replace(/^tx__/, '')
  if (state.tx_collected_playlists.some(p => String(p.id).replace(/^tx__/, '') === id)) return
  state.tx_collected_playlists = [playlist, ...state.tx_collected_playlists]
  global.state_event.txCollectedPlaylistsChanged()
}
export const removeTxCollectedPlaylist = (id: string | number) => {
  const strId = String(id).replace(/^tx__/, '')
  const index = state.tx_collected_playlists.findIndex(p => String(p.id).replace(/^tx__/, '') === strId)
  if (index < 0) return
  const newList = [...state.tx_collected_playlists]
  newList.splice(index, 1)
  state.tx_collected_playlists = newList
  global.state_event.txCollectedPlaylistsChanged()
}

export const setKgLikedSongs = (ids: Array<string | number>) => {
  state.kg_liked_song_ids = new Set(ids.map(String))
  global.state_event.kgLikedListChanged()
}
/** 批量并入酷狗喜欢集合（自建歌单曲目），只广播一次；不覆盖已有集合。 */
export const addKgLikedSongs = (ids: Array<string | number>) => {
  let changed = false
  for (const raw of ids) {
    const id = String(raw)
    if (!id || state.kg_liked_song_ids.has(id)) continue
    state.kg_liked_song_ids.add(id)
    changed = true
  }
  if (changed) global.state_event.kgLikedListChanged()
}
export const addKgLikedSong = (id: string | number) => {
  const strId = String(id)
  if (state.kg_liked_song_ids.has(strId)) return
  state.kg_liked_song_ids.add(strId)
  global.state_event.kgLikedListChanged()
}
export const removeKgLikedSong = (id: string | number) => {
  const strId = String(id)
  if (!state.kg_liked_song_ids.has(strId)) return
  state.kg_liked_song_ids.delete(strId)
  global.state_event.kgLikedListChanged()
}

export const setKgSubscribedPlaylists = (playlists: KgPlaylistInfo[]) => {
  state.kg_subscribed_playlists = playlists
  global.state_event.kgSubscribedPlaylistsChanged()
}
export const addKgSubscribedPlaylist = (playlist: KgPlaylistInfo) => {
  if (state.kg_subscribed_playlists.some(p => String(p.id) === String(playlist.id))) return
  state.kg_subscribed_playlists = [playlist, ...state.kg_subscribed_playlists]
  global.state_event.kgSubscribedPlaylistsChanged()
}
export const removeKgSubscribedPlaylist = (id: string | number) => {
  const strId = String(id)
  const index = state.kg_subscribed_playlists.findIndex(p => String(p.id) === strId)
  if (index < 0) return
  const newList = [...state.kg_subscribed_playlists]
  newList.splice(index, 1)
  state.kg_subscribed_playlists = newList
  global.state_event.kgSubscribedPlaylistsChanged()
}
