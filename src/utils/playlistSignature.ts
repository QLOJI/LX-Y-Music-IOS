// 歌单列表「内容签名」：仅用于比对前后两次拉取的内容是否变化（不用于展示）。
// 纳入 名称 / 封面 / 歌单内歌曲数 / 简介（不同平台字段名不同，做兼容取值）——
// 歌曲增删、改名、换封面、改简介都会让签名变化；顺序变化也算变化。
const sigField = (item: any, keys: string[]) => {
  for (const key of keys) {
    const value = item?.[key]
    if (value !== undefined && value !== null) return String(value)
  }
  return ''
}

export const playlistSignature = (item: any): string => [
  sigField(item, ['id']),
  sigField(item, ['name']),
  sigField(item, ['cover', 'coverImgUrl', 'img']),
  sigField(item, ['songCount', 'trackCount', 'total']),
  sigField(item, ['desc', 'description']),
].join('|')

export const playlistListSignature = (list: any[] | null | undefined): string =>
  (list ?? []).map(playlistSignature).join('\n')
