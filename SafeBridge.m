#import "SafeBridge.h"
id NISafeGet(id obj, NSString *key) {
    @try { return [obj valueForKey:key]; } @catch (NSException *e) { return nil; }
}
void NISafeSet(id obj, NSString *key, id value) {
    @try { [obj setValue:value forKey:key]; } @catch (NSException *e) {}
}
NSArray *NISafeList(id obj, NSString *key) {
    @try {
        NSMutableArray *out = [NSMutableArray array];
        for (id x in (NSArray *)[obj valueForKey:key]) [out addObject:x];
        return out;
    } @catch (NSException *e) { return @[]; }
}
id NISafeCall(id obj, NSString *selector, id arg) {
    @try {
        SEL s = NSSelectorFromString(selector);
        if (![obj respondsToSelector:s]) return nil;
        id (*f)(id, SEL, id) = (id (*)(id, SEL, id))[obj methodForSelector:s];
        return f(obj, s, arg);
    } @catch (NSException *e) { return nil; }
}
