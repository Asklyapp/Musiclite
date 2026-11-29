#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN
/// Calls `resolver.<function>(argument)` in the embedded Python and returns its JSON string.
/// Never returns an error any other way: failures come back as {"ok": false, "error": "..."}.
/// Blocks; call it from one dedicated thread (see PythonResolver.swift).
NSString *PyBridgeCall(NSString *function, NSString *argument);
NS_ASSUME_NONNULL_END
