import Foundation

/// Test switches (PW_* environment variables): only in builds made with PORTOID_TESTS=1
/// ./build.sh. Release builds ignore them.
enum TestEnv {
    static subscript(_ key: String) -> String? {
#if PORTOID_TESTS
        ProcessInfo.processInfo.environment[key]
#else
        nil
#endif
    }
}
