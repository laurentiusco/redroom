// Release entry point used by build.sh when linking Blood staticlib + clang LTO.
#include "Unity.m"

extern uint8_t redroom_run(uint64_t handle);

int main(void) {
    uint64_t h = redroom_new_viewer();
    if (!h) return 1;
    uint8_t rc = redroom_run(h);
    redroom_drop_viewer(h);
    return rc;
}
