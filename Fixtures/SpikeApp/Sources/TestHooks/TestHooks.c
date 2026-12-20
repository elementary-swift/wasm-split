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

// Data that main reaches without a relocation to it. Each value is named only by split code (through the
// `*_value` functions), so without the guards it would move out and main would read zeros.

// A registry in a custom section, walked through the linker's __start_/__stop_ symbols.
#define WS_REGISTRY __attribute__((section("ws_registry"), used))
WS_REGISTRY int ws_registry_main = 5;
WS_REGISTRY int ws_registry_split = 1000;  // not const, or the compiler folds it into its readers
extern int __start_ws_registry[], __stop_ws_registry[];

int ws_registry_sum(void) {
    int sum = 0;
    for (const int *p = __start_ws_registry; p < __stop_ws_registry; p++) sum += *p;
    return sum;
}

int ws_registry_split_value(void) { return ws_registry_split; }

// `&ws_pair_lo + 1` as a value is a relocation `ws_pair_lo + 4` that lands in ws_pair_hi (the next global):
// stored in data, and returned from code.
int ws_pair_lo = 11;
int ws_pair_hi = 22;
int *ws_pair_next_pointer = &ws_pair_lo + 1;

__attribute__((noinline)) static int *ws_pair_next_address(void) { return &ws_pair_lo + 1; }

int ws_pair_next(void) { return *ws_pair_next_pointer + 2 * *(volatile int *)ws_pair_next_address(); }

int ws_pair_hi_value(void) { return ws_pair_hi; }

// Exported with `--export=ws_exported_table`: the host reads it through the exported global's address.
const int ws_exported_table[4] = {3, 1, 4, 1};

int ws_exported_table_value(int i) { return ws_exported_table[i & 3]; }
