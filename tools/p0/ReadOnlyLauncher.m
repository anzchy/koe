// Shared native host. No BLE API calls or credentials in this launcher.
#import <Foundation/Foundation.h>
#include <Python.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <sys/stat.h>
#include <unistd.h>
#include "LaunchConfig.h"

static BOOL archivePriorResult(NSString **preservedPath) {
    if (preservedPath) *preservedPath = nil;
    NSString *path = @RESULT_PATH;
    struct stat info;
    if (lstat(path.fileSystemRepresentation, &info) != 0) return errno == ENOENT;
    if (!S_ISREG(info.st_mode) || info.st_uid != getuid() || (info.st_mode & 0077)) return NO;
    NSString *history = [[path stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"history"];
    if (mkdir(history.fileSystemRepresentation, 0700) != 0 && errno != EEXIST) return NO;
    if (lstat(history.fileSystemRepresentation, &info) != 0 || !S_ISDIR(info.st_mode) ||
        info.st_uid != getuid() || (info.st_mode & 0077)) return NO;
    NSString *name = [NSString stringWithFormat:@"native-prior-%@.json", NSUUID.UUID.UUIDString];
    NSString *copy = [history stringByAppendingPathComponent:name];
    // A separate inode is required: Python or another writer may truncate the
    // result in place. An original-to-history hard link is not an archive.
    NSString *temporary = [copy stringByAppendingString:@".part"];
    int input = open(path.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW);
    if (input < 0) return NO;
    struct stat opened;
    if (fstat(input, &opened) != 0 || !S_ISREG(opened.st_mode) ||
        opened.st_uid != getuid() || (opened.st_mode & 0077)) { close(input); return NO; }
    int output = open(temporary.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0600);
    if (output < 0) { close(input); return NO; }
    BOOL okay = YES;
    char buffer[8192];
    while (okay) {
        ssize_t count = read(input, buffer, sizeof(buffer));
        if (count < 0 && errno == EINTR) continue;
        if (count < 0) { okay = NO; break; }
        if (count == 0) break;
        ssize_t offset = 0;
        while (offset < count) {
            ssize_t written = write(output, buffer + offset, (size_t)(count - offset));
            if (written < 0 && errno == EINTR) continue;
            if (written <= 0) { okay = NO; break; }
            offset += written;
        }
    }
    if (okay && fsync(output) != 0) okay = NO;
    close(input);
    if (close(output) != 0) okay = NO;
    // Publish the completed copy without replacing an existing archive. This
    // link points to the new copy, never to the original result's inode.
    if (okay && link(temporary.fileSystemRepresentation, copy.fileSystemRepresentation) != 0) okay = NO;
    unlink(temporary.fileSystemRepresentation);
    if (!okay) return NO;
    int descriptor = open(history.fileSystemRepresentation, O_RDONLY);
    if (descriptor < 0) return NO;
    int synced = fsync(descriptor);
    close(descriptor);
    if (synced == 0 && preservedPath) *preservedPath = copy;
    return synced == 0;
}

static void failureResult(NSString *reason, BOOL pythonStarted) {
    NSString *preserved = nil;
    NSString *destination = @RESULT_PATH;
    BOOL archived = !pythonStarted || archivePriorResult(&preserved);
    NSMutableDictionary *payload = [@{@"schema": @RESULT_SCHEMA, @"status": @"BLOCKED",
        @"reason": reason, @"audio_downloaded": pythonStarted ? (id)NSNull.null : (id)@NO} mutableCopy];
    if (pythonStarted) {
        // Python may already have saved a copy, or may not have written any
        // result. Preserve opaque evidence without claiming either outcome.
        payload[@"preserved_result_scope"] = @"unverified_pre_failure_result";
        if (preserved) payload[@"preserved_result"] = preserved;
        if (!archived) {
            // Never overwrite possible current-copy evidence when archiving
            // fails. Report the launcher failure separately and exit nonzero.
            NSString *name = [NSString stringWithFormat:@"launcher-error-%@.json", NSUUID.UUID.UUIDString];
            destination = [[destination stringByDeletingLastPathComponent] stringByAppendingPathComponent:name];
            payload[@"archive_failed"] = @YES;
            payload[@"result_preserved_in_place"] = @YES;
        }
    }
    NSData *data = [NSJSONSerialization dataWithJSONObject:payload options:NSJSONWritingPrettyPrinted error:nil];
    [data writeToFile:destination options:NSDataWritingAtomic error:nil];
    [[NSFileManager defaultManager] setAttributes:@{NSFilePosixPermissions: @0600}
                                   ofItemAtPath:destination error:nil];
}

int main(void) {
    @autoreleasepool {
        umask(0077);
        freopen("/dev/null", "w", stdout);
        freopen("/dev/null", "w", stderr);
        // Preserve even interrupted/unknown previous results before any state
        // write or initialization failure. Archive failure leaves the old file.
        if (!archivePriorResult(NULL)) return 3;
        NSBundle *bundle = [NSBundle mainBundle];
        if (![[bundle bundleIdentifier] isEqualToString:@BUNDLE_ID] ||
            ![bundle objectForInfoDictionaryKey:@"NSBluetoothAlwaysUsageDescription"]) {
            failureResult(@"APP_USAGE_DESCRIPTION_MISSING", NO);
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
            failureResult(@"PYTHON_EMBED_INITIALIZATION_FAILED", NO);
            return 3;
        }
        int code = PyRun_SimpleString(PY_BOOTSTRAP);
        if (code != 0) {
            failureResult(@"PYTHON_BOOTSTRAP_FAILED", YES);
            return 3;
        }
        PyObject *mainModule = PyImport_AddModule("__main__");
        PyObject *value = mainModule ? PyDict_GetItemString(PyModule_GetDict(mainModule), "_koe_exit_code") : NULL;
        if (!value || !PyLong_Check(value) || PyBool_Check(value)) {
            failureResult(@"PYTHON_BUSINESS_RETURN_INVALID", YES);
            return 3;
        }
        long businessCode = PyLong_AsLong(value);
        if (PyErr_Occurred() || businessCode < 0 || businessCode > 255) {
            PyErr_Clear();
            failureResult(@"PYTHON_BUSINESS_RETURN_INVALID", YES);
            return 3;
        }
        // No interpreter finalization: avoid racing callback teardown at exit.
        return (int)businessCode;
    }
}
