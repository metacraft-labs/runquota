# runquota_ladder

**Extension declarations as data.** A product that keeps its own extension
table in RunQuota's observation store declares the table as a *ladder*: a
list of steps, each a list of operations (create the table, add a column,
create an index, release a column; or, in place of the first, create a
run-keyed table with `createRunTable`, keyed on the run rather than an
execution). A release (`releaseColumn`) marks a
column an earlier step declared *releasable* from its step's version on; it
composes no SQL, and the store records it with the ladder. RunQuota alone turns a ladder into SQL, through the one
composer here (`composeSteps`), so a declaration can never carry statements
that the daemon would run with its own rights on the whole store.

`ladderRefusal` checks a ladder against the store's rules before anything is
composed. Names that would need quoting are refused rather than quoted, and
defaults and allowed values are written by the literal encoder, never pasted
as a client sent them. The two key columns, their primary key and the foreign
key to `executions` are always RunQuota's.

The store composes the declarations it is given. The client composes the
same steps when it talks to a daemon that predates the data form, so an older
daemon also runs only RunQuota's composition.

It depends on nothing but the Nim standard library, and `runquota_protocol`,
`runquota_client`, `runquota_observation_store` and `runquota_daemon` import
it. A consumer that compiles RunQuota's sources from its own search paths
(Reprobuild's `config.nims`) must list it beside them.
