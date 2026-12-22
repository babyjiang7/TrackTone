#include "AtomicSupport.h"

#include <stdatomic.h>
#include <stdlib.h>

struct AtomicInt64 {
    _Atomic int64_t value;
};

AtomicInt64 atomic_int64_create(int64_t initial_value) {
    AtomicInt64 value = malloc(sizeof(*value));
    if (value != NULL) {
        atomic_init(&value->value, initial_value);
    }
    return value;
}

void atomic_int64_destroy(AtomicInt64 value) {
    free(value);
}

int64_t atomic_int64_load(AtomicInt64 value) {
    return atomic_load_explicit(&value->value, memory_order_acquire);
}

void atomic_int64_store(AtomicInt64 value, int64_t new_value) {
    atomic_store_explicit(&value->value, new_value, memory_order_release);
}

int64_t atomic_int64_exchange(AtomicInt64 value, int64_t new_value) {
    return atomic_exchange_explicit(&value->value, new_value, memory_order_acq_rel);
}

int64_t atomic_int64_fetch_add(AtomicInt64 value, int64_t delta) {
    return atomic_fetch_add_explicit(&value->value, delta, memory_order_relaxed);
}

bool atomic_int64_compare_exchange(AtomicInt64 value, int64_t *expected, int64_t desired) {
    return atomic_compare_exchange_weak_explicit(
        &value->value,
        expected,
        desired,
        memory_order_acq_rel,
        memory_order_acquire
    );
}
