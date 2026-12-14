package com.guichaguri.trackplayer.service;

import androidx.annotation.Nullable;
import androidx.media3.common.C;
import androidx.media3.common.audio.AudioProcessor;
import androidx.media3.common.audio.BaseAudioProcessor;
import androidx.media3.common.util.UnstableApi;

import java.nio.ByteBuffer;
import java.nio.ByteOrder;
import java.nio.FloatBuffer;
import java.nio.ShortBuffer;

/**
 * ExoPlayer 软件音效处理器。
 *
 * 系统 AudioEffect 在部分车机/耳机上不可用，或者 Virtualizer 已被废弃，所以混响和 3D
 * 环绕在 AudioTrack 前通过 PCM 处理兜底；均衡器仍走系统 Equalizer，升降调走
 * PlaybackParameters。
 */
@UnstableApi
public final class LXSoundEffectAudioProcessor extends BaseAudioProcessor {
  private static volatile boolean reverbEnabled = false;
  private static volatile int reverbPreset = 0;
  private static volatile boolean pannerEnabled = false;
  private static volatile int pannerSoundR = 5;

  private static final int VISUALIZER_FFT_SIZE = 256;
  private static final int VISUALIZER_BIN_COUNT = VISUALIZER_FFT_SIZE / 2;
  private static final int VISUALIZER_FRAME_RATE = 60;
  private static final float VISUALIZER_SMOOTHING = 0.8f;
  private static final float VISUALIZER_MIN_DB = -100f;
  private static final float VISUALIZER_MAX_DB = -30f;
  private static final float[] VISUALIZER_WINDOW = createVisualizerWindow();
  private static final float VISUALIZER_WINDOW_SUM = sumVisualizerWindow();

  private static volatile boolean visualizerEnabled = false;
  private static volatile float[] visualizerSpectrum = new float[VISUALIZER_BIN_COUNT];

  public static void updateConfig(boolean reverb, int preset, boolean panner, int soundR) {
    reverbEnabled = reverb;
    reverbPreset = preset;
    pannerEnabled = panner;
    pannerSoundR = soundR;
  }

  /**
   * 打开/关闭音频可视化频谱计算，由播放详情页的可视化 View 在可见且播放时开启。
   */
  public static void setVisualizerEnabled(boolean enabled) {
    visualizerEnabled = enabled;
  }

  /**
   * 返回最近一帧频谱数据（128 个频段，值域 0~255，对应 Web Audio getByteFrequencyData）。
   */
  public static float[] getVisualizerSpectrum() {
    return visualizerSpectrum;
  }

  private static float[] createVisualizerWindow() {
    float[] window = new float[VISUALIZER_FFT_SIZE];
    double step = 2.0 * Math.PI / (VISUALIZER_FFT_SIZE - 1);
    for (int i = 0; i < VISUALIZER_FFT_SIZE; i++) {
      // Web Audio AnalyserNode 使用的 Blackman 窗
      window[i] = (float) (0.42 - 0.5 * Math.cos(step * i) + 0.08 * Math.cos(2 * step * i));
    }
    return window;
  }

  private static float sumVisualizerWindow() {
    float sum = 0f;
    for (float value : VISUALIZER_WINDOW) sum += value;
    return sum;
  }

  private int sampleRate = 44100;
  private int encoding = C.ENCODING_INVALID;
  private int channelCount = 0;

  private final float[] visualizerRing = new float[VISUALIZER_FFT_SIZE];
  private final float[] visualizerPrevMagnitude = new float[VISUALIZER_BIN_COUNT];
  private final float[] visualizerRe = new float[VISUALIZER_FFT_SIZE];
  private final float[] visualizerIm = new float[VISUALIZER_FFT_SIZE];
  private int visualizerRingPos = 0;
  private int visualizerSampleCount = 0;

  private final float[][][] combBuffers = new float[2][4][];
  private final int[][] combPositions = new int[2][4];
  private final float[][][] allpassBuffers = new float[2][2][];
  private final int[][] allpassPositions = new int[2][2];
  private int[] combDelays = new int[4];
  private int[] allpassDelays = new int[2];
  private float processedLeft = 0f;
  private float processedRight = 0f;

  @Override
  protected AudioFormat onConfigure(AudioFormat inputAudioFormat) throws UnhandledAudioFormatException {
    if (inputAudioFormat.channelCount != 2) return AudioFormat.NOT_SET;
    if (inputAudioFormat.encoding != C.ENCODING_PCM_16BIT &&
        inputAudioFormat.encoding != C.ENCODING_PCM_FLOAT) return AudioFormat.NOT_SET;

    sampleRate = inputAudioFormat.sampleRate;
    encoding = inputAudioFormat.encoding;
    channelCount = inputAudioFormat.channelCount;
    configureBuffers();
    return inputAudioFormat;
  }

  private void configureBuffers() {
    int scale = sampleRate > 0 ? sampleRate : 44100;
    int[] baseComb = {1557, 1617, 1491, 1425};
    int[] baseAllpass = {225, 556};
    for (int i = 0; i < 4; i++) {
      combDelays[i] = Math.max(1, baseComb[i] * scale / 44100);
    }
    for (int i = 0; i < 2; i++) {
      allpassDelays[i] = Math.max(1, baseAllpass[i] * scale / 44100);
    }
    for (int ch = 0; ch < 2; ch++) {
      for (int i = 0; i < 4; i++) {
        combBuffers[ch][i] = new float[combDelays[i]];
        combPositions[ch][i] = 0;
      }
      for (int i = 0; i < 2; i++) {
        allpassBuffers[ch][i] = new float[allpassDelays[i]];
        allpassPositions[ch][i] = 0;
      }
    }
  }

  @Override
  protected void onFlush() {
    for (int ch = 0; ch < 2; ch++) {
      for (int i = 0; i < 4; i++) {
        if (combBuffers[ch][i] != null) {
          java.util.Arrays.fill(combBuffers[ch][i], 0f);
          combPositions[ch][i] = 0;
        }
      }
      for (int i = 0; i < 2; i++) {
        if (allpassBuffers[ch][i] != null) {
          java.util.Arrays.fill(allpassBuffers[ch][i], 0f);
          allpassPositions[ch][i] = 0;
        }
      }
    }
    java.util.Arrays.fill(visualizerRing, 0f);
    java.util.Arrays.fill(visualizerPrevMagnitude, 0f);
    visualizerRingPos = 0;
    visualizerSampleCount = 0;
    visualizerSpectrum = new float[VISUALIZER_BIN_COUNT];
  }

  @Override
  public void queueInput(ByteBuffer inputBuffer) {
    if (channelCount != 2 || encoding == C.ENCODING_INVALID) {
      replaceOutputBuffer(inputBuffer.remaining()).put(inputBuffer).flip();
      return;
    }

    int frameSize = encoding == C.ENCODING_PCM_FLOAT ? 8 : 4;
    int frames = inputBuffer.remaining() / frameSize;
    ByteBuffer output = replaceOutputBuffer(inputBuffer.remaining());
    if (frames <= 0) {
      inputBuffer.position(inputBuffer.limit());
      output.flip();
      return;
    }

    inputBuffer.order(ByteOrder.nativeOrder());
    output.order(ByteOrder.nativeOrder());
    if (encoding == C.ENCODING_PCM_FLOAT) {
      FloatBuffer in = inputBuffer.asFloatBuffer();
      FloatBuffer out = output.asFloatBuffer();
      for (int i = 0; i < frames; i++) {
        float left = in.get();
        float right = in.get();
        feedVisualizerSample((left + right) * 0.5f);
        processSample(left, right);
        out.put(processedLeft);
        out.put(processedRight);
      }
    } else {
      ShortBuffer in = inputBuffer.asShortBuffer();
      ShortBuffer out = output.asShortBuffer();
      for (int i = 0; i < frames; i++) {
        float left = in.get() / 32768f;
        float right = in.get() / 32768f;
        feedVisualizerSample((left + right) * 0.5f);
        processSample(left, right);
        out.put((short) Math.max(-32768, Math.min(32767, Math.round(processedLeft * 32767f))));
        out.put((short) Math.max(-32768, Math.min(32767, Math.round(processedRight * 32767f))));
      }
    }
    inputBuffer.position(inputBuffer.limit());
    output.position(frames * frameSize);
    output.flip();
  }

  private void feedVisualizerSample(float sample) {
    if (!visualizerEnabled) return;
    visualizerRing[visualizerRingPos] = sample;
    visualizerRingPos = (visualizerRingPos + 1) % VISUALIZER_FFT_SIZE;
    visualizerSampleCount++;
    int interval = sampleRate > 0 ? Math.max(1, sampleRate / VISUALIZER_FRAME_RATE) : 735;
    if (visualizerSampleCount < interval) return;
    visualizerSampleCount = 0;
    computeVisualizerSpectrum();
  }

  private void computeVisualizerSpectrum() {
    int start = visualizerRingPos;
    for (int i = 0; i < VISUALIZER_FFT_SIZE; i++) {
      visualizerRe[i] = visualizerRing[(start + i) % VISUALIZER_FFT_SIZE] * VISUALIZER_WINDOW[i];
      visualizerIm[i] = 0f;
    }
    fft(visualizerRe, visualizerIm);

    float[] spectrum = new float[VISUALIZER_BIN_COUNT];
    float dbRange = VISUALIZER_MAX_DB - VISUALIZER_MIN_DB;
    for (int i = 0; i < VISUALIZER_BIN_COUNT; i++) {
      double magnitude = 2.0 * Math.sqrt(
          (double) visualizerRe[i] * visualizerRe[i] + (double) visualizerIm[i] * visualizerIm[i]
      ) / VISUALIZER_WINDOW_SUM;
      float smoothed = visualizerPrevMagnitude[i] * VISUALIZER_SMOOTHING
          + (float) magnitude * (1f - VISUALIZER_SMOOTHING);
      visualizerPrevMagnitude[i] = smoothed;

      double db = 20.0 * Math.log10(Math.max(smoothed, 1e-7f));
      float value = (float) ((db - VISUALIZER_MIN_DB) / dbRange * 255.0);
      if (value < 0f) value = 0f;
      else if (value > 255f) value = 255f;
      spectrum[i] = value;
    }
    visualizerSpectrum = spectrum;
  }

  private static void fft(float[] re, float[] im) {
    int n = re.length;
    int j = 0;
    for (int i = 0; i < n; i++) {
      if (i < j) {
        float tempRe = re[i];
        re[i] = re[j];
        re[j] = tempRe;
        float tempIm = im[i];
        im[i] = im[j];
        im[j] = tempIm;
      }
      int bit = n >> 1;
      while ((j & bit) != 0 && bit > 0) {
        j ^= bit;
        bit >>= 1;
      }
      j ^= bit;
    }

    for (int len = 2; len <= n; len <<= 1) {
      double angle = -2.0 * Math.PI / len;
      float wRe = (float) Math.cos(angle);
      float wIm = (float) Math.sin(angle);
      for (int i = 0; i < n; i += len) {
        float curRe = 1f;
        float curIm = 0f;
        int half = len >> 1;
        for (int k = 0; k < half; k++) {
          int u = i + k;
          int v = u + half;
          float vr = re[v] * curRe - im[v] * curIm;
          float vi = re[v] * curIm + im[v] * curRe;
          re[v] = re[u] - vr;
          im[v] = im[u] - vi;
          re[u] += vr;
          im[u] += vi;
          float nextRe = curRe * wRe - curIm * wIm;
          curIm = curRe * wIm + curIm * wRe;
          curRe = nextRe;
        }
      }
    }
  }

  private void processSample(float left, float right) {
    if (reverbEnabled) {
      left = processReverb(0, left);
      right = processReverb(1, right);
    }
    if (pannerEnabled) {
      float mid = (left + right) * 0.5f;
      float side = (left - right) * 0.5f;
      float width = 1.0f + Math.max(1, Math.min(30, pannerSoundR)) * 0.035f;
      left = mid + side * width;
      right = mid - side * width;
    }
    processedLeft = Math.max(-1f, Math.min(1f, left));
    processedRight = Math.max(-1f, Math.min(1f, right));
  }

  private float processReverb(int channel, float input) {
    float preset = Math.max(0, Math.min(6, reverbPreset));
    float feedback = 0.62f + preset * 0.028f;
    float wetMix = 0.22f + preset * 0.022f;
    float wet = 0f;
    for (int i = 0; i < 4; i++) {
      float[] delay = combBuffers[channel][i];
      if (delay == null || delay.length == 0) continue;
      int pos = combPositions[channel][i];
      float value = delay[pos];
      delay[pos] = input + value * feedback;
      combPositions[channel][i] = (pos + 1) % delay.length;
      wet += value;
    }
    wet *= 0.25f;
    for (int i = 0; i < 2; i++) {
      float[] delay = allpassBuffers[channel][i];
      if (delay == null || delay.length == 0) continue;
      int pos = allpassPositions[channel][i];
      float delayed = delay[pos];
      float output = -wet + delayed;
      delay[pos] = wet + delayed * 0.5f;
      allpassPositions[channel][i] = (pos + 1) % delay.length;
      wet = output;
    }
    return input * (1f - wetMix * 0.5f) + wet * wetMix;
  }
}
