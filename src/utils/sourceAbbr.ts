// 平台英文缩写映射（用户指定：酷狗=KG，网易=WY，企鹅=QQ，酷我=KW，咪咕=MG）。
// 播放详情页音质/平台标（SourceQualityBadge）与播放列表行内平台标共用这一份。
export const SOURCE_ABBR: Record<string, string> = {
  kg: 'KG',
  wy: 'WY',
  tx: 'QQ',
  kw: 'KW',
  mg: 'MG',
  qs: 'QS',
  local: '本地',
  xm: 'XM',
  bilibili: 'BILI',
  gitee: 'GITEE',
}

export const getSourceAbbr = (source?: string | null): string =>
  source ? (SOURCE_ABBR[source] ?? source.toUpperCase()) : ''
