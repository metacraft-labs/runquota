# runquota_c

C ABI boundary skeleton over the RunQuota client library.

ABI minor 2 adds `rq_lease_narrow` (a resizable lease's holder lowers its own
target; the charge follows as its workers finish, and the floor the daemon
never narrows it below, at first its grant, comes down to the new target when
that is lower; a target at or above the
one in force changes neither, and caps the width the daemon widens the lease
to) and `rq_lease_declare_plan` (up to 32
`rq_lease_plan_phase` entries: the width planned and for how long, 0 for until
the end). Both need a daemon at protocol minor 21 and a resizable lease; the
v1 request has no width range, so a C-ABI caller cannot ask for a resizable
lease until the request gains one.

