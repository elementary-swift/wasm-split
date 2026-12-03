#pragma once
/// Routes the global and main executors' jobs into a queue that `ws_test_next_job` drains.
void ws_test_install_hooks(void);
void *_Nullable ws_test_next_job(void);
