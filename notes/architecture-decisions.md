# Architecture decisions

## Keep native NBD after evaluating ublk

Evaluated on 2026-12-07 after the PostgreSQL tests. Keep the current native
NBD frontend. We did not find an established Common Lisp binding for libublksrv
in the review; adopting ublk would require a foreign-library interface and new
buffer-lifetime, scheduling and recovery code. We did not see enough benefit to
justify that extra surface. No Ceto ublk performance run was done, so this is not
a claim that NBD is faster.

The Lisp engine and its live inspection remain the chosen operating model.
The current benchmark also exposes costs in chunk processing and publication
which changing frontends would not remove. Revisit only with evidence of a
material frontend bottleneck.

Sources reviewed: [kernel ublk interface](https://docs.kernel.org/6.18/block/ublk.html),
[libublksrv](https://github.com/ublk-org/ublksrv/tree/4a67931ff8339aa051449f3088acdcf448ac6aa4),
and [nbdublk](https://www.libguestfs.org/nbdublk.1.html).
