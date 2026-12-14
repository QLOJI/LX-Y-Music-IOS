#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

// 音频可视化共享频谱数据：Swift 音频 Tap 写入，原生可视化 View 读取。
void LXAudioVisualizerSetEnabled(int enabled);
int LXAudioVisualizerIsEnabled(void);
void LXAudioVisualizerPublish(const float * _Nullable values, int count);
int LXAudioVisualizerCopy(float * _Nullable outValues, int maxCount);

#ifdef __cplusplus
}
#endif

NS_ASSUME_NONNULL_BEGIN

@interface LXSharedIRConvolutionBridge : NSObject

- (instancetype)initWithIRChannelData:(NSArray<NSData *> *)irChannelData
                     inputChannels:(NSUInteger)inputChannels
                    outputChannels:(NSUInteger)outputChannels
                         blockSize:(NSUInteger)blockSize
                           dryGain:(float)dryGain
                           wetGain:(float)wetGain NS_DESIGNATED_INITIALIZER;

- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;

- (BOOL)isReady;
- (void)updateDryGain:(float)dryGain wetGain:(float)wetGain;
- (void)processStereoChannel0:(float * _Nonnull)channel0
                     channel1:(float * _Nullable)channel1
                   frameCount:(NSUInteger)frameCount
               activeChannels:(NSUInteger)activeChannels;

@end

NS_ASSUME_NONNULL_END
