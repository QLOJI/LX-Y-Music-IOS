#import "LXSharedIRConvolutionBridge.h"
#import <UIKit/UIKit.h>
#include "LXSharedIRConvolutionKernel.hpp"

#include <algorithm>
#include <atomic>
#include <dispatch/dispatch.h>
#include <mutex>

static std::mutex gLXAudioVisualizerMutex;
static float gLXAudioVisualizerSpectrum[128] = {0};
static std::atomic<int> gLXAudioVisualizerEnabled{0};
// 【第 263 轮】后台/非活跃不做 FFT：可视化 View 的 active 只看 isPlay，退后台不会翻假；
// 这里用前后台通知维护一个无锁标记，IsEnabled 同时受它门控（音频 Tap 与原生流式路径都吃这道门）。
static std::atomic<int> gLXAudioVisualizerAppActive{1};

extern "C" void LXAudioVisualizerSetEnabled(int enabled) {
  int next = enabled ? 1 : 0;
  int previous = gLXAudioVisualizerEnabled.exchange(next);
  if (previous == next) return;
  if (next == 0) {
    std::lock_guard<std::mutex> lock(gLXAudioVisualizerMutex);
    for (int i = 0; i < 128; i++) gLXAudioVisualizerSpectrum[i] = 0.0f;
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    [[NSNotificationCenter defaultCenter] postNotificationName:@"LXAudioVisualizerEnabledChanged" object:nil];
  });
}

extern "C" int LXAudioVisualizerIsEnabled(void) {
  if (gLXAudioVisualizerAppActive.load() == 0) return 0;
  return gLXAudioVisualizerEnabled.load();
}

extern "C" void LXAudioVisualizerPublish(const float *values, int count) {
  if (values == nullptr || count <= 0) return;
  std::lock_guard<std::mutex> lock(gLXAudioVisualizerMutex);
  int length = std::min(count, 128);
  for (int i = 0; i < 128; i++) {
    gLXAudioVisualizerSpectrum[i] = i < length ? values[i] : 0.0f;
  }
}

extern "C" int LXAudioVisualizerCopy(float *outValues, int maxCount) {
  if (outValues == nullptr || maxCount <= 0) return 0;
  std::lock_guard<std::mutex> lock(gLXAudioVisualizerMutex);
  int length = std::min(maxCount, 128);
  for (int i = 0; i < length; i++) {
    outValues[i] = gLXAudioVisualizerSpectrum[i];
  }
  return length;
}



@implementation LXSharedIRConvolutionBridge {
  std::unique_ptr<LXSharedDSP::IRConvolutionKernel> _kernel;
}

+ (void)load {
  NSNotificationCenter *center = [NSNotificationCenter defaultCenter];
  [center addObserverForName:UIApplicationDidBecomeActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
    gLXAudioVisualizerAppActive.store(1);
  }];
  [center addObserverForName:UIApplicationWillResignActiveNotification object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification * _Nonnull note) {
    gLXAudioVisualizerAppActive.store(0);
  }];
}

- (instancetype)initWithIRChannelData:(NSArray<NSData *> *)irChannelData
                     inputChannels:(NSUInteger)inputChannels
                    outputChannels:(NSUInteger)outputChannels
                         blockSize:(NSUInteger)blockSize
                           dryGain:(float)dryGain
                           wetGain:(float)wetGain {
  self = [super init];
  if (self == nil) return nil;

  std::vector<std::vector<float>> channels;
  channels.reserve(irChannelData.count);
  for (NSData *channelData in irChannelData) {
    NSUInteger sampleCount = channelData.length / sizeof(float);
    const float *samples = (const float *)channelData.bytes;
    if (samples == nullptr || sampleCount == 0) {
      channels.emplace_back();
      continue;
    }
    channels.emplace_back(samples, samples + sampleCount);
  }

  _kernel = std::make_unique<LXSharedDSP::IRConvolutionKernel>(channels, inputChannels, outputChannels, dryGain, wetGain, blockSize);
  return self;
}

- (BOOL)isReady {
  return _kernel != nullptr && _kernel->isReady();
}

- (void)updateDryGain:(float)dryGain wetGain:(float)wetGain {
  if (_kernel == nullptr) return;
  _kernel->updateGains(dryGain, wetGain);
}

- (void)processStereoChannel0:(float * _Nonnull)channel0
                     channel1:(float * _Nullable)channel1
                   frameCount:(NSUInteger)frameCount
               activeChannels:(NSUInteger)activeChannels {
  if (_kernel == nullptr || channel0 == nullptr || activeChannels == 0) return;
  float *channels[2] = { channel0, channel1 };
  _kernel->processPCMChannels(channels, frameCount, activeChannels);
}

@end
