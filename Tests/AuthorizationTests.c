#include "../Sources/AuthorizationBridge.h"
#include <errno.h>
#include <stdio.h>
#include <stdlib.h>

int main(void) {
    const char *token="0000000000000000000000000000000000000000000000000000000000000000";
    const char *requests[][4]={
        {"erase","disk4",token,"auto"},
        {"read","disk4s2",token,"auto"},
        {"read","disk4\n",token,"auto"},
        {"read","disk4","short-token","auto"},
        {"read","disk4",token,"../../bin/sh"},
        {NULL,"disk4",token,"auto"}
    };
    for (unsigned i=0;i<sizeof(requests)/sizeof(*requests);++i) {
        int32_t status=0;
        char *result=silicon_authorized_request(requests[i][0],requests[i][1],requests[i][2],requests[i][3],&status);
        if (result || status!=EINVAL) {
            free(result); fprintf(stderr,"Malformed request reached authorization: %u\n",i); return 1;
        }
    }
    puts("Malformed helper requests rejected before authorization");
    return 0;
}
