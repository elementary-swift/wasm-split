#pragma once
/// Routes the global and main executors' jobs into a queue that `ws_test_next_job` drains.
void ws_test_install_hooks(void);
void *_Nullable ws_test_next_job(void);

/// Fixture data main reaches without a relocation to it (see TestHooks.c).
int ws_registry_sum(void);
int ws_registry_split_value(void);
int ws_pair_next(void);
int ws_pair_hi_value(void);
int ws_exported_table_value(int i);
