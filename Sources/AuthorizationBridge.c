// SPDX-License-Identifier: GPL-2.0-or-later
#include "AuthorizationBridge.h"
#include <Security/Authorization.h>
#include <Security/AuthorizationTags.h>
#include <sys/stat.h>
#include <poll.h>
#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <stdio.h>
#include <time.h>

static const char *helper = "/Library/PrivilegedHelperTools/io.github.delitants.SiliconSMART";

static int trusted_path(const char *value) {
    char path[4096];
    if (strlen(value) >= sizeof(path)) return 0;
    strcpy(path, value);
    while (strcmp(path, "/")) {
        struct stat info;
        if (lstat(path, &info) || S_ISLNK(info.st_mode) || info.st_uid != 0 || (info.st_mode & 0022)) return 0;
        char *slash = strrchr(path, '/');
        if (!slash) return 0;
        if (slash == path) path[1] = 0; else *slash = 0;
    }
    return 1;
}

static int request_valid(const char *action, const char *disk, const char *token, const char *mode) {
    if (!action || !disk || !token || !mode) return 0;
    if (strcmp(action,"read") && strcmp(action,"short") && strcmp(action,"long") && strcmp(action,"abort")) return 0;
    if (strncmp(disk,"disk",4) || !disk[4]) return 0;
    for (const char *p=disk+4; *p; ++p) if (*p<'0' || *p>'9') return 0;
    if (strlen(token)!=64 || strspn(token,"0123456789abcdefABCDEF")!=64) return 0;
    const char *modes[]={"auto","sat","sat,12","sat,16","sntrealtek","sntjmicron","sntasmedia","usbjmicron","usbprolific","usbsunplus"};
    for (unsigned i=0;i<sizeof(modes)/sizeof(*modes);++i) if (!strcmp(mode,modes[i])) return 1;
    return 0;
}

char *silicon_authorized_request(const char *action, const char *disk, const char *identity,
                                const char *mode, int32_t *status) {
    if (!status) return NULL;
    *status=EINVAL;
    if (!request_valid(action,disk,identity,mode)) return NULL;
    *status=EPERM;
    if (!trusted_path(helper) ||
        !trusted_path("/Library/Application Support/SiliconSMART/smartctl") ||
        !trusted_path("/Library/Application Support/SiliconSMART/libusb-1.0.0.dylib")) return NULL;
    AuthorizationRef authorization=NULL;
    OSStatus result=AuthorizationCreate(NULL,kAuthorizationEmptyEnvironment,kAuthorizationFlagDefaults,&authorization);
    if (result) { *status=result; return NULL; }
    AuthorizationItem item={kAuthorizationRightExecute,strlen(helper),(void *)helper,0};
    AuthorizationRights rights={1,&item};
    result=AuthorizationCopyRights(authorization,&rights,kAuthorizationEmptyEnvironment,
        kAuthorizationFlagInteractionAllowed|kAuthorizationFlagExtendRights|kAuthorizationFlagPreAuthorize,NULL);
    if (result) { AuthorizationFree(authorization,0); *status=result; return NULL; }
    char *arguments[]={(char *)action,(char *)disk,(char *)identity,(char *)mode,NULL};
    FILE *channel=NULL;
    // Compatibility for this unsigned preview: execute one fixed, root-owned
    // helper directly from the consenting GUI, without an AppleScript broker.
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    result=AuthorizationExecuteWithPrivileges(authorization,helper,0,arguments,&channel);
#pragma clang diagnostic pop
    if (result || !channel) {
        AuthorizationFree(authorization,0); *status=result ? result : EIO; return NULL;
    }
    size_t used=0,capacity=16384;
    char *bytes=malloc(capacity);
    if (!bytes) { fclose(channel); AuthorizationFree(authorization,0); *status=ENOMEM; return NULL; }
    time_t deadline=time(NULL)+180;
    int descriptor=fileno(channel);
    int failure=0;
    for (;;) {
        int remaining=(int)(deadline-time(NULL));
        if (remaining<=0) { failure=ETIMEDOUT; break; }
        struct pollfd watch={descriptor,POLLIN|POLLHUP,0};
        int ready=poll(&watch,1,remaining*1000);
        if (ready<0 && errno==EINTR) continue;
        if (ready<=0) { failure=ready==0 ? ETIMEDOUT : errno; break; }
        char chunk[8192];
        ssize_t count=read(descriptor,chunk,sizeof(chunk));
        if (count<0 && errno==EINTR) continue;
        if (count<0) { failure=errno; break; }
        if (!count) break;
        if (used+(size_t)count+1>8*1024*1024) { failure=EFBIG; break; }
        if (used+(size_t)count+1>capacity) {
            capacity=(used+(size_t)count+1)*2;
            char *larger=realloc(bytes,capacity);
            if (!larger) { failure=ENOMEM; break; }
            bytes=larger;
        }
        memcpy(bytes+used,chunk,(size_t)count); used+=(size_t)count;
    }
    fclose(channel);
    AuthorizationFree(authorization,0);
    if (failure) { free(bytes); *status=failure; return NULL; }
    bytes[used]=0; *status=0; return bytes;
}
