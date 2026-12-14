package com.guichaguri.trackplayer.service;

import android.content.Context;
import android.content.Intent;

/**
 * ExoPlayer 的 AudioTrack session id 只在播放器创建后才有值。
 * 把 session id 通过同进程广播抛给 App 侧音效模块，避免只能挂到全局 session 0。
 */
public final class LXAudioSession {
  public static final String ACTION_SESSION_CHANGED = "com.guichaguri.trackplayer.LX_AUDIO_SESSION_CHANGED";
  public static final String EXTRA_SESSION_ID = "session_id";

  private static volatile int sessionId = 0;

  private LXAudioSession() {}

  public static int getSessionId() {
    return sessionId;
  }

  public static void update(Context context, int id) {
    if (id <= 0 || id == sessionId) return;
    sessionId = id;
    Intent intent = new Intent(ACTION_SESSION_CHANGED);
    intent.setPackage(context.getPackageName());
    intent.putExtra(EXTRA_SESSION_ID, id);
    context.sendBroadcast(intent);
  }
}
