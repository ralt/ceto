/* SPDX-License-Identifier: GPL-3.0-only
 * Kernel layouts/rings belong to libublksrv. This bridge owns only bounded
 * active request slots. No payload backlog and no callbacks into Lisp.
 */
#define _GNU_SOURCE
#include "ublk.h"
#include <ublksrv.h>
#include <pthread.h>
#include <errno.h>
#include <stddef.h>
#include <stdlib.h>
#include <string.h>
#include <sys/resource.h>
#include <unistd.h>
#include <signal.h>
#include <fcntl.h>
#include <stdio.h>

_Static_assert(sizeof(struct ceto_ublk_request) == 32, "FFI request ABI");
enum { FREE, WAITING, RUNNING, DONE };
struct slot { struct ceto_ublk_request request; uint64_t order; int state, result; };
struct ceto_ublk {
    struct ublksrv_ctrl_dev *ctrl;
    const struct ublksrv_dev *dev;
    const struct ublksrv_queue *queue;
    pthread_t owner;
    pthread_mutex_t lock;
    pthread_cond_t changed;
    struct slot *slots;
    uint64_t bytes, order;
    unsigned sector, depth, max_io, active;
    int id, ready, closing, io_dead, added, thread_created, stopped;
};
unsigned ceto_ublk_abi(void) { return 3; }
int ceto_ublk_id(struct ceto_ublk *s) { return s->id; }
static int init_target(struct ublksrv_dev *dev, int type, int argc, char **argv)
{
    (void)type; (void)argc; (void)argv;
    struct ceto_ublk *s = ublksrv_ctrl_get_priv_data(ublksrv_get_ctrl_dev(dev));
    dev->tgt.dev_size = s->bytes;
    dev->tgt.tgt_ring_depth = s->depth;
    dev->tgt.nr_fds = 0;
    return 0;
}
static void *allocate_buffer(const struct ublksrv_queue *q, int tag, int size)
{
    (void)q; (void)tag;
    void *p = NULL;
    return posix_memalign(&p, 4096, size) ? NULL : p;
}
static void free_buffer(const struct ublksrv_queue *q, void *p, int tag)
{ (void)q; (void)tag; free(p); }
static int receive_io(const struct ublksrv_queue *q, const struct ublk_io_data *io)
{
    struct ceto_ublk *s = q->private_data;
    const struct ublksrv_io_desc *d = io->iod;
    unsigned op = d->op_flags & 0xff;
    int error = 0;
    if (io->tag < 0 || (unsigned)io->tag >= s->depth) return -EINVAL;
    if (op > UBLK_IO_OP_FLUSH || (d->op_flags & UBLK_IO_F_FUA)) error = -EOPNOTSUPP;
    if (op != UBLK_IO_OP_FLUSH &&
        (!d->nr_sectors || d->nr_sectors > s->max_io/512 ||
         d->start_sector > s->bytes/512 || d->nr_sectors > s->bytes/512-d->start_sector ||
         (d->start_sector % (s->sector/512)) || (d->nr_sectors % (s->sector/512)))) error = -EINVAL;
    pthread_mutex_lock(&s->lock);
    if (s->closing) error = -EIO;
    if (!error) {
        struct slot *slot = &s->slots[io->tag];
        if (slot->state != FREE) error = -EIO;
        else {
            slot->request = (struct ceto_ublk_request) {
                .offset = d->start_sector << 9,
                .length = op == UBLK_IO_OP_FLUSH ? 0 : d->nr_sectors << 9,
                .op = op, .tag = io->tag, .flags = d->op_flags,
                .buffer = (void *)(uintptr_t)d->addr
            };
            slot->order = ++s->order;
            slot->state = WAITING;
            pthread_cond_broadcast(&s->changed);
        }
    }
    pthread_mutex_unlock(&s->lock);
    if (error) ublksrv_complete_io(q, io->tag, error);
    return 0;
}
static void completion_event(const struct ublksrv_queue *q)
{
    struct ceto_ublk *s = q->private_data;
    pthread_mutex_lock(&s->lock);
    for (unsigned i=0; i<s->depth; i++) {
        struct slot *slot = &s->slots[i];
        if (s->closing && slot->state == WAITING) { slot->state = DONE; slot->result = -EIO; }
        if (slot->state == DONE) {
            ublksrv_complete_io(q, i, slot->result);
            slot->state = FREE;
        }
    }
    ublksrv_queue_handled_event(q);
    pthread_mutex_unlock(&s->lock);
}
static const struct ublksrv_tgt_type target = {
    .name = "ceto", .init_tgt = init_target, .handle_io_async = receive_io,
    .handle_event = completion_event, .alloc_io_buf = allocate_buffer,
    .free_io_buf = free_buffer,
};
static void *queue_owner(void *arg)
{
    struct ceto_ublk *s = arg;
    int priority = getpriority(PRIO_PROCESS, getpid());
    const struct ublksrv_queue *q = ublksrv_queue_init(s->dev, 0, s);
    /* The library adjusts process priority; do not silently change the Lisp
     * daemon or make the frontend comparison use a different CPU priority. */
    setpriority(PRIO_PROCESS, getpid(), priority);
    pthread_mutex_lock(&s->lock);
    s->queue = q; s->ready = q ? 1 : -EIO;
    pthread_cond_broadcast(&s->changed);
    pthread_mutex_unlock(&s->lock);
    if (q) while (ublksrv_process_io(q) >= 0) {}
    pthread_mutex_lock(&s->lock);
    s->closing = 1; s->io_dead = 1;
    pthread_cond_broadcast(&s->changed);
    /* Kernel cancellation must not free a buffer still used by a Lisp worker. */
    while (s->active) pthread_cond_wait(&s->changed, &s->lock);
    s->queue = NULL;
    pthread_mutex_unlock(&s->lock);
    if (q) ublksrv_queue_deinit(q);
    return NULL;
}
struct ceto_ublk *ceto_ublk_create(int id, uint64_t bytes, unsigned sector,
                                unsigned depth, unsigned max_io, uint64_t cookie, int *error)
{
    *error = -EINVAL;
    if (!cookie || (cookie >> 48) || id < -1 || !bytes || sector < 512 || sector > 65536 || (sector & (sector-1)) ||
        bytes % sector || depth < 4 || depth > 64 || max_io < sector ||
        max_io > 1048576 || max_io % sector) return NULL;
    struct ceto_ublk *s = calloc(1, sizeof(*s));
    if (!s) { *error = -ENOMEM; return NULL; }
    s->slots = calloc(depth, sizeof(*s->slots));
    if (!s->slots) { free(s); *error = -ENOMEM; return NULL; }
    pthread_mutex_init(&s->lock, NULL); pthread_cond_init(&s->changed, NULL);
    s->bytes = bytes; s->sector = sector; s->depth = depth; s->max_io = max_io;
    struct ublksrv_dev_data data = {
        .dev_id = id, .max_io_buf_bytes = max_io, .nr_hw_queues = 1,
        .queue_depth = depth, .tgt_type = "ceto", .tgt_ops = &target,
        .ublksrv_flags = UBLKSRV_F_NEED_EVENTFD | (cookie << 16),
    };
    s->ctrl = ublksrv_ctrl_init(&data);
    if (!s->ctrl) { *error = -ENODEV; goto fail; }
    ublksrv_ctrl_set_priv_data(s->ctrl, s);
    *error = ublksrv_ctrl_add_dev(s->ctrl);
    if (*error < 0) goto fail;
    s->added = 1;
    s->id = ublksrv_ctrl_get_dev_info(s->ctrl)->dev_id;
    s->dev = ublksrv_dev_init(s->ctrl);
    if (!s->dev) { *error = -EIO; goto fail; }
    *error = -pthread_create(&s->owner, NULL, queue_owner, s);
    if (*error) goto fail;
    s->thread_created = 1;
    pthread_mutex_lock(&s->lock);
    while (!s->ready) pthread_cond_wait(&s->changed, &s->lock);
    *error = s->ready < 0 ? s->ready : 0;
    pthread_mutex_unlock(&s->lock);
    if (*error) goto fail;
    return s;
fail:
    ceto_ublk_stop(s); ceto_ublk_destroy(s); return NULL;
}
int ceto_ublk_start(struct ceto_ublk *s)
{
    unsigned shift = 0; for (unsigned n=s->sector; n>1; n>>=1) shift++;
    struct ublk_params p = {
        .types = UBLK_PARAM_TYPE_BASIC,
        .basic = { .attrs = UBLK_ATTR_VOLATILE_CACHE,
            .logical_bs_shift = shift, .physical_bs_shift = shift,
            .io_opt_shift = shift, .io_min_shift = shift,
            .max_sectors = s->max_io >> 9, .dev_sectors = s->bytes >> 9 },
    };
    int ret = ublksrv_ctrl_set_params(s->ctrl, &p);
    return ret < 0 ? ret : ublksrv_ctrl_start_dev(s->ctrl, getpid());
}
int ceto_ublk_next(struct ceto_ublk *s, unsigned op, struct ceto_ublk_request *out)
{
    if (op > UBLK_IO_OP_FLUSH || !out) return -EINVAL;
    pthread_mutex_lock(&s->lock);
    for (;;) {
        if (s->closing) { pthread_mutex_unlock(&s->lock); return 0; }
        struct slot *chosen = NULL;
        for (unsigned i=0; i<s->depth; i++) {
            struct slot *slot = &s->slots[i];
            if (slot->state == WAITING && slot->request.op == op &&
                (!chosen || slot->order < chosen->order)) chosen = slot;
        }
        if (chosen) {
            *out = chosen->request; chosen->state = RUNNING; s->active++;
            pthread_mutex_unlock(&s->lock); return 1;
        }
        pthread_cond_wait(&s->changed, &s->lock);
    }
}
int ceto_ublk_complete(struct ceto_ublk *s, unsigned tag, int result)
{
    pthread_mutex_lock(&s->lock);
    if (tag >= s->depth || s->slots[tag].state != RUNNING) {
        pthread_mutex_unlock(&s->lock); return -EINVAL;
    }
    struct slot *slot = &s->slots[tag];
    /* Never report a partially filled successful READ or short write. */
    if (result >= 0 && (unsigned)result != slot->request.length) result = -EIO;
    slot->result = s->closing ? -EIO : result; slot->state = DONE; s->active--;
    if (s->queue && !s->io_dead) ublksrv_queue_send_event(s->queue);
    pthread_cond_broadcast(&s->changed);
    pthread_mutex_unlock(&s->lock);
    return 0;
}
int ceto_ublk_begin_stop(struct ceto_ublk *s)
{
    pthread_mutex_lock(&s->lock);
    s->closing = 1;
    pthread_cond_broadcast(&s->changed);
    if (s->queue && !s->io_dead) ublksrv_queue_send_event(s->queue);
    pthread_mutex_unlock(&s->lock);
    return 0;
}
int ceto_ublk_stop(struct ceto_ublk *s)
{
    ceto_ublk_begin_stop(s);
    pthread_mutex_lock(&s->lock);
    int active = s->active;
    pthread_mutex_unlock(&s->lock);
    if (active) return -EBUSY;
    if (s->added && !s->stopped) {
        int ret = ublksrv_ctrl_stop_dev(s->ctrl);
        if (ret >= 0) s->stopped = 1;
        return ret;
    }
    return 0;
}
int ceto_ublk_destroy(struct ceto_ublk *s)
{
    pthread_mutex_lock(&s->lock);
    int busy = s->active || (s->added && !s->stopped);
    pthread_mutex_unlock(&s->lock);
    if (busy) return -EBUSY;
    if (s->thread_created) { pthread_join(s->owner, NULL); s->thread_created = 0; }
    /* Keep our exclusive char-device reference through deletion, pinning this
     * ID/object. A consumer may still hold the dead block device open: async
     * deletion avoids waiting on that consumer while preserving kernel refs. */
    if (s->added) {
        int ret = ublksrv_ctrl_del_dev_async(s->ctrl);
        if (ret < 0) return ret; /* retain the context for an explicit retry */
        s->added = 0;
    }
    if (s->dev) ublksrv_dev_deinit(s->dev);
    if (s->ctrl) ublksrv_ctrl_deinit(s->ctrl);
    pthread_cond_destroy(&s->changed); pthread_mutex_destroy(&s->lock);
    free(s->slots); free(s);
    return 0;
}

/* Explicit administration only: never stop or delete a live/foreign device. */
int ceto_ublk_delete_dead(int id, int expected_pid, uint64_t cookie)
{
    if (id < 0 || expected_pid <= 0 || !cookie || (cookie >> 48)) return -EINVAL;
    if (!kill(expected_pid, 0) || errno != ESRCH) return -EBUSY;
    char path[64]; snprintf(path, sizeof(path), "/dev/ublkc%d", id);
    /* Pin the original object/ID against reuse and exclude a live exporter.
     * DEL_DEV_ASYNC avoids waiting on our own char-device reference. */
    int fd = open(path, O_RDWR | O_NONBLOCK | O_CLOEXEC);
    if (fd < 0) return -errno;
    struct ublksrv_dev_data data = { .dev_id = id, .tgt_type = "ceto", .tgt_ops = &target };
    struct ublksrv_ctrl_dev *ctrl = ublksrv_ctrl_init(&data);
    if (!ctrl) { close(fd); return -ENODEV; }
    int ret = ublksrv_ctrl_get_info(ctrl);
    if (!ret) {
        const struct ublksrv_ctrl_dev_info *info = ublksrv_ctrl_get_dev_info(ctrl);
        if (info->state != UBLK_S_DEV_DEAD || info->ublksrv_pid != -1 ||
            (info->ublksrv_flags >> 16) != cookie) ret = -EBUSY;
        else ret = ublksrv_ctrl_del_dev_async(ctrl);
    }
    ublksrv_ctrl_deinit(ctrl); close(fd);
    return ret;
}
