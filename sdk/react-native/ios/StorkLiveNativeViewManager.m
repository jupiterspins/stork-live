// Declares the Swift view manager (StorkLiveNativeViewManager.swift) to React Native: the view is 'StorkLiveNativeView' in JavaScript.
#import <React/RCTBridgeModule.h>
#import <React/RCTViewManager.h>

@interface RCT_EXTERN_MODULE(StorkLiveNativeViewManager, RCTViewManager)

RCT_EXPORT_VIEW_PROPERTY(avatar, NSString)
RCT_EXPORT_VIEW_PROPERTY(siteKey, NSString)
RCT_EXPORT_VIEW_PROPERTY(onStorkReady, RCTDirectEventBlock)
RCT_EXPORT_VIEW_PROPERTY(onStorkSpeaking, RCTDirectEventBlock)
RCT_EXPORT_VIEW_PROPERTY(onStorkError, RCTDirectEventBlock)

// view commands: UIManager.dispatchViewManagerCommand(tag, 'speakUrl' | 'pushAudio' | 'stop', args)
RCT_EXTERN_METHOD(speakUrl:(nonnull NSNumber *)reactTag url:(NSString *)url)
RCT_EXTERN_METHOD(pushAudio:(nonnull NSNumber *)reactTag base64:(NSString *)base64 sampleRate:(nonnull NSNumber *)sampleRate)
RCT_EXTERN_METHOD(stop:(nonnull NSNumber *)reactTag)

@end
