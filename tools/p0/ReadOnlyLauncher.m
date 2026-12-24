// Standalone app host: embed Python in this process so CoreBluetooth has this
// bundle's declared usage description. No credential is compiled or packaged.
#import <Foundation/Foundation.h>
#include <Python.h>
#include <stdio.h>
#include "LaunchConfig.h"

static void startupResult(NSString *status, NSString *reason) {
    NSDictionary *payload = @{@"schema": @"koe-p0-list-v1", @"status": status,
                               @"reason": reason, @"audio_downloaded": @NO};
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:@RESULT_PATH options:NSDataWritingAtomic error:nil];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600}
                                   ofItemAtPath:@RESULT_PATH error:nil];
}

int main(void) {
    @autoreleasepool {
        freopen("/dev/null", "w", stdout);
        freopen("/dev/null", "w", stderr);
        startupResult(@"LAUNCHER_STARTED", @"");
        NSBundle *bundle = [NSBundle mainBundle];
        if (![[bundle bundleIdentifier] isEqualToString:@BUNDLE_ID] ||
            ![bundle objectForInfoDictionaryKey:@"NSBluetoothAlwaysUsageDescription"]) {
            startupResult(@"BLOCKED", @"APP_USAGE_DESCRIPTION_MISSING");
            return 3;
        }
        PyConfig config;
        PyConfig_InitIsolatedConfig(&config);
        config.site_import = 0;
        config.write_bytecode = 0;
        config.parse_argv = 0;
        PyStatus status = PyConfig_SetBytesString(&config, &config.home, PY_BASE);
        if (!PyStatus_Exception(status))
            status = PyConfig_SetBytesString(&config, &config.program_name, PY_PROGRAM);
        if (!PyStatus_Exception(status)) status = Py_InitializeFromConfig(&config);
        PyConfig_Clear(&config);
        if (PyStatus_Exception(status)) {
            startupResult(@"BLOCKED", @"PYTHON_EMBED_INITIALIZATION_FAILED");
            return 3;
        }
        int code = PyRun_SimpleString(PY_BOOTSTRAP);
        if (code != 0) startupResult(@"BLOCKED", @"PYTHON_BOOTSTRAP_FAILED");
        // The Python module writes its own fully redacted terminal status.
        // Avoid Python finalization racing CoreBluetooth callbacks at shutdown.
        return code == 0 ? 0 : 3;
    }
}
