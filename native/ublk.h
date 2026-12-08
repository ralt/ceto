/* SPDX-License-Identifier: GPL-3.0-only */
#ifndef CETO_UBLK_H
#define CETO_UBLK_H
#include <stdint.h>
struct ceto_ublk;
struct ceto_ublk_request {
    uint64_t offset;
    uint32_t length, op, tag, flags;
    void *buffer;
};
unsigned ceto_ublk_abi(void);
int ceto_ublk_delete_dead(int id, int expected_pid, uint64_t cookie);
struct ceto_ublk *ceto_ublk_create(int id, uint64_t bytes, unsigned sector,
                                unsigned depth, unsigned max_io, uint64_t cookie, int *error);
int ceto_ublk_start(struct ceto_ublk *s);
int ceto_ublk_next(struct ceto_ublk *s, unsigned op, struct ceto_ublk_request *out);
int ceto_ublk_complete(struct ceto_ublk *s, unsigned tag, int result);
int ceto_ublk_begin_stop(struct ceto_ublk *s);
int ceto_ublk_stop(struct ceto_ublk *s);
int ceto_ublk_destroy(struct ceto_ublk *s);
int ceto_ublk_id(struct ceto_ublk *s);
#endif
