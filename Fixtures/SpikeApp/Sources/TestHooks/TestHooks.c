#include "TestHooks.h"

extern void *swift_task_enqueueGlobal_hook;
extern void *swift_task_enqueueMainExecutor_hook;

static void *queue[1024];
static unsigned head, tail;

__attribute__((swiftcall)) static void enqueue(void *job, void *original) {
    (void)original;
    queue[tail++ % 1024] = job;
}

void ws_test_install_hooks(void) {
    swift_task_enqueueGlobal_hook = (void *)enqueue;
    swift_task_enqueueMainExecutor_hook = (void *)enqueue;
}

void *ws_test_next_job(void) { return head == tail ? 0 : queue[head++ % 1024]; }
