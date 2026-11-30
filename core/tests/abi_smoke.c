#include "aer_core.h"
#include <assert.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static char *copy_response(AerBuffer buffer) {
    assert(buffer.data != NULL);
    char *json = malloc(buffer.len + 1);
    assert(json != NULL);
    memcpy(json, buffer.data, buffer.len);
    json[buffer.len] = '\0';
    aer_core_buffer_free(buffer);
    return json;
}

int main(void) {
    char directory[] = "/private/tmp/aer-core-c-XXXXXX";
    assert(mkdtemp(directory) != NULL);
    char path[512];
    assert(snprintf(path, sizeof(path), "%s/browser.sqlite3", directory) > 0);
    void *handle = aer_core_open((const uint8_t *)path, strlen(path));
    assert(handle != NULL);

    const char command[] = "{\"op\":\"snapshot\"}";
    char *json = copy_response(aer_core_call(handle, (const uint8_t *)command, strlen(command)));
    assert(strstr(json, "\"ok\":true") != NULL);
    assert(strstr(json, "\"activeID\":null") != NULL);
    assert(strstr(json, "\"searchEngine\":\"google\"") != NULL);
    free(json);

    json = copy_response(aer_core_call(handle, NULL, 3));
    assert(strstr(json, "\"ok\":false") != NULL);
    assert(strstr(json, "\"data\":null") != NULL);
    free(json);
    aer_core_close(handle);
    assert(unlink(path) == 0);
    assert(rmdir(directory) == 0);
    puts("C ABI smoke test passed");
    return 0;
}
