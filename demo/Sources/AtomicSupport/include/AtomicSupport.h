#ifndef ATOMIC_SUPPORT_H
#define ATOMIC_SUPPORT_H

#include <stdbool.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct AtomicInt64 *AtomicInt64;

AtomicInt64 atomic_int64_create(int64_t initial_value);
void atomic_int64_destroy(AtomicInt64 value);
int64_t atomic_int64_load(AtomicInt64 value);
void atomic_int64_store(AtomicInt64 value, int64_t new_value);
int64_t atomic_int64_exchange(AtomicInt64 value, int64_t new_value);
int64_t atomic_int64_fetch_add(AtomicInt64 value, int64_t delta);
bool atomic_int64_compare_exchange(AtomicInt64 value, int64_t *expected, int64_t desired);

#ifdef __cplusplus
}
#endif

#endif
