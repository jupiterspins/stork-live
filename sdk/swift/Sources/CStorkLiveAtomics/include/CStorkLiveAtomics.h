// Acquire/release loads and stores on plain 64-bit integers, for the lock-free ring that carries host audio from the audio thread
// (HostAudio.swift). Swift's own atomics need iOS 18 / macOS 15; these compiler builtins work on every version the package supports.
#ifndef C_STORK_LIVE_ATOMICS_H
#define C_STORK_LIVE_ATOMICS_H
#include <stdint.h>

static inline int64_t stork_atomic_load_acquire(const int64_t *p) { return __atomic_load_n(p, __ATOMIC_ACQUIRE); }
static inline int64_t stork_atomic_load_relaxed(const int64_t *p) { return __atomic_load_n(p, __ATOMIC_RELAXED); }
static inline void stork_atomic_store_release(int64_t *p, int64_t v) { __atomic_store_n(p, v, __ATOMIC_RELEASE); }
static inline void stork_atomic_store_relaxed(int64_t *p, int64_t v) { __atomic_store_n(p, v, __ATOMIC_RELAXED); }
static inline int64_t stork_atomic_fetch_add(int64_t *p, int64_t v) { return __atomic_fetch_add(p, v, __ATOMIC_ACQ_REL); }
static inline void stork_atomic_fence_acquire(void) { __atomic_thread_fence(__ATOMIC_ACQUIRE); }
static inline void stork_atomic_fence_release(void) { __atomic_thread_fence(__ATOMIC_RELEASE); }

#endif
