#import <Foundation/Foundation.h>
// Chrome이 켜지거나 꺼지는 순간 Scripting Bridge가 던지는 예외는 Swift가 못 잡아서 앱 전체가 꺼짐.
// 그래서 Chrome에 묻는 호출은 모두 여기(Objective-C)에서 하고, 예외가 나면 nil을 돌려줌
id _Nullable NISafeGet(id _Nonnull obj, NSString * _Nonnull key);
void NISafeSet(id _Nonnull obj, NSString * _Nonnull key, id _Nonnull value);
NSArray * _Nonnull NISafeList(id _Nonnull obj, NSString * _Nonnull key);
id _Nullable NISafeCall(id _Nonnull obj, NSString * _Nonnull selector, id _Nonnull arg);
