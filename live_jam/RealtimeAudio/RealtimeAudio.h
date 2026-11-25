#import <AVFoundation/AVFoundation.h>

#import <objc/runtime.h>

NS_ASSUME_NONNULL_BEGIN
static inline const AudioBuffer *LJBuffers(const AudioBufferList *list) { return list->mBuffers; }

extern OSStatus LJRenderDrums(void *, const AudioTimeStamp *, AVAudioFrameCount, AudioBufferList *);

// Each node retains its owner. The render blocks capture just its unretained address.
static inline AVAudioSourceNode *LJDrumSource(AVAudioFormat *format, id owner) {
    void *context = (__bridge void *)owner;
    AVAudioSourceNode *node = [[AVAudioSourceNode alloc] initWithFormat:format renderBlock:
        ^OSStatus(BOOL *silent, const AudioTimeStamp *ts, AVAudioFrameCount frames, AudioBufferList *buffers) {
            return LJRenderDrums(context, ts, frames, buffers);
        }];
    static const char ownerKey = 0;
    objc_setAssociatedObject(node, &ownerKey, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return node;
}

extern OSStatus LJCaptureMic(void *, const AudioTimeStamp *, AVAudioFrameCount, const AudioBufferList *);

static inline AVAudioSinkNode *LJMicSink(id owner) {
    void *context = (__bridge void *)owner;
    AVAudioSinkNode *node = [[AVAudioSinkNode alloc] initWithReceiverBlock:
        ^OSStatus(const AudioTimeStamp *ts, AVAudioFrameCount frames, const AudioBufferList *buffers) {
            return LJCaptureMic(context, ts, frames, buffers);
        }];
    static const char ownerKey = 0;
    objc_setAssociatedObject(node, &ownerKey, owner, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return node;
}

// Only for graph setup and teardown. Swift cannot catch AVAudioEngine exceptions.
static NSString *const LJObjCExceptionDomain = @"LiveJam.ObjCException";
static NSString *const LJObjCExceptionNameKey = @"LJExceptionName";

static inline BOOL LJTryObjC(void (NS_NOESCAPE ^block)(void), NSError *_Nullable *_Nullable outError) {
    @try {
        block();
        return YES;
    } @catch (NSException *exception) {
        if (outError) {
            NSString *reason = exception.reason ?: exception.name;
            *outError = [NSError errorWithDomain:LJObjCExceptionDomain code:20 userInfo:@{
                NSLocalizedDescriptionKey: reason,
                LJObjCExceptionNameKey: exception.name,
            }];
        }
        return NO;
    } @catch (id thrown) {
        if (outError) {
            *outError = [NSError errorWithDomain:LJObjCExceptionDomain code:21 userInfo:@{
                NSLocalizedDescriptionKey: @"An Objective-C object was thrown.",
            }];
        }
        return NO;
    }
}
NS_ASSUME_NONNULL_END
