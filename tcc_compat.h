// tcc_compat.h
#pragma once
#include <libtcc.h>

/* Returns 0 on success, -1 on error.  Works with both libtcc ABIs. */
static inline int tcc_relocate_compat(TCCState *s) {
#ifdef TCC_RELOCATE_AUTO
  /* two-arg API */
  return tcc_relocate(s, (void*)TCC_RELOCATE_AUTO);
#else
  /* one-arg API (upstream mob since 2024-02-07) */
  return tcc_relocate(s);
#endif
}
